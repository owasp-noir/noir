require "./masked_lexer"

module Noir
  # CSharpLexer is a hand-rolled structural lexer for C# source, modelled on
  # `Noir::PhpLexer`. The C# analyzers count `{`/`}`/`(`/`)` per line with no
  # string awareness (`line.count('{') - line.count('}')`), so a single `}` or
  # `(` inside a string literal truncates a method block (dropping callees) or
  # makes a signature run away (dropping parameters). This lexer masks every
  # non-code region in one linear pass so those counters can run over code only.
  #
  # Handles the C# string zoo:
  #   * regular     `"…"`           backslash escapes
  #   * verbatim    `@"…"`          `""` is an escaped quote, `\` is literal
  #   * interpolated `$"…{expr}…"`  `{{`/`}}` are literal braces; a `"` inside a
  #                                 `{ }` hole opens a nested string
  #   * combined    `$@"…"` / `@$"…"`
  #   * raw         `"""…"""`       (and `$"""…"""`) variable-length quote fence
  #   * char        `'x'` / `'\}'` / `'"'`
  #   * comments    `//…` and `/* … */`
  #
  # Every literal is masked to spaces (newlines preserved, length unchanged), so
  # the structural helpers in `Noir::MaskedLexer` are plain depth counters over
  # `@masked`. The source is materialised once into an `Array(Char)` for O(1)
  # indexing, keeping the scan O(n) on multi-byte (e.g. CJK-commented) source.
  class CSharpLexer
    # Supplies `@masked`/`@size`/`@spans`/`@skip_ranges` plus the shared
    # `matching_delimiter`, `statement_end`, `skip_ranges`, `in_code?` and
    # identifier predicates.
    include MaskedLexer

    @chars : Array(Char)
    @masked_lines : Array(String)?
    @code_lines : Array(String)?
    @line_starts : Array(Int32)?
    @code_source : String?
    @masked_source : String?

    # Structural consumers mask the whole string. Expression readers can
    # keep interpolation holes visible while nested strings stay masked.
    def initialize(source : String, *, @expose_interpolations : Bool = false)
      @chars = source.chars
      @size = @chars.size
      @masked = @chars.dup
      @spans = [] of Tuple(Symbol, Int32, Int32)
      @skip_ranges = nil
      @masked_lines = nil
      @code_lines = nil
      @code_source = nil
      @masked_source = nil
      scan
    end

    private def scan
      i = 0
      while i < @size
        c = @chars[i]
        nxt = i + 1 < @size ? @chars[i + 1] : '\0'

        if c == '/' && nxt == '/'
          i = mask_line_comment(i)
        elsif c == '/' && nxt == '*'
          i = mask_block_comment(i)
        elsif c == '\''
          i = mask_char_literal(i)
        elsif c.in?('"', '@', '$')
          i = mask_string(i)
        else
          i += 1
        end
      end
    end

    private def mask_line_comment(start : Int32, record_span : Bool = true) : Int32
      i = start
      while i < @size && !@chars[i].in?('\r', '\n', '\u0085', '\u2028', '\u2029')
        @masked[i] = ' '
        i += 1
      end
      @spans << {:comment, start, i} if record_span
      i
    end

    private def mask_block_comment(start : Int32, record_span : Bool = true) : Int32
      # Blank the `/*` opener first, then scan for `*/` from after it so `/*/`
      # is not mis-read as self-closing.
      @masked[start] = ' '
      @masked[start + 1] = ' '
      i = start + 2
      while i < @size
        if @chars[i] == '*' && i + 1 < @size && @chars[i + 1] == '/'
          @masked[i] = ' '
          @masked[i + 1] = ' '
          i += 2
          break
        end
        @masked[i] = ' ' unless @chars[i].in?('\r', '\n')
        i += 1
      end
      @spans << {:comment, start, i} if record_span
      i
    end

    # `start` points at the opening `'`. Masks a char literal, honouring a
    # single backslash escape (`'\''`, `'\\'`, `'\}'`).
    private def mask_char_literal(start : Int32, record_span : Bool = true) : Int32
      @masked[start] = ' '
      i = start + 1
      escaped = false
      while i < @size
        c = @chars[i]
        @masked[i] = ' ' unless c.in?('\r', '\n')
        if escaped
          escaped = false
        elsif c == '\\'
          escaped = true
        elsif c == '\''
          i += 1
          break
        end
        i += 1
      end
      @spans << {:string, start, i} if record_span
      i
    end

    # Ordinary strings use one double quote and interpolations use one brace.
    # In raw strings both widths come from the opener, e.g. $$"""...""".
    private record Literal, verbatim : Bool, fence : Int32, braces : Int32

    # Consume the prefix only once, including when it belongs to a verbatim
    # identifier such as @class. The returned index always advances.
    private def string_opener(start : Int32) : Tuple(Int32, Literal?)
      i = start
      verbatim = false
      dollars = 0
      while i < @size && @chars[i].in?('@', '$')
        verbatim = true if @chars[i] == '@'
        dollars += 1 if @chars[i] == '$'
        i += 1
      end
      return {i, nil} unless @chars[i]? == '"'

      fence = 1
      if !verbatim && @chars[i + 1]? == '"' && @chars[i + 2]? == '"'
        fence = 3
        while @chars[i + fence]? == '"'
          fence += 1
        end
      end
      i += fence
      @masked.fill(' ', start, i - start)
      {i, Literal.new(verbatim, fence, fence == 1 && dollars > 0 ? 1 : dollars)}
    end

    # Keep one span for the outer literal. Only nested strings inside a
    # hole need a stack, so ordinary literals allocate no extra storage.
    private def mask_string(start : Int32) : Int32
      i, literal = string_opener(start)
      return i unless literal
      parents = nil.as(Array(Tuple(Literal, Int32))?)
      depth = 0
      while i < @size
        if depth == 0
          i, hole = mask_string_text(i, literal)
          if hole
            depth = 1
          elsif parent = parents.try(&.pop?)
            literal, depth = parent
          else
            break
          end
          next
        end

        # Inside a hole, braces belong to the expression. In particular
        # the two closers in {new { Id = 1 }} close different scopes.
        c = @chars[i]
        if c == '/' && @chars[i + 1]? == '/'
          i = mask_line_comment(i, record_span: false)
        elsif c == '/' && @chars[i + 1]? == '*'
          i = mask_block_comment(i, record_span: false)
        elsif c == '\''
          i = mask_char_literal(i, record_span: false)
        elsif c.in?('"', '@', '$')
          prefix = i
          i, nested = string_opener(i)
          if nested
            (parents ||= [] of Tuple(Literal, Int32)) << {literal, depth}
            literal = nested
            depth = 0
          elsif !@expose_interpolations
            @masked.fill(' ', prefix, i - prefix)
          end
        elsif c == '}' && depth == 1
          first = i
          while i - first < literal.braces && @chars[i]? == '}'
            @masked[i] = ' '
            i += 1
          end
          depth = 0 if i - first == literal.braces
        else
          depth += 1 if c == '{'
          depth -= 1 if c == '}'
          @masked[i] = ' ' unless @expose_interpolations || c.in?('\r', '\n')
          i += 1
        end
      end
      @spans << {:string, start, i}
      i
    end

    # Stop just past a closing quote fence or the start of a hole.
    private def mask_string_text(i : Int32, literal : Literal) : Tuple(Int32, Bool)
      while i < @size
        c = @chars[i]
        if c == '"'
          first = i
          while i - first < literal.fence && @chars[i]? == '"'
            @masked[i] = ' '
            i += 1
          end
          if literal.verbatim && @chars[i]? == '"'
            @masked[i] = ' '
            i += 1
          elsif i - first == literal.fence
            return {i, false}
          end
        elsif c == '{' && literal.braces > 0
          first = i
          while @chars[i]? == '{'
            @masked[i] = ' '
            i += 1
          end
          # Ordinary strings escape braces in pairs. A raw string opens a
          # hole with as many braces as there were dollars in its prefix.
          count = i - first
          return {i, true} if literal.fence == 1 ? count.odd? : count >= literal.braces
        else
          if c == '\\' && literal.fence == 1 && !literal.verbatim && i + 1 < @size
            @masked[i] = ' '
            i += 1
          end
          @masked[i] = ' ' unless @chars[i].in?('\r', '\n')
          i += 1
        end
      end
      {i, false}
    end

    # ---- structural helpers (character indices) ----------------------------
    #
    # `matching_delimiter`, `statement_end`, `skip_ranges` and `in_code?` come
    # from `Noir::MaskedLexer`. Only the C#-specific views live here.

    # The masked source split into lines, parallel to `source.lines`. Strings,
    # comments and char literals are blanked, so the C# analyzers can run their
    # existing per-line `line.count('{')` / `line.count('(')` counters over
    # `masked_lines[i]` (structure) while emitting `lines[i]` (real text).
    def masked_lines : Array(String)
      @masked_lines ||= masked_source.lines
    end

    # The masked source as one string. Memoized because a caller that wants
    # both a whole-source regex scan and the per-line view (the C# type
    # extractor does) would otherwise materialise the same string twice.
    def masked_source : String
      @masked_source ||= @masked.join
    end

    # The source with **comments only** blanked to spaces — string and char
    # literals are kept intact. Line count and every column index are
    # preserved, so a caller can keep reporting the original line number while
    # scanning text that a commented-out (or documentation-example) route can
    # no longer reach.
    #
    # `masked_lines` is the wrong tool for that job: it also blanks the string
    # literals a route extractor needs to read. ASP.NET Core's own source
    # carries `/// app.MapGet("/from-route/{id}", …)` inside `<example>` XML
    # docs, which a raw scan happily emits as an endpoint.
    def code_source : String
      @code_source ||= begin
        if @spans.none? { |(kind, _, _)| kind == :comment }
          # No comments at all — the common case for generated or terse
          # sources. Skip the char-array copy entirely.
          @chars.join
        else
          chars = @chars.dup
          @spans.each do |(kind, start, finish)|
            next unless kind == :comment
            (start...finish).each do |idx|
              next if idx >= @size
              chars[idx] = ' ' unless chars[idx].in?('\r', '\n')
            end
          end
          chars.join
        end
      end
    end

    def code_lines : Array(String)
      @code_lines ||= code_source.lines
    end

    # Character offset in the original source, including each line ending.
    def line_start(line_index : Int32) : Int32
      starts = @line_starts ||= [0].tap do |offsets|
        @chars.each_with_index { |char, index| offsets << index + 1 if char == '\n' }
      end
      starts[line_index]
    end
  end
end
