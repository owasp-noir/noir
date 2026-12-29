require "./masked_lexer"

module Noir
  # ScalaLexer is a hand-rolled structural lexer for Scala source, modelled on
  # `Noir::PhpLexer` / `Noir::CSharpLexer`. The Scala analyzers used to strip
  # each line in isolation (`strip_non_code_with_state(line, 0, false)`),
  # resetting the block-comment depth and multiline-string flag on every line,
  # so route-shaped DSL inside a `"""…"""` triple-quoted string or a multi-line
  # `/* … */` comment leaked as phantom endpoints. This lexer threads that state
  # across the whole file once.
  #
  # Two masked views are produced, both the same length as the source with
  # newlines preserved:
  #   * `masked` (structural): strings, comments, triple-quotes and char
  #     literals are all blanked — used for brace/paren matching.
  #   * `code`: comments and triple-quoted bodies are blanked, but regular
  #     `"…"` string literals and char literals are PRESERVED, because Scala
  #     routes and CLI options are literals (`path("users")`, `opt('p', ...)`)
  #     that the analyzers read back.
  #
  # Scala specifics handled: nested block comments (`/* /* */ */`), triple-quoted
  # raw strings spanning lines, regular strings with `\` escapes, and `'x'` /
  # `'\n'` char literals (left as code when it is actually a `'sym` symbol).
  class ScalaLexer
    # Supplies `@masked`/`@size`/`@spans`/`@skip_ranges` plus the shared
    # `matching_delimiter`, `statement_end`, `skip_ranges`, `in_code?` and
    # identifier predicates.
    include MaskedLexer

    getter code : Array(Char)

    @masked_lines : Array(String)?
    @code_lines : Array(String)?

    def initialize(source : String)
      # Scanning only rewrites consumed characters. The unread suffix of
      # the code view is also the input, so no third character array is needed.
      @code = source.chars
      @size = @code.size
      @masked = @code.dup
      @spans = [] of Tuple(Symbol, Int32, Int32)
      @skip_ranges = nil
      @masked_lines = nil
      @code_lines = nil
      scan(0)
    end

    # A hole is code again, including nested interpolators. Record spans only
    # at file scope so an interpolated literal remains one contiguous span.
    private def scan(i : Int32, *, hole : Bool = false, multiline : Bool = false) : Tuple(Int32, Bool)
      depth = 1
      while i < @size
        start = i
        c = @code[i]
        if c == '/' && i + 1 < @size && @code[i + 1] == '/'
          i = mask_line_comment(i)
          @spans << {:comment, start, i} unless hole
        elsif c == '/' && i + 1 < @size && @code[i + 1] == '*'
          i = mask_block_comment(i)
          @spans << {:comment, start, i} unless hole
        elsif c == '"'
          i, closed = mask_string(i)
          @spans << {:string, start, i} unless hole
          return {i, false} if hole && !closed
        elsif c == '`'
          i = scan_identifier(i)
        elsif c == '\'' && (finish = char_literal_end(i))
          while i < finish
            @masked[i] = ' '
            i += 1
          end
          @spans << {:string, start, i} unless hole
        else
          i += 1
          if hole
            case c
            when '{' then depth += 1
            when '}'
              depth -= 1
              return {i, true} if depth == 0
            when '\n', '\r'
              next unless line_end?(c, i - 1)
              # Recover incomplete holes at a column-zero declaration. Each
              # blank line is visited once. Comments and literals consume
              # their own newlines before this check can see them.
              return {i, false} if depth == 1 && bailout_line?(i, multiline)
            end
          end
        end
      end
      {i, !hole}
    end

    private def blank(i : Int32)
      @masked[i] = @code[i] = ' '
    end

    # Scala accepts CR, LF and CRLF. End a CRLF pair on its LF so that
    # existing character offsets and comment spans remain unchanged.
    @[AlwaysInline]
    private def line_end?(c : Char, i : Int32) : Bool
      c == '\n' || (c == '\r' && (i + 1 == @size || @code[i + 1] != '\n'))
    end

    private def mask_line_comment(i : Int32) : Int32
      while i < @size
        c = @code[i]
        break if line_end?(c, i)
        blank(i) unless c == '\r'
        i += 1
      end
      i
    end

    private def mask_block_comment(i : Int32) : Int32
      depth = 0
      while i < @size
        c = @code[i]
        if c == '/' && i + 1 < @size && @code[i + 1] == '*'
          depth += 1
          blank(i)
          blank(i + 1)
          i += 2
        elsif c == '*' && i + 1 < @size && @code[i + 1] == '/'
          depth -= 1
          blank(i)
          blank(i + 1)
          i += 2
          break if depth == 0
        else
          blank(i) unless c == '\r' || c == '\n'
          i += 1
        end
      end
      i
    end

    # Both literal forms can contain interpolation holes. Only ordinary
    # strings preserve their raw spelling in the code view.
    private def mask_string(start : Int32) : Tuple(Int32, Bool)
      k = start - 1
      while k >= 0 && ident_char?(@code[k])
        @masked[k] = ' '
        k -= 1
      end
      interpolated = k < start - 1
      triple = start + 2 < @size && @code[start + 1] == '"' && @code[start + 2] == '"'
      i = start + 1
      if triple
        3.times { |offset| blank(start + offset) }
        i += 2
      else
        @masked[start] = ' '
      end

      while i < @size
        c = @code[i]
        if interpolated && c == '$' && i + 1 < @size
          case @code[i + 1]
          when '$'
            @masked[i] = @masked[i + 1] = ' '
            @code[i] = @code[i + 1] = ' ' if triple
            i += 2
            next
          when '"'
            # Scala 3 uses $" for a literal quote inside an interpolated
            # string. Leave triple-quoted delimiters to the quote-run logic.
            unless triple
              @masked[i] = @masked[i + 1] = ' '
              i += 2
              next
            end
          when '{'
            @masked[i] = ' '
            hole_start = i
            i, closed = scan(i + 2, hole: true, multiline: triple)
            unless closed
              clean_unclosed_hole(hole_start, i - 1)
              return {i, false}
            end
            next
          end
        end

        if triple
          # In a run of quotes the last three close the literal. Any
          # preceding quotes belong to the content.
          if c == '"' && i + 2 < @size && @code[i + 1] == '"' && @code[i + 2] == '"'
            while i < @size && @code[i] == '"'
              blank(i)
              i += 1
            end
            return {i, true}
          end
          blank(i) unless c == '\n' || c == '\r'
        else
          return {i + 1, false} if line_end?(c, i)
          @masked[i] = ' ' unless c == '\r'
          return {i + 1, true} if c == '"'
          if c == '\\' && i + 1 < @size
            # A backslash in a raw path can precede an interpolation.
            # Only $$ escapes a dollar sign.
            following = @code[i + 1]
            unless following.in?('\n', '\r') || (interpolated && following == '$')
              i += 1
              @masked[i] = ' '
            end
          end
        end
        i += 1
      end
      {i, false}
    end

    private def bailout_line?(pos : Int32, multiline : Bool) : Bool
      return false if pos >= @size
      if @code[pos] == '}'
        # A closing brace followed by more string content or the closing
        # quote completes a valid multiline interpolation.
        return pos + 1 == @size || (!multiline && @code[pos + 1].in?('\n', '\r'))
      end
      starts_with_keyword?(pos, "val ") ||
        starts_with_keyword?(pos, "def ") ||
        starts_with_keyword?(pos, "object ") ||
        starts_with_keyword?(pos, "class ")
    end

    private def starts_with_keyword?(pos : Int32, kw : String) : Bool
      return false if pos + kw.size > @size
      kw.each_char_with_index do |ch, idx|
        return false if @code[pos + idx] != ch
      end
      true
    end

    private def clean_unclosed_hole(start : Int32, end_pos : Int32)
      start.upto(end_pos) do |k|
        ch = @masked[k]
        if ch == '{' || ch == '}' || ch == '(' || ch == ')' || ch == '[' || ch == ']'
          @masked[k] = ' '
        end
      end
    end

    # A backticked identifier is code. Ignore embedded quotes and comment
    # markers and hide just the characters used by the structural helpers.
    private def scan_identifier(start : Int32) : Int32
      i = start + 1
      while i < @size
        case @code[i]
        when '`'
          return i + 1
        when '\r', '\n'
          break
        when '(', ')', '[', ']', '{', '}', ';'
          @masked[i] = ' '
        end
        i += 1
      end
      i
    end

    # A Scala symbol such as 'name has no closing quote. Consume only a
    # single character or escape followed immediately by a quote.
    private def char_literal_end(start : Int32) : Int32?
      i = start + 1
      return if i + 1 >= @size
      case @code[i]
      when '\r', '\n', '\''
        return
      when '\\'
        i += 1
        return if @code[i] == '\r' || @code[i] == '\n'
        if @code[i] == 'u'
          while i < @size && @code[i] == 'u'
            i += 1
          end
          4.times do
            return unless i < @size && @code[i].ascii_number?(16)
            i += 1
          end
        else
          i += 1
        end
      else
        i += 1
      end
      i + 1 if i < @size && @code[i] == '\''
    end

    # ---- structural helpers (character indices, over the structural view) ---
    #
    # `matching_delimiter`, `statement_end`, `skip_ranges` and `in_code?` come
    # from `Noir::MaskedLexer`. Only the Scala-specific views live here.

    # The code view bounds both widths because structural masking only
    # replaces characters with spaces. Share this calculation across views.
    @line_capacity : Int32?

    private def line_capacity : Int32
      @line_capacity ||= begin
        width = largest = 0
        @code.each do |char|
          if char == '\n'
            largest = Math.max(largest, width)
            width = 0
          else
            width += char.bytesize
          end
        end
        Math.max(largest, width)
      end
    end

    # Reuse a single line buffer, preserving String#lines semantics.
    private def render_lines(chars : Array(Char)) : Array(String)
      lines = [] of String
      buffer = Bytes.new(line_capacity)
      used = 0
      chars.each do |char|
        if char == '\n'
          used -= 1 if used > 0 && buffer[used - 1] == '\r'.ord
          lines << String.new(buffer[0, used])
          used = 0
        else
          char.each_byte do |byte|
            buffer[used] = byte
            used += 1
          end
        end
      end
      lines << String.new(buffer[0, used]) if used > 0
      lines
    end

    # Structural masked source split into lines (1:1 with `String#lines`).
    def masked_lines : Array(String)
      @masked_lines ||= render_lines(@masked)
    end

    # Code masked source split into lines (1:1 with `String#lines`). Comments
    # and triple-quote bodies are blanked; regular strings and chars kept.
    def code_lines : Array(String)
      @code_lines ||= render_lines(@code)
    end
  end
end
