require "./char_offsets"

module Noir
  # JSLiteralScanner provides utilities for scanning JavaScript source code
  # while properly skipping string literals, comments, template literals, and regex.
  # This ensures parenthesis/brace matching doesn't get confused by literals.
  #
  # Delimiter matching and argument extraction use character positions
  # unless the API explicitly names bytes. Masks preserve byte offsets
  # for regex matches, except for blank_comments which preserves columns.
  module JSLiteralScanner
    # Result of scanning with literal awareness
    struct ScanResult
      getter content : String
      getter end_pos : Int32

      def initialize(@content : String, @end_pos : Int32)
      end
    end

    # Keywords that can precede a regex literal in JavaScript
    REGEX_PRECEDING_KEYWORDS = ["return", "case", "throw", "in", "of", "typeof", "instanceof", "void", "delete", "new", "yield", "await"]

    # Words a string operand may follow with no space between (minified
    # `import{a}from"./x"`, `export*from"./x"`, `await"x"`). Not `else`/`do`:
    # JSX prose writes `else's` and `do's` far more often than code does.
    STRING_PRECEDING_KEYWORDS = REGEX_PRECEDING_KEYWORDS + ["from", "import", "export"]

    # Characters that can precede a regex literal (operators/punctuation expecting expression).
    # '<' is deliberately absent: `a < /re/` is never written, while JSX
    # closing tags (`</div>`) put a '/' after '<' on every other line.
    REGEX_PRECEDING_CHARS = Set{'(', '[', '{', ',', ':', ';', '=', '!', '&', '|', '?', '+', '-', '*', '%', '>', '~', '^'}

    # Schemes whose `://` in JSX text is not a comment (see `url_slashes?`).
    URL_SCHEMES = {"http", "https"}

    # Longer identifiers cannot match any operand keyword.
    KEYWORD_WINDOW = 12

    # The public character API maps only the two offsets. The scanner and
    # the copied argument text stay in the source's original UTF-8 bytes.
    def self.extract_paren_content(content : String, start_pos : Int32) : ScanResult?
      return unless 0 <= start_pos < content.size
      return extract_paren_content_at_byte(content, start_pos) if single_byte?(content)

      start = content.char_index_to_byte_index(start_pos) || return
      result = extract_paren_content_at_byte(content, start) || return
      stop = content.byte_index_to_char_index(result.end_pos) || return
      ScanResult.new(result.content, stop)
    end

    # Find matching closing brace, skipping literals
    def self.find_matching_brace(content : String, open_brace_idx : Int32) : Int32?
      if single_byte?(content)
        find_matching_impl(content.to_slice, open_brace_idx, '{', '}')
      else
        find_matching_impl(content.chars, open_brace_idx, '{', '}')
      end
    end

    # Find matching closing paren, skipping literals
    def self.find_matching_paren(content : String, open_paren_idx : Int32) : Int32?
      if single_byte?(content)
        find_matching_impl(content.to_slice, open_paren_idx, '(', ')')
      else
        find_matching_impl(content.chars, open_paren_idx, '(', ')')
      end
    end

    # Find matching closing bracket, skipping literals
    def self.find_matching_bracket(content : String, open_bracket_idx : Int32) : Int32?
      if single_byte?(content)
        find_matching_impl(content.to_slice, open_bracket_idx, '[', ']')
      else
        find_matching_impl(content.chars, open_bracket_idx, '[', ']')
      end
    end

    # The same over a string's already materialized `chars`, for a caller
    # matching many delimiters in one non-ASCII string: the `String` forms
    # above re-materialize it on every call.
    def self.find_matching_brace(chars : Array(Char), open_brace_idx : Int32) : Int32?
      find_matching_impl(chars, open_brace_idx, '{', '}')
    end

    def self.find_matching_paren(chars : Array(Char), open_paren_idx : Int32) : Int32?
      find_matching_impl(chars, open_paren_idx, '(', ')')
    end

    # The char forms above over a prebuilt `CharOffsets`: same answers, but a
    # per-route caller on a non-ASCII file reuses one `chars` array instead
    # of rebuilding it per call.
    def self.find_matching_brace(offsets : CharOffsets, open_brace_idx : Int32) : Int32?
      return find_matching_brace(offsets.content, open_brace_idx) if offsets.ascii?
      find_matching_impl(offsets.chars, open_brace_idx, '{', '}')
    end

    def self.find_matching_paren(offsets : CharOffsets, open_paren_idx : Int32) : Int32?
      return find_matching_paren(offsets.content, open_paren_idx) if offsets.ascii?
      find_matching_impl(offsets.chars, open_paren_idx, '(', ')')
    end

    # BYTE-offset variants over the raw UTF-8 bytes, for any content. Every
    # delimiter, quote and comment marker is ASCII and no byte of a
    # multi-byte char is, so non-ASCII text is just opaque bytes here — and
    # the walk costs only the distance scanned, where the char variants above
    # materialize `content.chars` on every call once a file is non-ASCII.
    def self.find_matching_brace_at_byte(content : String, open_brace_byte : Int32) : Int32?
      find_matching_impl(content.to_slice, open_brace_byte, '{', '}')
    end

    def self.find_matching_paren_at_byte(content : String, open_paren_byte : Int32) : Int32?
      find_matching_impl(content.to_slice, open_paren_byte, '(', ')')
    end

    # `content` with every comment and string, template and regex literal
    # blanked to spaces byte for byte (newlines kept), so a pattern run over
    # the result only matches code, and its byte offsets index `content`.
    # Optionally retain executable code inside template `${...}` expressions.
    def self.blank_literals(content : String, preserve_template_expressions : Bool = false) : String
      src = content.to_slice
      String.new(src.size) do |buffer|
        blanked = Bytes.new(buffer, src.size)
        src.copy_to(blanked)
        visible = preserve_template_expressions ? blanked : nil
        scan_code(src, 0, nil, nil, visible) do |start, stop, _comment|
          next if visible && src[start] == '`'.ord
          blank_range(blanked, start, stop)
        end
        {src.size, 0}
      end
    end

    private def self.blank_range(bytes : Bytes, start : Int32, stop : Int32) : Nil
      i = start
      while i < stop
        if bytes[i] == 0xe2 && line_terminator?(bytes, i)
          i += 3
        else
          bytes[i] = 0x20_u8 unless bytes[i].in?(0x0a, 0x0d)
          i += 1
        end
      end
    end

    # Preserve character positions for the route parser. Write the original
    # source between comments, and emit one space per comment codepoint.
    def self.blank_comments(content : String) : String
      src = content.to_slice
      from = 0
      builder = nil
      scan_code(src, 0, nil, nil) do |start, stop, comment|
        next unless comment
        io = builder ||= String::Builder.new(content.bytesize)
        io.write(src[from, start - from])
        (start...stop).each do |i|
          byte = src[i]
          next if (byte & 0xc0) == 0x80
          if byte == 0xe2 && line_terminator?(src, i)
            io.write(src[i, 3])
          else
            io.write_byte(byte.in?(0x0a, 0x0d) ? byte : 0x20_u8)
          end
        end
        from = stop
      end
      return content unless io = builder
      io.write(src[from, src.size - from])
      io.to_s
    end

    # Extract a call's arguments. Copy whole spans between comments rather
    # than rebuilding the source one character at a time. Without comments
    # there is just one byte slice, even for non-ASCII arguments.
    def self.extract_paren_content_at_byte(content : String, start_byte : Int32) : ScanResult?
      return unless 0 <= start_byte < content.bytesize

      src = content.to_slice
      from = start_byte
      builder = nil
      finish = scan_code(src, start_byte, '(', ')') do |start, stop, comment|
        next unless comment
        io = builder ||= String::Builder.new
        io.write(src[from, start - from])
        from = stop
      end
      text = if io = builder
               io.write(src[from, finish - from])
               io.to_s
             else
               content.byte_slice(from, finish - from)
             end
      ScanResult.new(text, finish)
    end

    # --- indexed char access (ASCII byte slice / char array) ---

    # O(1) ASCII probe: a UTF-8 string is all-ASCII iff its char count
    # equals its byte count, and `String#size` is computed once per string
    # then cached. (`String#ascii_only?` instead re-scans every byte on
    # each call, which would put an O(n) toll on every dispatch — measured
    # as an 86× slowdown on repeated brace matching over the same file.)
    private def self.single_byte?(content : String) : Bool
      content.bytesize == content.size
    end

    private def self.chr(src : Bytes, i : Int32) : Char
      # A byte of a multi-byte char maps to U+0080..U+00FF, which never
      # equals the ASCII syntax the scanner compares against.
      src[i].unsafe_chr
    end

    private def self.chr(src : Array(Char), i : Int32) : Char
      src[i]
    end

    private def self.line_terminator?(src : Bytes, pos : Int32) : Bool
      byte = src[pos]
      byte == 0x0a || byte == 0x0d ||
        (byte == 0xe2 && pos + 2 < src.size && src[pos + 1] == 0x80 && src[pos + 2].in?(0xa8, 0xa9))
    end

    private def self.line_terminator?(src : Array(Char), pos : Int32) : Bool
      src[pos].in?('\n', '\r', '\u2028', '\u2029')
    end

    private def self.word_string(src : Bytes, from : Int32, to : Int32) : String
      String.new(src[from, to - from])
    end

    private def self.word_string(src : Array(Char), from : Int32, to : Int32) : String
      src[from...to].join
    end

    # --- core scanners ---

    # Match one delimiter pair, or scan through EOF for masking. Yield each
    # literal/comment span once. A run of comments is trivia for the next
    # slash, so look behind its first comment when deciding regex vs division.
    private def self.scan_code(src, start : Int32, opening : Char?, closing : Char?, visible : Bytes? = nil, &)
      size = src.size
      depth = 0
      pos = start
      regex_floor = 0
      trivia = nil
      while pos < size
        c = chr(src, pos)
        if c == '/' || (pos == 0 && c == '#')
          if stop = comment_end(src, size, pos)
            trivia ||= pos
            yield pos, stop, true
            pos = after_comment(src, size, stop)
            next
          end
          if c == '/' && pos >= regex_floor && regex_start?(src, trivia || pos, start)
            stop, closed = regex_literal_end(src, size, pos)
            if closed
              yield pos, stop, false
              pos = stop
              trivia = nil
              next
            end
            regex_floor = stop
          end
        end

        trivia = nil
        if c == '`'
          stop = template_literal_end(src, size, pos, visible)
          yield pos, stop, false
          pos = stop
        elsif (c == '"' || c == '\'') && quote_opens_string?(src, pos)
          stop = string_end(src, size, pos)
          yield pos, stop, false
          pos = stop
        else
          if c == closing
            return pos if depth == 0
            depth -= 1
          elsif c == opening
            depth += 1
          end
          pos += 1
        end
      end
      size
    end

    private def self.comment_end(src, size : Int32, pos : Int32) : Int32?
      return if pos + 1 >= size
      if chr(src, pos) == '#'
        return unless pos == 0 && chr(src, 1) == '!'
      else
        return block_comment_end(src, size, pos) if chr(src, pos + 1) == '*'
        return if chr(src, pos + 1) != '/' || url_slashes?(src, pos)
      end
      pos += 2
      while pos < size && !line_terminator?(src, pos)
        pos += 1
      end
      pos
    end

    # Whitespace belongs to the source span, not to the comment. Move the
    # scanner past it without removing it from the caller's output.
    private def self.after_comment(src, size : Int32, pos : Int32) : Int32
      while pos < size
        if src.is_a?(Bytes) && src[pos] == 0xe2 && line_terminator?(src, pos)
          pos += 3
        elsif chr(src, pos).whitespace?
          pos += 1
        else
          break
        end
      end
      pos
    end

    private def self.string_end(src, size : Int32, pos : Int32) : Int32
      quote = chr(src, pos)
      pos += 1
      while pos < size
        c = chr(src, pos)
        return pos + 1 if c == quote
        return pos if c == '\n' || c == '\r'
        if c == '\\' && pos + 1 < size
          pos += 1
          pos += 1 if chr(src, pos) == '\r' && pos + 1 < size && chr(src, pos + 1) == '\n'
        end
        pos += 1
      end
      size
    end

    # End (exclusive) of the template literal whose opening backtick is at
    # `pos`, or `size` when it never closes. `${ … }` substitutions are
    # tracked with their own brace depth, so a nested template
    # (`${items.map(i => `<li>${i}</li>`)}`), a string or a `}` inside a
    # substitution does not end the outer literal early. Each stack entry
    # is either TEMPLATE_TEXT or the brace depth of an open substitution;
    # an explicit stack keeps hostile nesting off the call stack.
    TEMPLATE_TEXT = -1

    # With a destination mask, blank template text and non-code spans in
    # place. Never recursively rescan or copy each nested substitution.
    def self.template_literal_end(src, size : Int32, pos : Int32, visible : Bytes? = nil) : Int32
      stack = [TEMPLATE_TEXT]
      regex_floor = 0
      text_start = pos
      open_expression = nil
      trivia = nil
      pos += 1
      while pos < size
        c = chr(src, pos)
        if stack.last == TEMPLATE_TEXT
          if c == '\\'
            pos += 2
            next
          elsif c == '`'
            blank_range(visible, text_start, pos + 1) if visible
            stack.pop
            return pos + 1 if stack.empty?
          elsif c == '$' && pos + 1 < size && chr(src, pos + 1) == '{'
            blank_range(visible, text_start, pos + 2) if visible
            open_expression = pos if stack.size == 1
            stack << 0
            pos += 1
          end
        else
          if c == '/'
            if stop = comment_end(src, size, pos)
              trivia ||= pos
              blank_range(visible, pos, stop) if visible
              pos = after_comment(src, size, stop)
              next
            elsif pos >= regex_floor && regex_start?(src, trivia || pos)
              stop, closed = regex_literal_end(src, size, pos)
              if closed
                blank_range(visible, pos, stop) if visible
                pos = stop
                trivia = nil
                next
              end
              regex_floor = stop
            end
          end
          trivia = nil
          case c
          when '`'
            text_start = pos
            stack << TEMPLATE_TEXT
          when '\'', '"'
            stop = string_end(src, size, pos)
            blank_range(visible, pos, stop) if visible
            pos = stop
            next
          when '{'
            stack[-1] += 1
          when '}'
            if stack.last == 0
              stack.pop
              open_expression = nil if stack.size == 1
              text_start = pos
            else
              stack[-1] -= 1
            end
          end
        end
        pos += 1
      end
      # No closing brace means the expression was never confirmed as code.
      blank_range(visible, open_expression || text_start, size) if visible
      size
    end

    # Scans the regex literal whose opening '/' is at `pos`. Returns
    # `{end, true}` (end exclusive, flags included) when it closes, or
    # `{line_end, false}` when no closing '/' appears before the newline (or
    # EOF) at `line_end`. A regex literal cannot span lines, so a '/' the
    # context rule misjudged (a JSX `</tag>`, `a++ / 2`) is division, not a
    # regex that swallows the rest of the file. Callers treat every '/'
    # before `line_end` as division afterwards.
    def self.regex_literal_end(src, size : Int32, pos : Int32) : Tuple(Int32, Bool)
      pos += 1
      in_char_class = false
      while pos < size
        c = chr(src, pos)
        return {pos, false} if line_terminator?(src, pos)
        if c == '\\'
          return {pos + 1, false} if pos + 1 < size && line_terminator?(src, pos + 1)
          pos += 2
          next
        elsif c == '[' && !in_char_class
          in_char_class = true
        elsif c == ']' && in_char_class
          in_char_class = false
        elsif c == '/' && !in_char_class
          pos += 1
          while pos < size && regex_flag?(chr(src, pos))
            pos += 1
          end
          return {pos, true}
        end
        pos += 1
      end
      {size, false}
    end

    def self.regex_flag?(char : Char) : Bool
      char.in?('g', 'i', 'm', 's', 'u', 'y', 'd', 'v')
    end

    # The single rule for "can a '/' here start a regex literal?".
    #
    # `last_char` is the last non-whitespace character of the code scanned
    # so far (nil when nothing has been scanned yet) and `last_word` is the
    # identifier that ends at `last_char`, or "" when `last_char` is
    # punctuation. Every JavaScript scanner in the tree asks this question —
    # the literal scanners below, `JSRouteExtractor.strip_js_comments` and
    # `JSLexer#looks_like_regex?` — and they must agree: a '/' misread as
    # division lets the regex body's quotes and `//` open a string or a
    # comment that runs to EOF, which silently drops every route in the file.
    #
    # `before_last` is the raw character just before `last_char`: a '/'
    # after `i++` / `i--` is division, not a regex.
    def self.regex_context?(last_char : Char?, last_word : String, before_last : Char? = nil) : Bool
      return false unless last_char
      return false if (last_char == '+' || last_char == '-') && before_last == last_char
      return true if REGEX_PRECEDING_CHARS.includes?(last_char)
      return false if last_word.empty?
      REGEX_PRECEDING_KEYWORDS.includes?(last_word)
    end

    private def self.word_char?(char : Char) : Bool
      char.alphanumeric? || char == '_' || char == '$'
    end

    private def self.find_matching_impl(src, open_idx : Int32, open_char : Char, close_char : Char) : Int32?
      return unless 0 <= open_idx < src.size && chr(src, open_idx) == open_char
      stop = scan_code(src, open_idx + 1, open_char, close_char) { }
      stop if stop < src.size
    end

    private def self.block_comment_end(src, size : Int32, pos : Int32) : Int32
      pos += 2
      while pos + 1 < size
        return pos + 2 if chr(src, pos) == '*' && chr(src, pos + 1) == '/'
        pos += 1
      end
      size
    end

    # Does the quote at `pos` open a string literal? JavaScript never puts
    # a string right after a name, so a quote glued to a word is prose: JSX
    # text such as `<p>We don't track you</p>`, whose apostrophe would
    # otherwise open a string that hides every delimiter after it. Keywords
    # that take an operand are the exception (`return'x'`, minified
    # `case"a":`). Non-ASCII counts as a word char, so the byte and char
    # walks agree on a multi-byte letter before the quote.
    def self.quote_opens_string?(src, pos : Int32) : Bool
      return true if pos == 0 || !ident_char?(chr(src, pos - 1))
      return true if before_space(src, pos, 0) < pos

      # Stop past the longest keyword: a longer word is no keyword.
      start = pos - 1
      while start > 0 && pos - start <= KEYWORD_WINDOW && ident_char?(chr(src, start - 1))
        start -= 1
      end
      STRING_PRECEDING_KEYWORDS.includes?(word_string(src, start, pos))
    end

    # Are the `//` at `pos` the slashes of an `http://` / `https://` URL in
    # JSX text (`<p>Docs at https://hono.dev</p>`) rather than a comment
    # opener? Code never glues a comment to a bare `http:` and a non-space
    # char. Not a comment, the `//` then reads as an empty regex after ':'.
    def self.url_slashes?(src, pos : Int32) : Bool
      return false unless pos >= 5 && pos + 2 < src.size
      return false if chr(src, pos - 1) != ':' || chr(src, pos + 2).whitespace?

      start = pos - 1
      while start > 0 && pos - 1 - start < 5 && chr(src, start - 1).ascii_letter?
        start -= 1
      end
      return false if start > 0 && ident_char?(chr(src, start - 1))
      URL_SCHEMES.includes?(word_string(src, start, pos - 1).downcase)
    end

    private def self.ident_char?(char : Char) : Bool
      word_char?(char) || char.ord >= 0x80
    end

    # On the byte path, skip all three bytes of a Unicode line separator.
    private def self.before_space(src, pos : Int32, first : Int32) : Int32
      while pos > first
        if src.is_a?(Bytes) && pos - first >= 3 && src[pos - 3] == 0xe2 && line_terminator?(src, pos - 3)
          pos -= 3
        elsif chr(src, pos - 1).whitespace?
          pos -= 1
        else
          break
        end
      end
      pos
    end

    private def self.regex_start?(src, pos : Int32, first : Int32 = 0) : Bool
      stop = before_space(src, pos, first)
      return true if stop == first
      last = chr(src, stop - 1)
      unless word_char?(last)
        before = stop - first > 1 ? chr(src, stop - 2) : nil
        return regex_context?(last, "", before)
      end

      start = stop - 1
      while start > first && ident_char?(chr(src, start - 1)) && before_space(src, start, first) == start
        start -= 1
        return false if stop - start > KEYWORD_WINDOW
      end
      return false unless regex_context?(last, word_string(src, start, stop))
      # Property names are values even when spelled like keywords.
      prev = before_space(src, start, first)
      prev == first || chr(src, prev - 1) != '.'
    end
  end
end
