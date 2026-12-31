require "./php_block_parser"
require "./php_string"

# Calls use the same character offsets and delimiter table as declarations,
# arrays and closures. No dependency on an analyzer or the filesystem.
class Noir::PhpBlockParser
  alias Span = Range(Int32, Int32)
  record Argument, name : String?, value : Span, unpacked : Bool = false
  record Call, receiver : String, operator : String, name : String, start : Int32,
    open : Int32, stop : Int32, args : Array(Argument) do
    def argument(position : Int32, *names : String) : Span?
      if named = args.find { |arg| names.includes?(arg.name) }
        return named.value
      end
      args.each_with_index do |arg, index|
        break if index > position
        return if arg.unpacked
      end
      args[position]?.try { |arg| arg.value unless arg.name }
    end
  end

  getter calls : Array(Call) { collect_calls }

  # Attribute arguments and legacy annotations share expression boundaries.
  # Doctrine's annotation syntax also accepts name=value.
  def self.argument_values(args : String, annotations : Bool = false) : Tuple(Hash(String, String), Array(String))
    named = {} of String => String
    positional = [] of String
    parser = new("_(" + args + ")", php_mode: true)
    parser.calls.first?.try &.args.each do |arg|
      value = parser.text(arg.value)
      if key = arg.name
        named[key] = value
      elsif annotations && (match = value.match(/\A(\w+)\s*=(?![=>])\s*(.*)\z/m))
        named[match[1]] = match[2]
      else
        positional << value
      end
    end
    {named, positional}
  end

  def self.expressions(args : String) : Array(String)
    parser = new("(" + args + ")", php_mode: true)
    entries = parser.array_entries(0) || return [] of String
    entries.map { |entry| parser.text((entry.key.try(&.begin) || entry.value.begin)...entry.value.end) }
  end

  def attribute_call(attr : Attribute) : Call?
    args = attr.args || return
    candidate = calls.bsearch { |call| call.open >= args.begin - 1 }
    candidate if candidate && candidate.open == args.begin - 1
  end

  # The outer call beginning at a span, and fluent calls that immediately
  # follow it. Arguments may themselves contain any number of calls.
  def call_at(span : Span?) : Call?
    return unless span
    call = calls.bsearch { |candidate| candidate.start >= span.begin }
    call if call && call.start == span.begin && call.stop == span.end
  end

  def chain(first : Call) : Array(Call)
    result = [first]
    loop do
      pos = result.last.stop
      following = calls.bsearch { |candidate| candidate.start >= pos }
      break unless following && following.start == pos && following.operator.in?("->", "?->")
      result << following
    end
    result
  end

  def text(span : Span) : String
    @lexer.source(span)
  end

  # Require a single quoted token. In particular, '/prefix/' . $value
  # and '/prefix/' . '/suffix' do not resolve to a literal.
  def literal(span : Span?) : String?
    return unless span && span.end >= span.begin + 2
    if @m[span.begin].downcase(:ascii) == 'b' && @lexer.source_char(span.begin + 1).in?('\'', '"')
      span = (span.begin + 1)...span.end
    end
    spans = @lexer.spans
    idx = spans.bsearch_index { |(_, start, _)| start >= span.begin } || return
    kind, start, stop = spans[idx]
    return unless kind == :string && start == span.begin && stop == span.end
    quote = @lexer.source_char(start)
    return unless @lexer.source_char(stop - 1) == quote
    PhpString.decode_utf8(text((start + 1)...(stop - 1)), quote, source_ascii: @lexer.ascii?)
  end

  def static_literal(span : Span?) : String?
    return unless span && span.end >= span.begin + 2
    first = span.begin
    first += 1 if @m[first]?.try(&.downcase(:ascii)) == 'b'
    return if @lexer.source_char(first) == '"' && PhpString.interpolated?(text(span))
    literal(span)
  end

  # Only route arguments accept concatenations. Consume the entire expression
  # so a dynamic suffix cannot turn a path into a shorter, static endpoint.
  def route_literal(span : Span?, *, interpolation : Bool = true) : String?
    return unless span
    while @m[span.begin]? == '(' && close_of(span.begin) == span.end - 1
      stop = trim_blank(span.begin + 1, span.end - 1)
      span = skip_blank(span.begin + 1, stop)...stop
    end
    pos = span.begin
    parts = nil.as(String::Builder?)
    loop do
      token = pos
      token += 1 if @m[token]?.try(&.downcase(:ascii)) == 'b' && @lexer.source_char(token + 1).in?('\'', '"')
      index = @lexer.spans.bsearch_index { |(_, start, _)| start >= token } || return
      kind, start, stop = @lexer.spans[index]
      return unless kind == :string && start == token && stop <= span.end
      dynamic = @lexer.source_char(start) == '"' && PhpString.interpolated?(text(start...stop))
      return if dynamic && !interpolation
      return literal(span) if pos == span.begin && stop == span.end
      value = literal(pos...stop) || return
      return if dynamic
      (parts ||= String::Builder.new) << value
      pos = skip_blank(stop, span.end)
      break if pos == span.end
      return unless @m[pos] == '.'
      pos = skip_blank(pos + 1, span.end)
    end
    parts.try(&.to_s)
  end

  # Grouping preserves a value; casts can change it.
  private def grouped(span : Span) : Span
    while @m[span.begin]? == '(' && close_of(span.begin) == span.end - 1
      stop = trim_blank(span.begin + 1, span.end - 1)
      span = skip_blank(span.begin + 1, stop)...stop
    end
    span
  end

  def array_body(span : Span) : Span?
    span = grouped(span)
    pos = span.begin
    legacy = kw?(pos, "array")
    pos = skip_blank(pos + 5, span.end) if legacy
    if @m[pos]? == (legacy ? '(' : '[') && close_of(pos) == span.end - 1
      (pos + 1)...(span.end - 1)
    end
  end

  def entries(span : Span?) : Array(ArrayEntry)
    if span
      span = grouped(span)
      pos = span.begin
      legacy = kw?(pos, "array")
      pos = skip_blank(pos + 5, span.end) if legacy
      if @m[pos]? == (legacy ? '(' : '[') && close_of(pos) == span.end - 1
        return array_entries(pos) || [] of ArrayEntry
      end
    end
    [] of ArrayEntry
  end

  # A literal key followed by => and an array literal. Only inspect real
  # string tokens, so text inside comments and quoted examples is inert.
  def keyed_array(key : String) : Span?
    @lexer.spans.each do |kind, start, stop|
      next unless kind == :string && static_literal(start...stop) == key
      arrow = skip_blank(stop, @size)
      next unless @m[arrow]? == '=' && @m[arrow + 1]? == '>'
      first = skip_blank(arrow + 2, @size)
      open = kw?(first, "array") ? skip_blank(first + 5, @size) : first
      next unless @m[open]?.in?('[', '(') && (close = close_of(open))
      return first...(close + 1)
    end
    nil
  end

  def fields(span : Span?) : Hash(String, String)
    result = {} of String => String
    entries(span).each do |entry|
      key = static_literal(entry.key)
      unless key
        # An unknown named key or spread may overwrite any earlier field.
        result.clear if entry.key || text(entry.value).starts_with?("...")
        next
      end
      if value = static_literal(entry.value)
        result[key] = value
      else
        result.delete(key)
      end
    end
    result
  end

  def strings(span : Span?) : Array(String)
    if value = static_literal(span)
      [value]
    else
      entries(span).compact_map { |item| static_literal(item.value) }
    end
  end

  def closure(span : Span?) : Node?
    return unless span
    pos = callable_start(span.begin, span.end) || return
    node = code_unit_at(pos) || return
    node if node.start == pos && (node.kind.closure? || node.kind.arrow_fn?) &&
            trim_blank(pos, node.stop) == span.end
  end

  # A possible built-in is a bare function or an explicitly global one.
  # collect_calls starts on the identifier, after any namespace separator.
  def function_start(call : Call) : Int32?
    return unless call.operator.empty?
    return if call.args.size == 1 && text(call.args.first.value) == "..."
    pos = call.start
    return if pos > 0 && @m[pos - 1] == '$'
    if pos > 0 && @m[pos - 1] == '\\'
      return if pos > 1 && (ident_char?(@m[pos - 2]) || @m[pos - 2] == '\\')
      pos -= 1
    end
    before = trim_blank(0, pos)
    return if before >= 3 && kw?(before - 3, "new")
    pos
  end

  # A simple variable on the left of an assignment to this call.
  def binding(call : Call) : String?
    binding_at(function_start(call) || call.start)
  end

  def binding_at(start : Int32) : String?
    pos = trim_blank(0, start)
    return unless pos > 0 && @m[pos - 1] == '='
    last = trim_blank(0, pos - 1)
    first = last
    while first > 0 && ident_char?(@m[first - 1])
      first -= 1
    end
    return unless first > 0 && first < last && @m[first - 1] == '$'
    # Variable variables and properties do not bind the local named here.
    return if first >= 2 && @m[first - 2] == '$'
    before = trim_blank(0, first - 1)
    return if member_operator(before)
    text(first...last)
  end

  # A simple assignment's right-hand side. Skip balanced subexpressions
  # in one step. Stop at another assignment to avoid rescanning long chains.
  def assignment_value(start : Int32) : Span
    pos = start
    while pos < @size
      case @m[pos]
      when '(', '[', '{'
        pos = (close_of(pos) || @size - 1) + 1
      when ';', ',', ')', ']', '}'
        break
      when '='
        pos += 1
        break
      when '?'
        break if @m[pos + 1]? == '?'
        pos += 1
      else
        pos += 1
      end
    end
    start...trim_blank(start, pos)
  end

  # A complete variable expression, excluding subscripts and member reads.
  def simple_variable(span : Span) : String?
    start = span.begin + 1
    return unless start < span.end && @m[span.begin] == '$' && ident_start?(@m[start])
    text(start...span.end) if word_end(start) == span.end
  end

  def trimmed(span : Span) : Span
    stop = trim_blank(span.begin, span.end)
    skip_blank(span.begin, stop)...stop
  end

  # Strip grouping and casts that preserve first-level field names.
  def ungroup(span : Span) : Span
    start, stop = span.begin, span.end
    while start < stop && @m[start] == '(' && (close = close_of(start)) && close < stop
      if close == stop - 1
        stop = trim_blank(start + 1, close)
        start = skip_blank(start + 1, stop)
      elsif text(start...close + 1).matches?(/\A\(\s*(?:array|object)\s*\)\z/i)
        start = skip_blank(close + 1, stop)
      else
        break
      end
    end
    start...stop
  end

  # The subscript immediately following a call or variable.
  def key_after(stop : Int32) : String?
    pos = skip_blank(stop, @size)
    return unless @m[pos]? == '[' && (close = close_of(pos))
    after = skip_blank(close + 1, @size)
    while @m[after]? == '[' && (nested = close_of(after))
      after = skip_blank(nested + 1, @size)
    end
    return if @m[after]? == '=' && !@m[after + 1]?.in?('=', '>')
    static_literal(skip_blank(pos + 1, close)...trim_blank(pos + 1, close))
  end

  private def member_operator(stop : Int32) : String?
    return if stop < 2
    if @m[stop - 1] == '>' && @m[stop - 2] == '-'
      stop >= 3 && @m[stop - 3] == '?' ? "?->" : "->"
    elsif @m[stop - 1] == ':' && @m[stop - 2] == ':'
      "::"
    end
  end

  # Parentheses after language constructs can group an expression.
  # The same names remain valid on members and variable functions.
  private NON_CALLS = Set{
    "use", "if", "elseif", "for", "foreach", "while", "switch", "match",
    "catch", "function", "fn", "array", "isset", "unset", "empty",
    "return", "yield", "echo", "print", "include", "include_once",
    "require", "require_once", "throw", "and", "or", "xor",
  }

  private def collect_calls : Array(Call)
    result = [] of Call
    @m.each_with_index do |ch, open|
      next unless ch == '(' && (close = close_of(open))
      finish = trim_blank(0, open)
      start = finish
      while start > 0 && ident_char?(@m[start - 1])
        start -= 1
      end
      next if start == finish || !ident_start?(@m[start])
      name = text(start...finish)
      before = trim_blank(0, start)
      operator = ""
      receiver = ""
      if op = member_operator(before)
        operator = op
        receiver_end = trim_blank(0, before - op.bytesize)
        start = receiver_end
        while start > 0 && (ident_char?(@m[start - 1]) || @m[start - 1] == '\\')
          start -= 1
        end
        start -= 1 if start > 0 && @m[start - 1] == '$'
        loop do
          before_receiver = trim_blank(0, start)
          previous_op = member_operator(before_receiver) || break
          last = trim_blank(0, before_receiver - previous_op.bytesize)
          first = last
          while first > 0 && (ident_char?(@m[first - 1]) || @m[first - 1] == '\\')
            first -= 1
          end
          first -= 1 if first > 0 && @m[first - 1] == '$'
          break if first == last
          start = first
        end
        receiver = if (start...receiver_end).any? { |pos| @m[pos].ascii_whitespace? }
                     String.build(receiver_end - start) do |io|
                       (start...receiver_end).each { |pos| io << @m[pos] unless @m[pos].ascii_whitespace? }
                     end
                   else
                     text(start...receiver_end)
                   end
      else
        next if keyword_boundary?(start) && NON_CALLS.includes?(name.downcase)
        # A declaration may return by reference: function &name(...).
        before = trim_blank(0, before - 1) if before > 0 && @m[before - 1] == '&'
        next if before >= 8 && kw?(before - 8, "function")
      end
      args = [] of Argument
      each_entry(open, close) do |first, _, last|
        next if first >= last
        key = nil.as(String?)
        if ident_start?(@m[first])
          finish = word_end(first)
          colon = skip_blank(finish, last)
          if colon < last && @m[colon] == ':' && @m[colon + 1]? != ':'
            key = text(first...finish)
            first = skip_blank(colon + 1, last)
          end
        end
        unpacked = @m[first]? == '.' && @m[first + 1]? == '.' && @m[first + 2]? == '.'
        args << Argument.new(key, first...last, unpacked)
      end
      result << Call.new(receiver, operator, name, start, open, close + 1, args)
    end
    result
  end
end
