module Noir
  # Character-preserving masks over Kotlin source text.
  #
  # Both masks replace every masked-out character with a single space and
  # keep every newline, so the result lines up with the original *by
  # character*: `masked[i]` describes `source[i]`, `masked.lines[n]` is
  # exactly as long as `source.lines[n]`, and a `Regex::MatchData#end`
  # taken on the masked copy can be used to slice the raw text. Callers
  # depend on that to gate a line scan on the masked copy while reading
  # the real value out of the raw source.
  #
  # One space per *character*, not per byte: Crystal's `String#[]` and
  # `MatchData#begin/#end` are char-indexed while the scanner walks bytes,
  # so emitting one space per byte made every offset after a non-ASCII
  # comment (a CJK line above a route, an accented author name) drift by
  # the number of continuation bytes and over-trimmed the raw line.
  module KotlinSourceMask
    extend self

    # Comments blanked, string literals kept verbatim. Use this to run a
    # line regex that has to read a literal value — `const val PATH =
    # "/mcp"` — without also harvesting a commented-out declaration.
    def code_only(source : String) : String
      return source unless source.includes?("//") || source.includes?("/*")
      mask(source, mask_strings: false)
    end

    # Comments *and* string-literal contents blanked. Use this for
    # structural work — brace counting, delimiter matching, deciding
    # whether a call site is real code — where a `{` or a `(` inside a
    # string or a comment must not count.
    # Auth evidence can opt into executable `${...}` expressions while
    # keeping the surrounding literal text hidden.
    def visible(source : String, *, include_template_code : Bool = false) : String
      return source unless source.includes?('"') || source.includes?('\'') || source.includes?("//") || source.includes?("/*")
      mask(source, mask_strings: true, include_template_code: include_template_code)
    end

    # A faster view for declaration/import scans. A normal quoted string
    # cannot contain a line-start `package` or `import`; only comments and
    # triple-quoted raw strings can. Return the original buffer when none of
    # those markers occurs, avoiding a full copy on most small Kotlin files.
    def visible_declarations(source : String, *, include_template_code : Bool = false) : String
      return visible(source, include_template_code: include_template_code) if source.includes?("//") || source.includes?("/*") || source.includes?(%("""))
      source
    end

    SLASH        = '/'.ord.to_u8
    STAR         = '*'.ord.to_u8
    DOUBLE_QUOTE = '"'.ord.to_u8
    SINGLE_QUOTE = '\''.ord.to_u8
    BACKSLASH    = '\\'.ord.to_u8
    NEWLINE      = '\n'.ord.to_u8
    CARRIAGE     = '\r'.ord.to_u8
    SPACE        = ' '.ord.to_u8
    DOLLAR       = '$'.ord.to_u8
    OPEN_BRACE   = '{'.ord.to_u8
    CLOSE_BRACE  = '}'.ord.to_u8

    # UTF-8 continuation bytes (`10xxxxxx`) carry no character of their
    # own, so they contribute no space to the mask.
    private def continuation?(byte : UInt8) : Bool
      (byte & 0xC0) == 0x80
    end

    private def blank(io : IO, byte : UInt8)
      return if continuation?(byte)
      io.write_byte(byte == NEWLINE || byte == CARRIAGE ? byte : SPACE)
    end

    private BLANK_RUN = (" " * 1024).to_slice

    # A line comment needs no further tokenization. Write its spaces in
    # chunks, counting only leading UTF-8 bytes to preserve character offsets.
    private def blank_line(io : IO, bytes : Bytes, start : Int32) : Int32
      count = 0
      finish = start
      while finish < bytes.size
        byte = bytes[finish]
        break if byte == NEWLINE || byte == CARRIAGE
        count += 1 unless continuation?(byte)
        finish += 1
      end
      while count >= BLANK_RUN.size
        io.write(BLANK_RUN)
        count -= BLANK_RUN.size
      end
      io.write(BLANK_RUN[0, count])
      finish
    end

    private def mask(source : String, mask_strings : Bool, include_template_code : Bool = false) : String
      bytes = source.to_slice
      mode = :code
      quote = 0_u8
      raw_string = false
      escaped = false
      block_comment_depth = 0_i32
      # Open `${...}` templates, innermost last: the string each returns to
      # and the `{` depth inside it. Template code is code, so the `"/*"` in
      # `"${"/*"}"` is a nested string, not a comment opener.
      templates = [] of Tuple(UInt8, Bool)
      template_depths = [] of Int32
      i = 0

      String.build(source.bytesize) do |io|
        while i < bytes.size
          byte = bytes[i]

          case mode
          when :block_comment
            if byte == NEWLINE || byte == CARRIAGE
              io.write_byte(byte)
              i += 1
            elsif i + 1 < bytes.size && byte == SLASH && bytes[i + 1] == STAR
              io.write_byte(SPACE)
              io.write_byte(SPACE)
              i += 2
              block_comment_depth += 1
            elsif i + 1 < bytes.size && byte == STAR && bytes[i + 1] == SLASH
              io.write_byte(SPACE)
              io.write_byte(SPACE)
              i += 2
              block_comment_depth -= 1
              mode = :code if block_comment_depth == 0
            else
              blank(io, byte)
              i += 1
            end
          when :string
            if !escaped && (raw_string || quote == DOUBLE_QUOTE) &&
               i + 1 < bytes.size && byte == DOLLAR && bytes[i + 1] == OPEN_BRACE
              io.write_byte(mask_strings ? SPACE : DOLLAR)
              io.write_byte(mask_strings ? SPACE : OPEN_BRACE)
              i += 2
              templates << {quote, raw_string}
              template_depths << 0
              mode = :code
            elsif include_template_code && !escaped && (raw_string || quote == DOUBLE_QUOTE) && byte == DOLLAR
              # Short templates expose the identifier only, never the literal
              # suffix in "$ROOT/docs" or "$ROOT.name".
              io.write_byte(SPACE)
              i += 1
              while i < bytes.size && (bytes[i].unsafe_chr.ascii_alphanumeric? || bytes[i] == '_'.ord)
                io.write_byte(bytes[i])
                i += 1
              end
            elsif raw_string && i + 2 < bytes.size && byte == DOUBLE_QUOTE && bytes[i + 1] == DOUBLE_QUOTE && bytes[i + 2] == DOUBLE_QUOTE
              3.times { io.write_byte(mask_strings ? SPACE : DOUBLE_QUOTE) }
              i += 3
              mode = :code
              raw_string = false
            elsif !raw_string && byte == quote && !escaped
              io.write_byte(mask_strings ? SPACE : byte)
              i += 1
              mode = :code
            else
              if mask_strings
                blank(io, byte)
              else
                io.write_byte(byte)
              end
              if raw_string
                i += 1
              elsif escaped
                escaped = false
                i += 1
              else
                escaped = byte == BACKSLASH
                i += 1
              end
            end
          else
            if i + 1 < bytes.size && byte == SLASH && bytes[i + 1] == SLASH
              i = blank_line(io, bytes, i)
            elsif i + 1 < bytes.size && byte == SLASH && bytes[i + 1] == STAR
              io.write_byte(SPACE)
              io.write_byte(SPACE)
              i += 2
              block_comment_depth = 1
              mode = :block_comment
            elsif i + 2 < bytes.size && byte == DOUBLE_QUOTE && bytes[i + 1] == DOUBLE_QUOTE && bytes[i + 2] == DOUBLE_QUOTE
              3.times { io.write_byte(mask_strings ? SPACE : DOUBLE_QUOTE) }
              i += 3
              mode = :string
              raw_string = true
            elsif byte == DOUBLE_QUOTE || byte == SINGLE_QUOTE
              io.write_byte(mask_strings ? SPACE : byte)
              quote = byte
              raw_string = false
              escaped = false
              i += 1
              mode = :string
            elsif templates.empty?
              # Copy ordinary code as a span. A slash not followed by a
              # comment opener was already checked above.
              start = i
              i += 1
              while i < bytes.size && bytes[i] != SLASH && bytes[i] != DOUBLE_QUOTE && bytes[i] != SINGLE_QUOTE
                i += 1
              end
              io.write(bytes[start...i])
            elsif byte == CLOSE_BRACE && template_depths.last == 0
              io.write_byte(mask_strings ? SPACE : byte)
              i += 1
              quote, raw_string = templates.pop
              template_depths.pop
              escaped = false
              mode = :string
            else
              template_depths[-1] += 1 if byte == OPEN_BRACE
              template_depths[-1] -= 1 if byte == CLOSE_BRACE
              if mask_strings && !include_template_code
                blank(io, byte)
              else
                io.write_byte(byte)
              end
              i += 1
            end
          end
        end
      end
    end
  end
end
