module Noir
  # Blanks `//` line comments and `/* */` block comments in C-family source
  # with spaces, keeping every newline so line numbers and offsets in the
  # cleaned copy match the original. String literals are tracked so a `//`
  # or `/*` inside one (`"http://x//y"`) is never read as a comment opener.
  module CComments
    # `quotes` open a string literal in which a backslash escapes the next
    # char; `raw_quotes` open one that takes no escapes (Go's backtick).
    #
    # With mask_literals, both fences and contents become spaces, one per
    # character, keeping newlines for callers that slice the original source.
    # An unterminated `/*` is blanked through the end of the text. With
    # `leak_unterminated_tail` the scan instead stops one char early and the
    # text's final character passes through verbatim — the Java/Go strippers
    # always behaved that way, and their output is kept byte-identical.
    def self.strip(text : String,
                   quotes : String = %("'),
                   raw_quotes : String = "",
                   leak_unterminated_tail : Bool = false,
                   mask_literals : Bool = false) : String
      return text unless mask_literals || text.includes?("//") || text.includes?("/*")

      result = String::Builder.new(text.bytesize)
      reader = Char::Reader.new(text)
      escaped = false
      in_string = false
      string_quote = '\0'

      while reader.has_next?
        c = reader.current_char

        if in_string
          if escaped
            escaped = false
          elsif c == '\\' && !raw_quotes.includes?(string_quote)
            escaped = true
          elsif c == string_quote
            in_string = false
          end
          result << (mask_literals && c != '\n' ? ' ' : c)
          reader.next_char
          next
        end

        if quotes.includes?(c) || raw_quotes.includes?(c)
          in_string = true
          string_quote = c
          result << (mask_literals ? ' ' : c)
          reader.next_char
          next
        end

        if c == '/' && reader.peek_next_char == '/'
          while reader.has_next? && reader.current_char != '\n'
            result << ' '
            reader.next_char
          end
          next
        end

        if c == '/' && reader.peek_next_char == '*'
          result << "  "
          reader.next_char
          reader.next_char
          while reader.has_next? && !(reader.current_char == '*' && reader.peek_next_char == '/')
            break if leak_unterminated_tail && reader.pos + reader.current_char_width == text.bytesize
            result << (reader.current_char == '\n' ? '\n' : ' ')
            reader.next_char
          end
          if reader.has_next? && reader.current_char == '*' && reader.peek_next_char == '/'
            result << "  "
            reader.next_char
            reader.next_char
          end
          next
        end

        result << c
        reader.next_char
      end

      result.to_s
    end
  end
end
