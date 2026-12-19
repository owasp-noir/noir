require "../models/file_role"

module Noir
  # Low-level Clojure reader primitives, shared by the callee extractor in this
  # directory and by the Clojure framework analyzers, so the two never drift again.
  #
  # Every offset here is a *byte* offset into the raw source (`byte_at`), never a
  # character index, so the values stay usable with `String#byte_slice` on sources
  # containing non-ASCII text.
  module ClojureScanner
    extend self

    # Advance past a `;` line comment, stopping on the newline that ends it.
    def skip_comment(source : String, index : Int32, limit : Int32) : Int32
      i = index
      while i < limit && source.byte_at(i).unsafe_chr != '\n'
        i += 1
      end
      i
    end

    # Advance from the opening `"` of a string literal to its closing quote,
    # honouring `\` escapes. Returns the last in-range offset when the literal
    # is unterminated so callers still make progress.
    def skip_string(source : String, index : Int32, limit : Int32) : Int32
      i = index + 1
      escaping = false

      while i < limit
        char = source.byte_at(i).unsafe_chr
        if escaping
          escaping = false
        elsif char == '\\'
          escaping = true
        elsif char == '"'
          return i
        end
        i += 1
      end

      limit - 1
    end

    # Advance from the `\` that opens a character literal to the literal's last
    # byte (the same "last byte consumed" contract as `skip_string`).
    #
    # Clojure character literals are `\a`, `\"`, `\(`, `\\`, `\;` (a single
    # character, reader-significant ones included), the named forms `\newline`,
    # `\space`, `\tab`, `\formfeed`, `\backspace` and `\return`, `\uXXXX` and
    # `\oNNN`. Without this, `\"` opens a string that runs to the next quote in
    # the file and `\(` counts as a real open paren, so depth accounting — and
    # with it every route below the literal — collapses.
    def skip_char_literal(source : String, index : Int32, limit : Int32) : Int32
      # A trailing backslash at the very end of the range has nothing to consume.
      return index if index + 1 >= limit

      # The character right after the backslash always belongs to the literal,
      # whatever it is: in `\\` the escaped-looking backslash *is* the character
      # and the literal ends there, and `\;` is a semicolon, not a comment.
      last = index + 1

      # Named, unicode and octal literals run longer than one character. Take the
      # whole token so `\newline` cannot leave `ewline` behind to be read as a
      # symbol.
      if source.byte_at(last).unsafe_chr.ascii_alphanumeric?
        while last + 1 < limit && source.byte_at(last + 1).unsafe_chr.ascii_alphanumeric?
          last += 1
        end
      end

      last
    end

    # Return a same-byte-length source view with comments replaced by spaces,
    # while retaining string literals for callers that need their values (for
    # example option/path extraction). Newlines and offsets remain unchanged.
    def mask_comments(source : String) : String
      mask_source(source, mask_strings: false)
    end

    # Return a same-byte-length view containing only code. Comments, strings
    # and character literals become spaces, preserving newlines and offsets
    # for source-wide marker checks.
    def mask_code(source : String) : String
      mask_source(source, mask_strings: true)
    end

    # Build both views in one lexical pass for analyzers that need executable
    # markers and comment-free literal values on the same file.
    def mask_views(source : String) : Tuple(String, String)
      comment_view = IO::Memory.new
      code_view = IO::Memory.new
      i = 0
      limit = source.bytesize
      while i < limit
        char = source.byte_at(i).unsafe_chr
        if char == ';'
          last = skip_comment(source, i, limit)
          write_masked(comment_view, source, i, last)
          write_masked(code_view, source, i, last)
          i = last
        elsif char == '"'
          last = skip_string(source, i, limit) + 1
          comment_view.write(source.to_slice[i, last - i])
          write_masked(code_view, source, i, last)
          i = last
        elsif char == '\\'
          last = skip_char_literal(source, i, limit) + 1
          comment_view.write(source.to_slice[i, last - i])
          write_masked(code_view, source, i, last)
          i = last
        else
          comment_view.write_byte(source.byte_at(i))
          code_view.write_byte(source.byte_at(i))
          i += 1
        end
      end
      {String.new(comment_view.to_slice), String.new(code_view.to_slice)}
    end

    private def write_masked(output : IO::Memory, source : String, start : Int32, limit : Int32) : Nil
      i = start
      while i < limit
        output.write_byte(source.byte_at(i) == '\n'.ord.to_u8 ? '\n'.ord.to_u8 : ' '.ord.to_u8)
        i += 1
      end
    end

    private def mask_source(source : String, mask_strings : Bool) : String
      String.build do |masked|
        i = 0
        limit = source.bytesize
        while i < limit
          char = source.byte_at(i).unsafe_chr
          if char == ';'
            last = skip_comment(source, i, limit)
            while i < last
              masked.write_byte(source.byte_at(i) == '\n'.ord.to_u8 ? '\n'.ord.to_u8 : ' '.ord.to_u8)
              i += 1
            end
          elsif char == '"' && mask_strings
            last = skip_string(source, i, limit) + 1
            while i < last
              masked.write_byte(source.byte_at(i) == '\n'.ord.to_u8 ? '\n'.ord.to_u8 : ' '.ord.to_u8)
              i += 1
            end
          elsif char == '\\'
            last = skip_char_literal(source, i, limit) + 1
            if mask_strings
              while i < last
                masked.write_byte(source.byte_at(i) == '\n'.ord.to_u8 ? '\n'.ord.to_u8 : ' '.ord.to_u8)
                i += 1
              end
            else
              masked.write(source.to_slice[i, last - i])
              i = last
            end
          elsif char == '"'
            last = skip_string(source, i, limit) + 1
            masked.write(source.to_slice[i, last - i])
            i = last
          else
            masked.write_byte(source.byte_at(i))
            i += 1
          end
        end
      end
    end

    # Advance past whitespace, `;` comments and `#_` discarded forms (the
    # reader drops the next form entirely, so `#_(GET "/x" ...)` is not code).
    # Clojure reads commas as whitespace; pass `commas: false` to stop on them.
    def skip_ws_and_comments(source : String, index : Int32, limit : Int32, commas : Bool = true) : Int32
      i = index
      # Stacked `#_ #_ a b` drops two forms; counted, not recursed, so a long
      # run of `#_` cannot exhaust the stack.
      pending_discards = 0
      while i < limit
        char = source.byte_at(i).unsafe_chr
        if char.whitespace? || (commas && char == ',')
          i += 1
        elsif char == ';'
          i = skip_comment(source, i, limit)
        elsif char == '#' && i + 1 < limit && source.byte_at(i + 1).unsafe_chr == '_'
          pending_discards += 1
          i += 2
        elsif pending_discards > 0
          pending_discards -= 1
          i = end_of_form(source, i, limit)
        else
          break
        end
      end
      i
    end

    # A walker's char loop calls this on `#`: past a `#_` discarded form (and
    # the whitespace after it), otherwise just past the `#`.
    def skip_hash(source : String, index : Int32, limit : Int32) : Int32
      after = skip_ws_and_comments(source, index, limit)
      after > index ? after : index + 1
    end

    # `(comment ...)` is a REPL scratch block the compiler drops, so routes in
    # it never run. A namespaced `(db/comment ...)` is an ordinary call.
    def comment_form?(symbol : String) : Bool
      symbol == "comment" || symbol == "clojure.core/comment"
    end

    # `(quote ...)` is the list form of the reader's `'(...)` prefix. Keep
    # namespaced user functions named `quote` distinct from the core form.
    def quote_form?(symbol : String) : Bool
      symbol == "quote" || symbol == "clojure.core/quote"
    end

    # Offset just past the form that starts at `index` (a non-whitespace byte).
    # Quote/unquote/deref prefixes and the `#{`, `#(`, `#"`, `#?(`, `#?@(`
    # dispatch forms stay attached to the form they introduce. An
    # unterminated collection runs to `limit`.
    def end_of_form(source : String, index : Int32, limit : Int32) : Int32
      i = index
      while i < limit && {'\'', '`', '~', '@'}.includes?(source.byte_at(i).unsafe_chr)
        i += 1
      end
      return limit if i >= limit

      char = source.byte_at(i).unsafe_chr
      if char == '#' && i + 1 < limit
        j = i + 1
        if source.byte_at(j).unsafe_chr == '?'
          j += 1
          j += 1 if j < limit && source.byte_at(j).unsafe_chr == '@'
        end
        if j < limit && {'{', '(', '"'}.includes?(source.byte_at(j).unsafe_chr)
          i = j
          char = source.byte_at(i).unsafe_chr
        end
      end

      case char
      when '"'
        skip_string(source, i, limit) + 1
      when '\\'
        skip_char_literal(source, i, limit) + 1
      when '(', '[', '{'
        close = char == '(' ? ')' : (char == '[' ? ']' : '}')
        e = find_matching_delimiter(source, i, char, close, limit)
        e > i ? e + 1 : limit
      else
        _, after = read_symbol(source, i, limit)
        after > i ? after : i + 1
      end
    end

    # Find the offset of the delimiter closing the one at `index`, skipping over
    # comments, string literals and character literals so a `)` inside `";)"` or
    # a `\(` never moves the depth counter. Returns `index` unchanged when no
    # match is found.
    def find_matching_delimiter(source : String, index : Int32, open_char : Char, close_char : Char, limit : Int32) : Int32
      depth = 0
      i = index

      while i < limit
        char = source.byte_at(i).unsafe_chr
        case char
        when ';'
          i = skip_comment(source, i, limit)
        when '"'
          i = skip_string(source, i, limit)
        when '\\'
          i = skip_char_literal(source, i, limit)
        when open_char
          depth += 1
        when close_char
          depth -= 1
          return i if depth == 0
        end
        i += 1
      end

      index
    end

    # Line number of a byte offset, counted from `start_line` (1-based by
    # default, matching a whole-file offset).
    def line_number_for(source : String, index : Int32, start_line : Int32 = 1, line_index : LineIndex? = nil) : Int32
      return line_index.line(index, start_line) if line_index
      start_line + source.to_slice[0, index].count('\n'.ord.to_u8)
    end

    # Per-file newline index for repeated byte-offset to line lookups. Building
    # it costs one linear pass; each lookup uses binary search instead of
    # recounting every preceding newline.
    class LineIndex
      def initialize(source : String)
        @source_size = source.bytesize
        @newlines = [] of Int32
        bytes = source.to_slice
        i = 0
        while newline = bytes.index('\n'.ord.to_u8, i)
          @newlines << newline
          i = newline + 1
        end
      end

      def line(index : Int32, start_line : Int32 = 1) : Int32
        offset = index.clamp(0, @source_size)
        newline_index = @newlines.bsearch_index { |newline| newline >= offset } || @newlines.size
        start_line + newline_index
      end
    end

    CLOJURE_EXTENSIONS = [".clj", ".cljc", ".cljs"]

    def clojure_file?(path : String) : Bool
      CLOJURE_EXTENSIONS.any? { |ext| path.ends_with?(ext) }
    end

    # Leiningen/tools.deps test trees (`test/`, `perf-test/` router
    # micro-benchmarks) and `foo_test.clj` files: routes there are test
    # handlers and benchmark fixtures nothing serves.
    TEST_SOURCES = FileRole::Convention.new(:test, path: /\/(?:perf-)?test\/|_test\./i)

    # Pass a scan-base-relative path (`Analyzer#base_relative_path`), never
    # an absolute one: a `test/` directory ABOVE the scan base is not this
    # project's test tree.
    def test_path?(relative_path : String) : Bool
      FileRole.classify(relative_path, TEST_SOURCES).test?
    end

    # Read a bare symbol/keyword starting at `index`. Commas are whitespace in
    # Clojure, so by default they terminate a symbol just like spaces (keeps
    # `[x, y]` from reading `x,` as one token); pass `commas: false` to read
    # through them.
    def read_symbol(source : String, index : Int32, limit : Int32, commas : Bool = true) : Tuple(String, Int32)
      i = index
      while i < limit
        char = source.byte_at(i).unsafe_chr
        break if char.whitespace? || (commas && char == ',') || {'(', ')', '[', ']', '{', '}', '"', ';'}.includes?(char)
        i += 1
      end

      {source.byte_slice(index, i - index), i}
    end

    # Reads the next `(...)` / `[...]` / `{...}` form, `"..."` string or bare
    # symbol, returning its raw text and the offset after it (whitespace
    # skipped). `commas` is forwarded to `read_symbol` only.
    def read_form_token(source : String, start : Int32, limit : Int32, commas : Bool = true) : Tuple(String, Int32)
      i = skip_ws_and_comments(source, start, limit)
      return {"", i} if i >= limit

      case source.byte_at(i).unsafe_chr
      when '"'
        e = skip_string(source, i, limit)
        {source.byte_slice(i, e - i + 1), skip_ws_and_comments(source, e + 1, limit)}
      when '('
        e = find_matching_delimiter(source, i, '(', ')', limit)
        e > i ? {source.byte_slice(i, e - i + 1), skip_ws_and_comments(source, e + 1, limit)} : {"", i}
      when '['
        e = find_matching_delimiter(source, i, '[', ']', limit)
        e > i ? {source.byte_slice(i, e - i + 1), skip_ws_and_comments(source, e + 1, limit)} : {"", i}
      when '{'
        e = find_matching_delimiter(source, i, '{', '}', limit)
        e > i ? {source.byte_slice(i, e - i + 1), skip_ws_and_comments(source, e + 1, limit)} : {"", i}
      else
        read_symbol(source, i, limit, commas)
      end
    end

    # The first string literal before the next nested form, decoded, plus the
    # offset of its closing quote.
    def first_string_literal(source : String, index : Int32, limit : Int32) : Tuple(String?, Int32)
      i = skip_ws_and_comments(source, index, limit)
      while i < limit
        case source.byte_at(i).unsafe_chr
        when ';'
          i = skip_comment(source, i, limit)
        when '\\'
          i = skip_char_literal(source, i, limit) + 1
        when '"'
          literal_end = skip_string(source, i, limit)
          return {decode_string_literal(source.byte_slice(i, literal_end - i + 1)), literal_end}
        when '(', '[', '{'
          break
        else
          i += 1
        end
      end

      {nil, i}
    end

    def decode_string_literal(raw : String) : String
      return raw unless raw.starts_with?('"') && raw.ends_with?('"') && raw.size >= 2

      String.build do |decoded|
        i = 1
        limit = raw.bytesize - 1
        while i < limit
          char = raw.byte_at(i).unsafe_chr
          unless char == '\\'
            decoded.write_byte(raw.byte_at(i))
            i += 1
            next
          end

          next_index = i + 1
          if next_index >= limit
            decoded.write_byte(raw.byte_at(i))
            break
          end

          escaped = raw.byte_at(next_index).unsafe_chr
          case escaped
          when 't'
            decoded << '\t'
            i += 2
          when 'r'
            decoded << '\r'
            i += 2
          when 'n'
            decoded << '\n'
            i += 2
          when 'b'
            decoded << '\b'
            i += 2
          when 'f'
            decoded << '\f'
            i += 2
          when '"', '\\'
            decoded << escaped
            i += 2
          when 'u'
            if escape = unicode_escape(raw, next_index + 1, limit)
              codepoint, after_escape = escape
              if high_surrogate?(codepoint) && (low_escape = following_unicode_escape(raw, after_escape, limit)) && low_surrogate?(low_escape[0])
                combined = 0x10000 + ((codepoint - 0xD800) << 10) + (low_escape[0] - 0xDC00)
                decoded << combined.chr
                i = low_escape[1]
              elsif valid_scalar?(codepoint)
                decoded << codepoint.chr
                i = after_escape
              else
                decoded.write_byte(raw.byte_at(i))
                i += 1
              end
            else
              decoded.write_byte(raw.byte_at(i))
              i += 1
            end
          when '0'..'7'
            octal_end = next_index
            value = 0
            digits = 0
            while octal_end < limit && digits < 3
              digit = raw.byte_at(octal_end).unsafe_chr
              break unless digit >= '0' && digit <= '7'
              value = value * 8 + digit.ord - '0'.ord
              octal_end += 1
              digits += 1
            end
            if value <= 0xFF
              decoded << value.chr
              i = octal_end
            else
              decoded.write_byte(raw.byte_at(i))
              i += 1
            end
          else
            # Keep unknown escapes intact. Invalid source should not silently
            # change a route while the analyzer is trying to recover from it.
            decoded.write_byte(raw.byte_at(i))
            i += 1
          end
        end
      end
    end

    private def unicode_escape(source : String, start : Int32, limit : Int32) : Tuple(Int32, Int32)?
      return if start + 4 > limit

      value = 0
      4.times do |offset|
        digit = hex_digit(source.byte_at(start + offset).unsafe_chr)
        return unless digit
        value = value * 16 + digit
      end
      {value, start + 4}
    end

    private def following_unicode_escape(source : String, index : Int32, limit : Int32) : Tuple(Int32, Int32)?
      return if index + 6 > limit
      return unless source.byte_at(index).unsafe_chr == '\\' && source.byte_at(index + 1).unsafe_chr == 'u'

      unicode_escape(source, index + 2, limit)
    end

    private def hex_digit(char : Char) : Int32?
      case char
      when '0'..'9' then char.ord - '0'.ord
      when 'a'..'f' then char.ord - 'a'.ord + 10
      when 'A'..'F' then char.ord - 'A'.ord + 10
      else               nil
      end
    end

    private def high_surrogate?(codepoint : Int32) : Bool
      codepoint >= 0xD800 && codepoint <= 0xDBFF
    end

    private def low_surrogate?(codepoint : Int32) : Bool
      codepoint >= 0xDC00 && codepoint <= 0xDFFF
    end

    private def valid_scalar?(codepoint : Int32) : Bool
      codepoint <= 0x10FFFF && !high_surrogate?(codepoint) && !low_surrogate?(codepoint)
    end

    def base_symbol(symbol : String) : String
      if slash = symbol.rindex('/')
        symbol[(slash + 1)..]
      else
        symbol
      end
    end

    # `:name` segments of a route path, in order (duplicates kept).
    def extract_path_param_names(route_path : String) : Array(String)
      names = [] of String
      i = 0
      limit = route_path.bytesize
      while i < limit
        if route_path.byte_at(i).unsafe_chr == ':' && i + 1 < limit
          first = route_path.byte_at(i + 1).unsafe_chr
          if first.ascii_letter? || first == '_'
            start = i + 1
            i = start + 1
            while i < limit
              char = route_path.byte_at(i).unsafe_chr
              break unless char.ascii_alphanumeric? || char == '_' || char == '-'
              i += 1
            end
            names << route_path.byte_slice(start, i - start)
            next
          end
        end
        i += 1
      end
      names
    end

    # A handler reference (`handler`, `#'ns/handler`, `'handler`) reduced to
    # its unqualified function name; nil for keywords, strings and literals.
    def normalized_handler_symbol(token : String) : String?
      name = token
      if name.starts_with?("#'")
        name = name[2..]
      elsif name.starts_with?('\'') || name.starts_with?('`')
        name = name[1..]
      end

      return unless handler_symbol?(name)
      function_name(name)
    end

    def handler_symbol?(token : String) : Bool
      return false if token.starts_with?(':')
      return false if token.starts_with?('"')
      return false if {"nil", "true", "false"}.includes?(token)
      !!token.match(/^[A-Za-z_.*+!?<>=][\w.\-*+!?<>=\/]*$/)
    end

    def function_name(symbol : String) : String
      if index = symbol.rindex('/')
        symbol[(index + 1)..]
      else
        symbol
      end
    end
  end
end
