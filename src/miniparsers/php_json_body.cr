require "./php_input"

# Request body flow for plain PHP files. All positions are character offsets
# in the file, even when reading the body of a single switch case.
class Noir::PhpJsonBody
  include Noir::PhpInput

  private enum Value
    Other
    Handle
    Raw
    Decoded
  end

  private alias Span = Noir::PhpBlockParser::Span
  private alias Call = Noir::PhpBlockParser::Call
  private alias History = Hash(Tuple(Int32, String), Array(Tuple(Int32, Value)))

  STREAM    = %r{php://input}i
  CANDIDATE = /php:\/\/input|\b(?:file_get_contents|fopen|readfile|file)\s*\(/i

  # Avoid constructing a block tree and collecting calls for comments,
  # examples inside larger strings and inline HTML.
  def self.stream_literal?(lexer : Noir::PhpLexer) : Bool
    lexer.spans.any? do |kind, start, stop|
      next false unless kind == :string
      quote = lexer.source_char(start)
      raw = lexer.source((start + 1)...(stop - 1))
      next false if quote == '"' && PhpString.interpolated?(raw)
      decoded = PhpString.decode_utf8(raw, quote, source_ascii: lexer.ascii?)
      !!decoded && decoded.compare("php://input", case_insensitive: true) == 0
    end
  end

  # The first four captures match PhpInput's JSON access pattern. A closing
  # parenthesis instead of a variable can be an inline json_decode(...)[key].
  EVENT = /(?:(?<!\$)\$([\w\x{80}-\x{10ffff}]+)|\))\s*(?:#{JSON_ACCESS}|(=(?![=>])\s*))|(?<!\$)\b(?i:(unset|fclose|array_key_exists|key_exists|property_exists))\s*\(/

  EVENT_ASCII = Regex.new(EVENT.source.gsub("\\x{80}-\\x{10ffff}", ""))

  getter positions = [] of Int32
  @calls = {} of Int32 => Call
  @decodes = {} of Int32 => Span
  @captures = {} of Int32 => Set(String)
  @shared = History.new
  @masked : Array(Char)

  def initialize(@parser : Noir::PhpBlockParser)
    @masked = @parser.lexer.masked
    @parser.calls.each do |call|
      start = @parser.function_start(call) || next
      case call.name.downcase
      when "file_get_contents", "fopen", "readfile", "file"
        filename = @parser.route_literal(call.argument(0, "filename"), interpolation: false) || next
        next unless filename.compare("php://input", case_insensitive: true) == 0
        if call.name.compare("fopen", case_insensitive: true) == 0
          mode = @parser.static_literal(call.argument(1, "mode"))
          next if mode && !mode.starts_with?('r')
        end
        @positions << start
      when "json_decode"
        input = call.argument(0, "json") || next
        group_start = @parser.function_start(call) || call.start
        stop = call.stop
        loop do
          @decodes[stop] = input
          before = group_start - 1
          while before >= 0 && @masked[before].ascii_whitespace?
            before -= 1
          end
          after = skip_input_space(@masked, stop)
          break unless before >= 0 && @masked[before] == '(' && @parser.close_of(before) == after
          outer = @parser.calls.bsearch { |candidate| candidate.open >= before }
          break if outer && outer.open == before
          group_start = before
          stop = after + 1
        end
      when "trim", "ltrim", "rtrim", "stream_get_contents", "fread", "fgets"
        # Only follow calls that can return the input bytes.
      else
        next
      end
      @calls[start] = call
    end
  end

  def read_in?(span : Span) : Bool
    pos = positions.bsearch { |start| start >= span.begin }
    !!pos && pos < span.end
  end

  # Scan the file or the shared segments between route switches first.
  # A case inherits earlier shared bindings but its own changes stay local.
  def keys(code : String, offset : Int32 = 0, *, shared : Bool = offset == 0) : Array(String)
    return [] of String if positions.empty? || @decodes.empty?
    locals = shared ? @shared : History.new
    names = Set(String).new
    deleted = nil
    input_matches(code, EVENT, offset, EVENT_ASCII) do |match, pos, stop|
      next if @masked[pos].whitespace?
      next if member_access?(@masked, pos)
      if function = match[6]?
        if function.compare("unset", case_insensitive: true) == 0
          targets = deleted ||= Set(Int32).new
          @parser.array_entries(stop - 1).try &.each do |entry|
            target = entry.value
            if variable = @parser.simple_variable(target)
              assign(variable, target.end...target.end, locals, target.begin)
            else
              targets << target.begin
            end
          end
        elsif function.compare("fclose", case_insensitive: true) == 0
          call = @parser.calls.bsearch { |candidate| candidate.start >= pos }
          if call && call.start == pos && @parser.function_start(call) && (arg = call.argument(0, "stream"))
            if variable = @parser.simple_variable(@parser.ungroup(arg))
              assign(variable, call.stop...call.stop, locals, pos)
            end
          end
        elsif name = checked_key(pos, locals)
          names << name
        end
      elsif match[5]?
        if variable = match[1]?
          assign(variable, @parser.assignment_value(stop), locals, pos)
        end
      else
        if variable = match[1]?
          next unless lookup(variable, locals, pos).decoded?
          next if deleted.try(&.includes?(pos))
        else
          if input = @decodes[pos + 1]?
            next unless resolve(input, locals, pos).raw?
          elsif open = @parser.open_of(pos)
            outer = @parser.calls.bsearch { |candidate| candidate.open >= open }
            next if outer && outer.open == open
            next unless resolve((open + 1)...pos, locals, pos).decoded?
          else
            next
          end
        end
        after = skip_input_space(@masked, stop)
        next if @masked[after]? == '[' && !subscript_read_end(@parser, after)
        if name = json_access_name(match)
          names << name
        end
      end
    end
    names.to_a
  end

  # A presence check also consumes a field. Only a complete decoded root
  # qualifies: key_exists('child', $data['parent']) reads just 'parent'.
  private def checked_key(pos : Int32, locals : History) : String?
    call = @parser.calls.bsearch { |candidate| candidate.start >= pos }
    return unless call && call.start == pos && @parser.function_start(call)
    if call.name.compare("property_exists", case_insensitive: true) == 0
      root = call.argument(0, "object_or_class")
      key = call.argument(1, "property")
    else
      root = call.argument(1, "array")
      key = call.argument(0, "key")
    end
    return unless root && resolve(root, locals, pos).decoded?
    input_literal(@parser, key)
  end

  private def assign(variable : String, rhs : Span, locals : History, pos : Int32)
    value = resolve(rhs, locals, pos)
    scope = @parser.code_unit_at(pos)
    key = {scope.try(&.start) || -1, variable}
    # Keep unrelated writes only when they can hide a local or captured value.
    if value.other? && !locals.has_key?(key) && !@shared.has_key?(key)
      return unless scope && (scope.kind.closure? || scope.kind.arrow_fn?)
    end
    # The right-hand side can still read the old value: $body = $body['x'].
    (locals[key] ||= [] of Tuple(Int32, Value)) << {rhs.end, value}
  end

  private def lookup(name : String, locals : History, pos : Int32) : Value
    current = @parser.code_unit_at(pos)
    while node = current
      current = node.parent
      next unless node.code_unit?
      if value = binding({node.start, name}, locals, pos)
        return value
      end
      # Closures capture only their use list. Arrow functions implicitly
      # capture outer variables except those shadowed by parameters.
      if node.kind.closure?
        return Value::Other unless mentions?(node.uses, name)
      elsif node.kind.arrow_fn?
        return Value::Other if mentions?(node.head, name)
      else
        return Value::Other
      end
    end
    binding({-1, name}, locals, pos) || Value::Other
  end

  private def mentions?(span : Span?, name : String) : Bool
    return false unless span
    names = @captures[span.begin] ||= begin
      captured = Set(String).new
      @parser.each_declared_variable(span) { |variable| captured << variable }
      captured
    end
    names.includes?(name)
  end

  private def binding(key : Tuple(Int32, String), locals : History, pos : Int32) : Value?
    if history = locals[key]?
      history.reverse_each { |at, value| return value if at <= pos }
    end
    return if locals.same?(@shared)
    if history = @shared[key]?
      after = history.bsearch_index { |entry| entry[0] > pos } || history.size
      history[after - 1][1] if after > 0
    end
  end

  private def resolve(span : Span, locals : History, pos : Int32, depth : Int32 = 0) : Value
    return Value::Other if depth > 16
    span = @parser.ungroup(@parser.trimmed(span))
    return Value::Other if span.empty?
    if @masked[span.begin] == '$'
      variable = @parser.simple_variable(span) || return Value::Other
      return lookup(variable, locals, pos)
    end
    call = @calls[span.begin]? || return Value::Other
    return Value::Other unless call.stop == span.end
    name = call.name.downcase
    case name
    when "file_get_contents"
      Value::Raw
    when "fopen"
      Value::Handle
    else
      argument = case name
                 when "json_decode"                           then "json"
                 when "stream_get_contents", "fread", "fgets" then "stream"
                 else                                              "string"
                 end
      arg = call.argument(0, argument) || return Value::Other
      input = resolve(arg, locals, pos, depth + 1)
      case name
      when "json_decode"                           then input.raw? ? Value::Decoded : Value::Other
      when "stream_get_contents", "fread", "fgets" then input.handle? ? Value::Raw : Value::Other
      when "trim", "ltrim", "rtrim"                then input.raw? ? Value::Raw : Value::Other
      else                                              Value::Other
      end
    end
  end
end
