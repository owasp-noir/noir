module Noir::LineComment
  # Prefix before an unquoted marker on one line. Both quote styles honor
  # backslash escapes. Callers that track heredocs do so across lines.
  def self.strip(line : String, marker : Char) : String
    return line unless line.includes?(marker)

    # All current callers use an ASCII comment marker. Walk those lines by
    # byte offset to avoid a Char iterator and a second character-index pass
    # when slicing text with non-ASCII source content.
    if marker.ord <= 0x7F
      quote = 0_u8
      escaped = false
      bytes = line.to_slice
      marker_byte = marker.ord.to_u8
      bytes.each_with_index do |byte, index|
        if quote != 0_u8
          if escaped
            escaped = false
          elsif byte == '\\'.ord
            escaped = true
          elsif byte == quote
            quote = 0_u8
          end
        elsif byte == '"'.ord || byte == '\''.ord
          quote = byte
        elsif byte == marker_byte
          return line.byte_slice(0, index)
        end
      end
      return line
    end

    quote = nil
    escaped = false
    line.each_char_with_index do |char, index|
      if quote
        if escaped
          escaped = false
        elsif char == '\\'
          escaped = true
        elsif char == quote
          quote = nil
        end
      elsif char.in?('"', '\'')
        quote = char
      elsif char == marker
        return line[0, index]
      end
    end
    line
  end
end
