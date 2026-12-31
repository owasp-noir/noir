# Lexical views share one byte scanner. The character view is for regex callers
# that slice source by character; the byte view is for tree-sitter locations.
module Noir::RustCodeView
  def self.mask_comments_and_strings(source : String) : String
    first = first_masked_span(source.to_slice) || return source
    String.build(source.bytesize) do |output|
      append_character_span(output, source, 0, first[0], first[1])
      previous = first[1]
      each_non_code_span(source.to_slice, previous) do |start, finish|
        append_character_span(output, source, previous, start, finish)
        previous = finish
      end
      output.write(source.to_slice[previous, source.bytesize - previous])
    end
  end

  # Mask literals (including chars) without allocating arrays of codepoints.
  # Every original byte keeps its position, including CRLF and non-ASCII text.
  def self.byte_view(source : String, *, comments_only : Bool = false) : String
    return source if comments_only && !source.includes?("//") && !source.includes?("/*")
    first = first_masked_span(source.to_slice, comments_only) || return source
    String.new(source.bytesize) do |buffer|
      bytes = Slice.new(buffer, source.bytesize)
      source.to_slice.copy_to(bytes)
      mask_byte_span(bytes, first[0], first[1])
      each_non_code_span(source.to_slice, first[1]) do |start, finish|
        next if comments_only && bytes[start] != '/'.ord
        mask_byte_span(bytes, start, finish)
      end
      {source.bytesize, 0}
    end
  end

  # Delay the output allocation until a span actually needs masking. Resume
  # scanning after it, so a large leading literal is not visited twice.
  private def self.first_masked_span(bytes : Bytes, comments_only : Bool = false) : Tuple(Int32, Int32)?
    each_non_code_span(bytes) do |start, finish|
      return {start, finish} unless comments_only && bytes[start] != '/'.ord
    end
    nil
  end

  private def self.mask_byte_span(bytes : Bytes, start : Int32, finish : Int32)
    (start...finish).each do |index|
      bytes[index] = ' '.ord.to_u8 unless bytes[index].in?('\n'.ord, '\r'.ord)
    end
  end

  private def self.append_character_span(output : String::Builder, source : String,
                                         previous : Int32, start : Int32, finish : Int32)
    output.write(source.to_slice[previous, start - previous])
    reader = Char::Reader.new(source, start)
    while reader.pos < finish
      char = reader.current_char
      output << (char.in?('\n', '\r') ? char : ' ')
      reader.next_char
    end
  end

  # Byte index of the closing delimiter in a masked view. A caller may
  # bound the search to a containing attribute or a macro's scan budget.
  def self.delimiter_close(bytes : Bytes, open : Int32, limit : Int32 = bytes.size) : Int32?
    opener = bytes[open]? || return
    closer = case opener
             when '('.ord then ')'.ord
             when '['.ord then ']'.ord
             when '{'.ord then '}'.ord
             else              return
             end
    depth = 1
    i = open + 1
    while i < limit && i < bytes.size
      if bytes[i] == opener
        depth += 1
      elsif bytes[i] == closer
        depth -= 1
        return i if depth == 0
      end
      i += 1
    end
    nil
  end

  # Strict end of a complete normal/raw string. Unlike a lexical view, a cfg
  # predicate must reject an unterminated value rather than mask the rest.
  def self.string_literal_end(bytes : Bytes, start : Int32) : Int32?
    opening = string_opening(bytes, start) || return
    string_end(bytes, opening[0], opening[1])
  end

  private def self.each_non_code_span(bytes : Bytes, i : Int32 = 0, &)
    while i < bytes.size
      # Most bytes are ordinary Rust code. Only these six can start a
      # comment, a character, or a prefixed or unprefixed string.
      case bytes[i]
      when '"'.ord, '\''.ord, 'b'.ord, 'c'.ord, 'r'.ord, '/'.ord
      else
        i += 1
        next
      end
      start = i
      if opening = string_opening(bytes, i)
        i = string_end(bytes, opening[0], opening[1]) || bytes.size
      elsif finish = char_literal_end(bytes, i)
        i = finish
      elsif bytes[i] == '/'.ord && bytes[i + 1]? == '/'.ord
        i += 2
        while i < bytes.size && bytes[i] != '\n'.ord && bytes[i] != '\r'.ord
          i += 1
        end
      elsif bytes[i] == '/'.ord && bytes[i + 1]? == '*'.ord
        i += 2
        depth = 1
        while i < bytes.size && depth > 0
          if bytes[i] == '/'.ord && bytes[i + 1]? == '*'.ord
            depth += 1
            i += 2
          elsif bytes[i] == '*'.ord && bytes[i + 1]? == '/'.ord
            depth -= 1
            i += 2
          else
            i += 1
          end
        end
      else
        i += 1
        next
      end
      yield start, i
    end
  end

  # Return the opening quote and raw hash count (-1 for escaped strings).
  private def self.string_opening(bytes : Bytes, start : Int32) : Tuple(Int32, Int32)?
    i = start
    i += 1 if bytes[i]?.in?('b'.ord, 'c'.ord)
    return {i, -1} if bytes[i]? == '"'.ord
    return unless bytes[i]? == 'r'.ord
    i += 1
    hashes = 0
    while bytes[i]? == '#'.ord
      hashes += 1
      i += 1
    end
    {i, hashes} if bytes[i]? == '"'.ord
  end

  private def self.string_end(bytes : Bytes, quote : Int32, hashes : Int32) : Int32?
    i = quote + 1
    while i < bytes.size
      if hashes < 0 && bytes[i] == '\\'.ord
        i += 2
        next
      end
      if bytes[i] == '"'.ord
        return i + 1 if hashes < 0
        count = 0
        while count < hashes && bytes[i + 1 + count]? == '#'.ord
          count += 1
        end
        return i + 1 + hashes if count == hashes
      end
      i += 1
    end
    nil
  end

  private def self.char_literal_end(bytes : Bytes, start : Int32) : Int32?
    i = start
    i += 1 if bytes[i]? == 'b'.ord && bytes[i + 1]? == '\''.ord
    return unless bytes[i]? == '\''.ord
    i += 1
    byte = bytes[i]? || return
    return if byte.in?('\n'.ord, '\r'.ord)
    if byte == '\\'.ord
      i += 1
      case bytes[i]?
      when 'u'.ord
        return unless bytes[i + 1]? == '{'.ord
        i += 2
        while i < bytes.size && bytes[i] != '}'.ord
          byte = bytes[i]
          return unless byte == '_'.ord || ('0'.ord..'9'.ord).includes?(byte) ||
                        ('a'.ord..'f'.ord).includes?(byte) || ('A'.ord..'F'.ord).includes?(byte)
          i += 1
        end
        return unless bytes[i]? == '}'.ord
        i += 1
      when 'x'.ord
        i += 3
      else
        i += 1
      end
    else
      # A Rust char holds one UTF-8 codepoint; lifetimes have no closing quote.
      i += if byte < 0x80
             1
           elsif byte < 0xE0
             2
           elsif byte < 0xF0
             3
           else
             4
           end
    end
    i + 1 if bytes[i]? == '\''.ord
  end
end
