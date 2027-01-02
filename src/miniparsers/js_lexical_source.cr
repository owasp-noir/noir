require "../utils/js_literal_scanner"

module Noir
  # Brackets, blocks and declarations of a JavaScript or TypeScript source.
  # Offsets are bytes, shared by `code` (no comments) and `bare` (literals
  # blanked).
  class JSLexicalSource
    alias Span = Tuple(Int32, Int32)

    # `at`: where the name starts. `scope`: the braces around it.
    record Declaration, keyword : String, at : Int32, scope : Span

    # What ends a statement after its value: maybe a plain type, then `;` or
    # a line that cannot continue the expression.
    STATEMENT_END = /\G(?:[ \t]*\b(?:as|satisfies)[ \t]+[\w$.<>\[\] \t]+)?[ \t]*(?:;|\s*\z|\r?\n\s*+(?![\[(.+\-*\/%?&|^=<>,!:]|in\b|instanceof\b))/

    getter file : String, code : String
    getter bare : String { JSLiteralScanner.blank_literals(code) }
    private getter visible : String { JSLiteralScanner.blank_literals(code, preserve_template_expressions: true) }

    def initialize(@file, @code)
    end

    # Each opening bracket's offset and that of the one closing it.
    getter closes : Hash(Int32, Int32) do
      pairs = {} of Int32 => Int32
      open = [] of Int32
      bare.to_slice.each_with_index do |byte, i|
        case byte
        when '(', '[', '{' then open << i
        when ')', ']', '}' then open.pop?.try { |start| pairs[start] = i }
        end
      end
      pairs
    end

    # The trimmed, comma-separated spans inside the bracket at `open`.
    def items(open : Int32) : Array(Span)
      spans = [] of Span
      close = closes[open]? || return spans
      at = start = open + 1
      while at <= close
        if at == close || bare.byte_at(at) == ','.ord
          text = code.byte_slice(start, at - start)
          from = start + text.bytesize - text.lstrip.bytesize
          spans << {from, from + text.strip.bytesize} unless text.blank?
          start = at + 1
        end
        at = (closes[at]? || at) + 1
      end
      spans
    end

    # Where the value of the name ending at `at` starts, past any type.
    def initializer(at : Int32) : Int32?
      from = at
      while from < bare.bytesize && !bare.byte_at(from).in?(';'.ord, ')'.ord, '}'.ord)
        if /\G=(?![=>])/.matches_at_byte_index?(bare, from)
          type = bare.byte_slice(at, from - at)
          value = code.byte_slice(from + 1)
          return type.matches?(/\A\s*(?:\z|:(?!.*\b(?:const|let|var|function|class|import|export|return)\b))/m) ? from + 1 + value.bytesize - value.lstrip.bytesize : nil
        end
        from = (closes[from]? || from) + 1
      end
    end

    # Every `const name`, `function name`, ... of the source.
    def declarations(name : String) : Array(Declaration)
      bare.scan(/(?<![\w$.])(const|let|var|class|enum|namespace|function\b\s*\*?)\s*(?<![\w$])(#{Regex.escape(name)})(?![\w$])/).map do |m|
        Declaration.new(m[1], m.byte_begin(2), enclosing(m.byte_begin(0), '{'))
      end
    end

    # The innermost one in sight of `offset`; `-1` is the top level.
    def declaration(name : String, offset : Int32) : Declaration?
      declarations(name).select { |found| found.scope[0] < 0 || found.scope[0] < offset < found.scope[1] }.max_by?(&.scope[0])
    end

    # Where `name` stands in `scope`, `${...}` included, but for blocks that
    # declare it anew.
    def mentions(name : String, scope : Span) : Array(Span)
      inner = declarations(name).map(&.scope).select { |block| block[0] > scope[0] && block[1] < scope[1] }
      visible.scan(/(?<![\w$])#{Regex.escape(name)}(?![\w$])/).map { |m| {m.byte_begin(0), m.byte_end(0)} }.select do |at, _|
        scope[0] < at < scope[1] && inner.none? { |open, close| open < at < close }
      end
    end

    # The innermost bracket, or the innermost `kind` of it, around `offset`.
    def enclosing(offset : Int32, kind : Char? = nil) : Span
      at = (opens.bsearch_index { |(open, _), _| open >= offset } || opens.size) - 1
      while at >= 0
        open, outer = opens[at]
        return {open, closes[open]} if offset < closes[open] && (kind.nil? || bare.byte_at(open) == kind.ord)
        at = outer
      end
      {-1, bare.bytesize}
    end

    # The closed brackets in order, each with the index of the one around it.
    private getter opens : Array(Span) do
      around = [] of Int32
      found = [] of Span
      closes.keys.sort!.each do |open|
        while (last = around.last?) && closes[found[last][0]] < open
          around.pop
        end
        found << {open, around.last? || -1}
        around << found.size - 1
      end
      found
    end
  end
end
