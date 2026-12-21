require "../utils/top_level_split"
require "../utils/line_comment"
require "../analyzer/engines/elixir_engine"

# Unrolls `for <pattern> <- <table>[, filter] do ... end` and
# `Enum.each(<table>, fn <pattern> -> ... end)` over a literal table into
# one copy of the body per row, each pattern variable replaced by its
# literal (`get path, C, action` -> `get "/about", C, :about`). A table is
# a list, a `~w` sigil, or an `@attr` / local variable bound to one earlier
# in the same lines. Anything else leaves the loop's lines unchanged:
# a table from a call or another module, a non-literal element, a filter
# other than `var ==/!=/in literal`, a body that rebinds a loop variable,
# more than MAX_ROWS rows, MAX_LINES copied lines or MAX_DEPTH nested loops.
module Noir::ElixirComprehensionUnroller
  # `kind` is :string, :atom or :alias; `text` drops the quotes or colon.
  record Term, kind : Symbol, text : String
  alias Element = Term | Array(Term)
  alias Line = Tuple(String, Int32)
  alias Part = (String | Term)?

  MAX_ROWS  =    500
  MAX_DEPTH =      3
  MAX_SPAN  =     60
  MAX_LINES = 20_000

  STRING_RE    = /\A"((?:[^"\\#]|#(?!\{))*)"\z/
  ATOM_RE      = /\A:([A-Za-z_]\w*[!?]?)\z/
  ALIAS_RE     = /\A[A-Z]\w*(?:\.[A-Z]\w*)*\z/
  VAR_RE       = /\A[a-z_]\w*\z/
  KEYWORD_RE   = /\A([a-z_]\w*[!?]?):\s+(.+)\z/
  SIGIL_RE     = /\A~w([(\[{\/|"'])(.*)([)\]}\/|"'])([as]?)\z/
  SIGIL_CLOSE  = {'(' => ')', '[' => ']', '{' => '}', '/' => '/', '|' => '|', '"' => '"', '\'' => '\''}
  TABLE_DEF_RE = /\A\s*(@[a-z_]\w*(?=\s)|[a-z_]\w*(?=\s*=(?![=~>])))\s*=?\s*(.*)\z/m
  FILTER_RE    = /\A([a-z_]\w*)\s*(===|!==|==|!=|not\s+in\b|in\b)\s*(.+)\z/
  EACH_RE      = /\A\s*Enum\.each\s*(\()?\s*(.+)\s*,\s*fn\s+(.+?)\s*->\z/
  # A string, a charlist, a comment, or an identifier that is not a field,
  # an atom, an attribute, a keyword key or a call.
  TOKEN_RE = /"(?:[^"\\]|\\.)*"|'(?:[^'\\]|\\.)*'|#.*\z|(?<![\w.:@&])[a-z_]\w*[!?]?(?![\w!?(]|:(?!:))/
  ROUTE_RE = /(?:^|[^.\w:@])(?:get|post|put|patch|delete|options|head|match|resources?|scope|live|forward|socket)\b/

  # The expanded lines, each with the index of the input line it came from.
  def self.unroll(lines : Array(String)) : Array(Line)
    Unroller.new.expand(lines.map_with_index { |line, index| {line, index} }, 0)
  end

  def self.loop_head?(line : String) : Bool
    line.lstrip.matches?(/\A(?:for\s|Enum\.each\b)/)
  end

  # The literal `Term` written as `text`, or nil.
  def self.term(text : String) : Term?
    text = text.strip
    if m = text.match(STRING_RE)
      Term.new(:string, m[1])
    elsif m = text.match(ATOM_RE)
      Term.new(:atom, m[1])
    elsif text.matches?(ALIAS_RE)
      Term.new(:alias, text)
    end
  end

  # The elements of a literal list or `~w` sigil, or nil.
  def self.list(text : String) : Array(Element)?
    text = text.strip
    if m = text.match(SIGIL_RE)
      return if SIGIL_CLOSE[m[1][0]] != m[3][0] || m[2].includes?(m[3])
      words = m[2].split
      return if words.size > MAX_ROWS
      return words.map { |word| term(m[4] == "a" ? ":#{word}" : %("#{word}")) || return }.map(&.as(Element))
    end
    return unless text.starts_with?('[') && text.ends_with?(']') && closes_at_end?(text)
    parts = Noir::TopLevelSplit.split(text[1...-1], ',', Noir::TopLevelSplit::Rules::SHARED_DEPTH_RAW).map(&.strip)
    parts.pop if parts.last?.try(&.empty?)
    return if parts.size > MAX_ROWS
    parts.map { |part| element(part) || return }
  end

  private def self.element(text : String) : Element?
    if m = text.match(KEYWORD_RE)
      value = term(m[2]) || return
      [Term.new(:atom, m[1]), value]
    elsif text.starts_with?('{') && text.ends_with?('}') && closes_at_end?(text)
      Noir::TopLevelSplit.split(text[1...-1], ',', Noir::TopLevelSplit::Rules::SHARED_DEPTH_RAW).map { |part| term(part) || return }
    else
      term(text)
    end
  end

  # True when the bracket opened by the first character closes at the last.
  private def self.closes_at_end?(text : String) : Bool
    code = Noir::ElixirCalleeExtractor.strip_comment(text)
    depth = 0
    code.each_char_with_index do |char, index|
      depth += 1 if char.in?('[', '{', '(')
      depth -= 1 if char.in?(']', '}', ')')
      return index == code.size - 1 if depth == 0
    end
    false
  end

  class Unroller
    @tables = {} of String => Array(Element)
    @poisoned = Set(String).new

    def expand(lines : Array(Line), depth : Int32) : Array(Line)
      out = [] of Line
      heredoc = false
      index = 0
      while index < lines.size
        text = lines[index][0]
        if text.includes?(%(""")) || text.includes?("'''")
          text.scan(/"""|'''/) { heredoc = !heredoc }
        elsif !heredoc && !text.lstrip.starts_with?('#')
          record_table(lines, index) if depth == 0
          if ElixirComprehensionUnroller.loop_head?(text) && (unrolled = unroll_loop(lines, index, depth))
            out.concat(unrolled[0])
            index = unrolled[1]
            next
          end
        end
        out << lines[index]
        index += 1
      end
      out
    end

    # `@attr [...]` / `name = [...]` binds a table; any other value, or a
    # second assignment to a local, makes the name unusable.
    private def record_table(lines : Array(Line), index : Int32) : Nil
      text = lines[index][0]
      @tables.clear if text.lstrip.starts_with?("defmodule ")
      return unless m = text.match(TABLE_DEF_RE)
      name = m[1]
      if !name.starts_with?('@') && (@tables.has_key?(name) || @poisoned.includes?(name))
        @poisoned << name
        @tables.delete(name)
        return
      end
      value, _ = span(lines, index) { |code| bracket_depth(code) <= 0 }
      table = ElixirComprehensionUnroller.list(value.sub(/\A\s*(@[a-z_]\w*|[a-z_]\w*\s*=)\s*/, ""))
      table ? (@tables[name] = table) : @tables.delete(name)
    end

    # The loop at `start` unrolled, or copied verbatim (nested loops
    # included) when it cannot be read; nil when its block has no end.
    private def unroll_loop(lines : Array(Line), start : Int32, depth : Int32) : Tuple(Array(Line), Int32)?
      return if depth >= MAX_DEPTH
      head, head_end = span(lines, start) do |code|
        code.matches?(/\bdo:|\bend\b|->\z/) || (bracket_depth(code) <= 0 && code.matches?(/\bdo\z/))
      end
      return unless body_end = block_end(lines, start, head_end)
      verbatim = {lines[start..body_end], body_end + 1}
      body = lines[(head_end + 1)...body_end]
      body.each { |line| poison_assignment(line[0]) }
      if each = head.match(EACH_RE)
        closer = each[1]? ? /\A\s*end\s*\)\s*\z/ : /\A\s*end\s*\z/
        source, pattern_text, filters = each[2], each[3], [] of String
      else
        return verbatim unless m = head.match(/\A\s*for\s+(.+)\s+do\s*\z/m)
        parts = Noir::TopLevelSplit.split(m[1], ',', Noir::TopLevelSplit::Rules::SHARED_DEPTH_RAW).map(&.strip)
        return verbatim unless (generator = parts.shift?) && (arrow = generator.index("<-"))
        pattern_text, source, filters, closer = generator[0, arrow], generator[(arrow + 2)..], parts, /\A\s*end\s*\z/
      end
      return verbatim unless lines[body_end][0].matches?(closer) && body.any?(&.[0].matches?(ROUTE_RE))
      return verbatim unless (pattern = pattern(pattern_text.strip)) && (table = table(source.strip))

      names = pattern[1].compact_map(&.as?(String))
      inner = expand(body, depth + 1)
      return verbatim if inner.any? { |line| ElixirComprehensionUnroller.loop_head?(line[0]) || rebinds?(line[0], names) }

      out = [] of Line
      table.each do |element|
        row = bind(pattern, element)
        next if row == :skip && !each
        return verbatim unless row.is_a?(Hash(String, Term))
        kept = filters.map { |filter| filter_keeps?(filter, row) }
        return verbatim if kept.includes?(nil)
        next unless kept.all?(true)
        inner.each do |line|
          text = substitute(line[0], row) || return verbatim
          out << {text, line[1]}
        end
        return verbatim if out.size > MAX_LINES
      end
      {out, body_end + 1}
    end

    # Lines from `start` joined (comments dropped) until the block holds on
    # the string-blanked text read so far; the joined text and last index.
    private def span(lines : Array(Line), start : Int32, & : String -> Bool) : Tuple(String, Int32)
      raw = [] of String
      code = ""
      index = start
      while index < lines.size && index < start + MAX_SPAN
        piece = Noir::LineComment.strip(lines[index][0], '#')
        raw << piece.strip
        code = "#{code}#{Noir::ElixirCalleeExtractor.strip_comment(piece)} "
        break if yield code.rstrip
        index += 1
      end
      {raw.join(' '), Math.min(index, lines.size - 1)}
    end

    private def bracket_depth(code : String) : Int32
      code.count("([{") - code.count(")]}")
    end

    private def block_end(lines : Array(Line), start : Int32, head_end : Int32) : Int32?
      depth = (start..head_end).sum { |index| Analyzer::Elixir::ElixirEngine.block_depth_delta(lines[index][0]) }
      return unless depth == 1
      ((head_end + 1)...lines.size).each do |index|
        text = lines[index][0]
        return if text.includes?(%(""")) || text.includes?("'''")
        depth += Analyzer::Elixir::ElixirEngine.block_depth_delta(text)
        return index if depth == 0
      end
    end

    private def poison_assignment(text : String) : Nil
      return unless m = text.match(TABLE_DEF_RE)
      @poisoned << m[1] unless m[1].starts_with?('@')
      @tables.delete(m[1])
    end

    private def table(source : String) : Array(Element)?
      return @tables[source]? if source.matches?(/\A@?[a-z_]\w*\z/)
      ElixirComprehensionUnroller.list(source)
    end

    # Whether the pattern is a tuple, and its parts: a variable name, nil
    # for `_`, or a literal the element must equal.
    private def pattern(text : String) : Tuple(Bool, Array(Part))?
      tuple = text.starts_with?('{') && text.ends_with?('}')
      parts = tuple ? Noir::TopLevelSplit.split(text[1...-1], ',', Noir::TopLevelSplit::Rules::SHARED_DEPTH_RAW).map(&.strip) : [text]
      result = parts.map do |part|
        next if part == "_"
        next part if part.matches?(VAR_RE)
        (ElixirComprehensionUnroller.term(part) if tuple) || return
      end
      {tuple, result}
    end

    # The row's bindings, :skip when the pattern does not match, nil when
    # the row cannot be represented (a whole tuple bound to one variable).
    private def bind(pattern : Tuple(Bool, Array(Part)), element : Element) : (Hash(String, Term) | Symbol)?
      tuple, parts = pattern
      unless tuple
        name = parts.first
        return {} of String => Term unless name.is_a?(String)
        return if element.is_a?(Array)
        return {name => element}
      end
      return :skip unless element.is_a?(Array) && element.size == parts.size
      row = {} of String => Term
      parts.zip(element) do |part, value|
        case part
        when String then row[part] = value
        when Term   then return :skip unless part == value
        end
      end
      row
    end

    # True/false for a trivial comparison; nil (loop unresolved) otherwise.
    private def filter_keeps?(filter : String, row : Hash(String, Term)) : Bool?
      return unless (m = filter.match(FILTER_RE)) && (value = row[m[1]]?)
      if m[2].ends_with?("in")
        list = ElixirComprehensionUnroller.list(m[3]) || return
        return unless list.all?(Term)
        list.includes?(value) != m[2].starts_with?("not")
      else
        other = ElixirComprehensionUnroller.term(m[3]) || return
        (value == other) == m[2].starts_with?("=")
      end
    end

    # A clause arrow, or an assignment to a loop variable, in the body.
    private def rebinds?(text : String, names : Array(String)) : Bool
      return true if Noir::ElixirCalleeExtractor.strip_comment(text).includes?("->")
      names.any? { |name| text.matches?(/(?<![\w.:@])#{Regex.escape(name)}\s*=(?![=~>])/) }
    end

    # `text` with each bound variable replaced by its literal outside string
    # literals and each `#{var}` inside one by its text; nil when a bound
    # variable is used in a way that has no literal form.
    private def substitute(text : String, row : Hash(String, Term)) : String?
      failed = false
      result = text.gsub(TOKEN_RE) do |token|
        case token[0]
        when '"'       then interpolate(token, row) || (failed = true; token)
        when '\'', '#' then token
        else                row[token]?.try { |value| literal(value) } || token
        end
      end
      failed ? nil : result
    end

    private def interpolate(token : String, row : Hash(String, Term)) : String?
      failed = false
      result = token.gsub(/\#\{([^}]*)\}/) do |site|
        expr = $~[1].strip
        value = row[expr]?
        failed = true if value.try(&.kind) == :alias || (value.nil? && mentions_any?(expr, row))
        value && !failed ? value.text : site
      end
      failed ? nil : result
    end

    private def mentions_any?(expr : String, row : Hash(String, Term)) : Bool
      row.keys.any? { |name| expr.matches?(/(?<![\w.:@])#{Regex.escape(name)}(?![\w!?])/) }
    end

    private def literal(value : Term) : String
      case value.kind
      when :string then %("#{value.text}")
      when :atom   then ":#{value.text}"
      else              value.text
      end
    end
  end
end
