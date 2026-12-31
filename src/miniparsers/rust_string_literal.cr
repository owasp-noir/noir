require "../ext/tree_sitter/tree_sitter"
require "./rust_code_view"

# Decode one Rust str literal at a byte offset, for both tree-sitter nodes
# and route-table keys. Byte strings and C strings are not route strings.
module Noir::RustStringLiteral
  # Reading the entire node avoids building and joining one string per
  # escape_sequence. A missing closing quote must not yield a partial path.
  def self.from_node(node : LibTreeSitter::TSNode, source : String) : String?
    return if TreeSitter.node_has_error?(node)
    read(source, LibTreeSitter.ts_node_start_byte(node).to_i, LibTreeSitter.ts_node_end_byte(node).to_i)
  end

  def self.read(source : String, start : Int32, finish : Int32) : String?
    return unless 0 <= start < finish <= source.bytesize
    bytes = source.to_slice[start, finish - start]
    return unless bytes[0].in?('"'.ord, 'r'.ord)
    return unless RustCodeView.string_literal_end(bytes, 0) == bytes.size

    raw = bytes[0] == 'r'.ord
    quote = raw ? bytes.index!('"'.ord.to_u8) : 0
    return if quote > 256 # r followed by at most 255 hashes
    offset = quote + 1
    length = bytes.size - offset - (raw ? quote : 1)
    body = bytes[offset, length]
    if (raw || !body.includes?('\\'.ord.to_u8)) && !body.includes?('\r'.ord.to_u8)
      return source.byte_slice(start + offset, length)
    end
    decode(body, raw)
  end

  # Rust normalizes CRLF before interpreting escapes, even for raw strings.
  private def self.decode(body : Bytes, raw : Bool) : String?
    String.build(body.size) do |output|
      i = 0
      while i < body.size
        byte = body[i]
        i += 1
        if byte == '\r'.ord
          return unless body[i]? == '\n'.ord
          next
        end
        if raw || byte != '\\'.ord
          output.write_byte(byte)
          next
        end
        escape = body[i]? || return
        i += 1
        case escape
        when 'n'.ord then output << '\n'
        when 'r'.ord then output << '\r'
        when 't'.ord then output << '\t'
        when '0'.ord then output << '\0'
        when '\\'.ord, '"'.ord, '\''.ord
          output.write_byte(escape)
        when '\n'.ord, '\r'.ord
          return if escape == '\r'.ord && body[i]? != '\n'.ord
          while body[i]?.in?(' '.ord, '\t'.ord, '\n'.ord, '\r'.ord)
            return if body[i] == '\r'.ord && body[i + 1]? != '\n'.ord
            i += 1
          end
        when 'x'.ord
          return if i + 2 > body.size
          high = hex_digit(body[i]) || return
          low = hex_digit(body[i + 1]) || return
          return if high > 7
          output << (high * 16 + low).chr
          i += 2
        when 'u'.ord
          return unless body[i]? == '{'.ord
          i += 1
          digits = 0
          code = 0
          while i < body.size && body[i] != '}'.ord
            if body[i] == '_'.ord
              return if digits == 0
            else
              digits += 1
              return if digits > 6
              digit = hex_digit(body[i]) || return
              code = code * 16 + digit
            end
            i += 1
          end
          return if i == body.size || digits == 0 || code > Char::MAX_CODEPOINT || (0xD800..0xDFFF).includes?(code)
          output << code.chr
          i += 1
        else
          return
        end
      end
    end
  end

  # Decode hexadecimal digits directly in the byte scanner.
  private def self.hex_digit(byte : UInt8) : Int32?
    case byte
    when '0'.ord..'9'.ord then byte.to_i - '0'.ord
    when 'a'.ord..'f'.ord then byte.to_i - 'a'.ord + 10
    when 'A'.ord..'F'.ord then byte.to_i - 'A'.ord + 10
    end
  end
end
