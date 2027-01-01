require "../utils/js_literal_scanner"
require "../utils/js_string_literal"

module Noir
  # JSToken represents a simple token in JavaScript code.
  class JSToken
    getter type : Symbol
    getter value : String
    getter position : Int32

    def initialize(@type : Symbol, @value : String, @position : Int32)
    end

    def to_s
      "#{@type}(#{@value})"
    end
  end

  # JSLexer is a simple JavaScript lexer for route detection
  class JSLexer
    @chars : Bytes | Array(Char)
    @size : Int32
    @ascii_source : String?
    @position : Int32 = -1
    @current_char : Char = '\0'
    @tokens : Array(JSToken) = [] of JSToken
    # End of the line on which a regex scan last failed; every '/' before
    # it is division, so one long line is not re-scanned per '/'.
    @regex_floor : Int32 = 0

    def initialize(source : String)
      # ASCII byte and character offsets coincide. Keep a view of those
      # bytes and materialize characters only when UTF-8 needs indexing.
      @size = source.size
      if source.bytesize == @size
        @ascii_source = source
        @chars = source.to_slice
      else
        @chars = source.chars
      end
    end

    private def char_at(index : Int32) : Char
      chars = @chars
      chars.is_a?(Bytes) ? chars[index].unsafe_chr : chars[index]
    end

    def tokenize : Array(JSToken)
      # A caller may still hold the previous result. Rewind without
      # clearing that array or allocating a second one on the first pass.
      @tokens = [] of JSToken if @position >= 0
      @position = 0
      @current_char = @size > 0 ? char_at(0) : '\0'
      @regex_floor = 0

      # NUL can occur in source text, including comments and literals.
      while @position < @size
        case @current_char
        when .whitespace?
          skip_whitespace
        when '('
          add_token(:lparen, "(")
          advance
        when ')'
          add_token(:rparen, ")")
          advance
        when '{'
          add_token(:lbrace, "{")
          advance
        when '}'
          add_token(:rbrace, "}")
          advance
        when '['
          add_token(:lbracket, "[")
          advance
        when ']'
          add_token(:rbracket, "]")
          advance
        when ','
          add_token(:comma, ",")
          advance
        when ':'
          add_token(:colon, ":")
          advance
        when ';'
          add_token(:semicolon, ";")
          advance
        when '.'
          if peek.ascii_number?
            tokenize_number
          else
            add_token(:dot, ".")
            advance
          end
        when '"', '\''
          if JSLiteralScanner.quote_opens_string?(@chars, @position)
            tokenize_string
          else
            # Prose apostrophe (JSX text such as `don't`), not a string.
            add_token(:unknown, @current_char.to_s)
            advance
          end
        when '`'
          tokenize_template_literal
        when '+'
          add_token(:plus, "+")
          advance
        when '='
          add_token(:assign, "=")
          advance
        when '#'
          if @position == 0 && peek == '!'
            skip_line_comment
          elsif identifier_start?(peek)
            tokenize_identifier(private_name: true)
          else
            add_token(:unknown, "#")
            advance
          end
        when '?'
          # `app?.get(...)` and `app.route(... )?.get(...)` have the same
          # member-call shape as their non-optional counterparts for route
          # extraction. Keep the dot's source position and omit only the
          # optional-chain marker. `?.` cannot start a decimal literal.
          if peek == '.' && !(@position + 2 < @size && char_at(@position + 2).ascii_number?)
            @tokens << JSToken.new(:dot, ".", @position + 1)
            advance
            advance
          else
            add_token(:unknown, "?")
            advance
          end
        when '/'
          if peek == '/' && !JSLiteralScanner.url_slashes?(@chars, @position) # Single line comment
            skip_line_comment
          elsif peek == '*' # Multi line comment
            skip_multiline_comment
          elsif !tokenize_regex?
            add_token(:operator, "/")
            advance
          end
        when '0'..'9'
          tokenize_number
        else
          if identifier_start?(@current_char)
            tokenize_identifier
          else
            add_token(:unknown, @current_char.to_s)
            advance
          end
        end
      end

      @tokens
    end

    private def add_token(type : Symbol, value : String, position : Int32 = @position)
      @tokens << JSToken.new(type, value, position)
    end

    private def advance
      @position += 1
      @current_char = @position < @size ? char_at(@position) : '\0'
    end

    private def peek
      @position + 1 < @size ? char_at(@position + 1) : '\0'
    end

    private def skip_whitespace
      while @current_char.whitespace?
        advance
      end
    end

    private def skip_line_comment
      # Skip // or #!
      advance
      advance

      # Skip until end of line or end of file
      while @position < @size && !@current_char.in?('\n', '\r', '\u2028', '\u2029')
        advance
      end
    end

    private def skip_multiline_comment
      # Skip the /*
      advance
      advance

      # Skip until */ or end of file
      while @position < @size && !(@current_char == '*' && peek == '/')
        advance
      end

      # Skip the */
      if @position < @size
        advance
        advance
      end
    end

    private def tokenize_string
      quote_char = @current_char
      start = @position
      # Scan only this literal's byte range. Do not allocate a prefix
      # before discovering an escape that needs the builder fallback.
      if source = @ascii_source
        if stop = source.byte_index(quote_char, start + 1)
          raw = source.to_slice[start + 1, stop - start - 1]
          unless raw.index(0x5c_u8) || raw.index(0x0a_u8) || raw.index(0x0d_u8)
            @position = stop + 1
            @current_char = @position < @size ? char_at(@position) : '\0'
            add_token(:string, source.byte_slice(start + 1, raw.size), start)
            return
          end
        end
      end
      advance
      needs_decode = false
      string_value = String.build do |io|
        while @position < @size && @current_char != quote_char && @current_char != '\n' && @current_char != '\r'
          if @current_char == '\\'
            escaped = peek
            if escaped == quote_char || escaped == '\\'
              advance
            elsif escaped.in?('\n', '\r', '\u2028', '\u2029')
              advance
              advance if @current_char == '\r' && peek == '\n'
              advance
              next
            else
              needs_decode = true
            end
          end
          io << @current_char
          advance
        end
      end
      advance if @current_char == quote_char
      if needs_decode
        raw = token_text(start)
        if decoded = JSStringLiteral.decode(raw)
          string_value = decoded
        else
          add_token(:unknown, raw, start)
          return
        end
      end
      add_token(:string, string_value, start)
    end

    # Keep the original spelling, including separators and BigInt suffixes.
    # Only consume a prefix or exponent when a digit follows it.
    private def tokenize_number
      start = @position
      base = radix_prefix
      if base
        advance
        advance
      end
      consume_digits(base || 10)
      if @current_char == 'n'
        advance
      elsif !base
        if @current_char == '.'
          advance
          consume_digits
        end
        consume_exponent
      end
      add_token(:number, token_text(start), start)
    end

    private def radix_prefix : Int32?
      return unless @current_char == '0' && @position + 2 < @size

      base = case peek
             when 'x', 'X' then 16
             when 'b', 'B' then 2
             when 'o', 'O' then 8
             else               return
             end
      base if char_at(@position + 2).ascii_number?(base)
    end

    private def consume_digits(base = 10)
      while @current_char.ascii_number?(base)
        advance
        advance if @current_char == '_' && peek.ascii_number?(base)
      end
    end

    private def consume_exponent
      return unless @current_char.in?('e', 'E')
      signed = peek.in?('+', '-')
      first = @position + (signed ? 2 : 1)
      return unless first < @size && char_at(first).ascii_number?

      advance
      advance if signed
      consume_digits
    end

    private def tokenize_template_literal
      start = @position
      # The end comes from the shared scanner, which tracks `${ … }`
      # nesting: stopping at the first backtick cut
      # `${items.map(i => `<li>${i}</li>`)}` in two and lexed the rest of
      # the file out of phase.
      stop = JSLiteralScanner.template_literal_end(@chars, @size, @position)
      body_end = stop > @position + 1 && char_at(stop - 1) == '`' ? stop - 1 : stop
      # The scanner already visited the body. Slice it once instead of
      # emitting it character by character in a second full pass.
      template_value = token_text(start + 1, body_end)
      if template_value.includes?('\\') || template_value.includes?('\r')
        if decoded = JSStringLiteral.decode(token_text(start, stop))
          @position = stop
          @current_char = @position < @size ? char_at(@position) : '\0'
          kind = decoded.includes?("${") ? :string : :template_literal
          add_token(kind, decoded, start)
          return
        end
      end
      template_value = template_value.gsub(/\\([`\\])/, "\\1") if template_value.includes?('\\')
      @position = stop
      @current_char = @position < @size ? char_at(@position) : '\0'

      add_token(:template_literal, template_value, start)
    end

    # On ASCII input the character offsets are also byte offsets.
    # Otherwise copy just this token from the indexed chars to avoid
    # walking the source prefix.
    private def token_text(start : Int32, stop : Int32 = @position) : String
      length = stop - start
      if source = @ascii_source
        return source.byte_slice(start, length)
      end
      String.build(length) do |io|
        (start...stop).each { |i| io << char_at(i) }
      end
    end

    # ECMAScript uses Unicode ID_Start and ID_Continue plus $, _ and
    # join controls. Use categories supported by older PCRE2 versions.
    # U+2E2F is a letter excluded by Pattern_Syntax.
    OTHER_START = /[\p{Nl}\x{1885}\x{1886}\x{2118}\x{212E}\x{309B}\x{309C}]/
    OTHER_PART  = /[\p{Mn}\p{Mc}\p{Nd}\p{Pc}\x{B7}\x{387}\x{1369}-\x{1371}\x{19DA}\x{200C}\x{200D}\x{30FB}\x{FF65}]/

    private def identifier_start?(char : Char) : Bool
      return char.ascii_letter? || char == '_' || char == '$' if char.ascii?
      char.ord != 0x2E2F && (char.letter? || char.to_s.matches?(OTHER_START))
    end

    private def identifier_part?(char : Char) : Bool
      return char.ascii_alphanumeric? || char == '_' || char == '$' if char.ascii?
      identifier_start?(char) || char.to_s.matches?(OTHER_PART)
    end

    private def tokenize_identifier(private_name = false)
      start = @position
      advance if private_name # Include the leading hash in the token.
      advance
      while identifier_part?(@current_char)
        advance
      end
      identifier = token_text(start)
      if private_name
        add_token(:private_identifier, identifier, start)
        return
      end

      # Check if it's a keyword
      case identifier
      when "function", "async", "const", "let", "var", "return", "if", "else", "for", "while",
           "case", "default", "break", "continue", "switch", "try", "catch", "finally", "throw",
           "new", "delete", "typeof", "instanceof", "void", "in", "of", "do", "class", "extends",
           "super", "this", "import", "export", "from", "as", "yield", "await", "static"
        add_token(:keyword, identifier, start)
      when "true", "false", "null", "undefined"
        add_token(:literal, identifier, start)
      else
        # Check for HTTP methods case-insensitively
        lower_identifier = identifier.downcase(:ascii)
        if lower_identifier == "get" || lower_identifier == "post" || lower_identifier == "put" ||
           lower_identifier == "delete" || lower_identifier == "options" || lower_identifier == "head" ||
           lower_identifier == "patch" || lower_identifier == "del" || lower_identifier == "all" ||
           lower_identifier == "query"
          add_token(:http_method, identifier, start)
        else
          add_token(:identifier, identifier, start)
        end
      end
    end

    # Heuristic to determine if '/' starts a regex literal.
    #
    # The rule itself lives in `JSLiteralScanner.regex_context?` — this only
    # maps the last token onto the (last significant char, trailing word)
    # pair that rule takes. Keeping one copy matters: the lexer used to
    # accept a much shorter list of preceding tokens than the scanner, so
    # `(s) => /["']/.test(s)` lexed the '/' as division and the following
    # quote opened a string token that ran to EOF, losing every route in
    # the file.
    private def looks_like_regex? : Bool
      return true if @tokens.empty?

      last_token = @tokens.last

      case last_token.type
      when :string, :template_literal, :regex
        # Literal payloads: the token's value is data, not code, so its last
        # character says nothing about what follows the closing delimiter.
        # A '/' after a completed literal is always division.
        false
      when :keyword
        return false if @tokens.size > 1 && @tokens[-2].type == :dot
        JSLiteralScanner.regex_context?(last_token.value[-1]?, last_token.value)
      when :plus, :unknown
        # An adjacent identical operator token makes `i++ /` division.
        prev = @tokens.size > 1 ? @tokens[-2] : nil
        before = prev && prev.position + 1 == last_token.position ? prev.value[-1]? : nil
        JSLiteralScanner.regex_context?(last_token.value[-1]?, "", before)
      else
        # Punctuation, operators and `:unknown` (where '!' and the '>' of
        # '=>' land) each carry a single character; identifiers, numbers and
        # closing brackets end in a character the shared set rejects, so the
        # same probe covers them without a per-type list.
        JSLiteralScanner.regex_context?(last_token.value[-1]?, "")
      end
    end

    # A '/' in regex context opens a regex only if it closes on its line.
    private def tokenize_regex? : Bool
      return false if @position < @regex_floor || !looks_like_regex?
      start = @position
      stop, closed = JSLiteralScanner.regex_literal_end(@chars, @size, start)
      unless closed
        @regex_floor = stop
        return false
      end

      # The scanner already located the closing slash and flags. Replace
      # only that slash with the token separator, leaving escapes intact.
      slash = stop - 1
      while char_at(slash) != '/'
        slash -= 1
      end
      value = if source = @ascii_source
                length = stop - start - 1
                String.new(length) do |buffer|
                  source.to_slice[start + 1, length].copy_to(Bytes.new(buffer, length))
                  buffer[slash - start - 1] = 0_u8
                  {length, length}
                end
              else
                String.build(stop - start - 1) do |io|
                  (start + 1...stop).each { |i| io << (i == slash ? '\0' : char_at(i)) }
                end
              end
      @position = stop
      @current_char = stop < @size ? char_at(stop) : '\0'
      add_token(:regex, value, start)
      true
    end
  end
end
