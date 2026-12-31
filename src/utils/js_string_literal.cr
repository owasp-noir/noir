module Noir
  # Decode an entire static JavaScript string literal. Expressions and
  # incomplete literals have no statically known string value.
  module JSStringLiteral
    def self.decode(source : String) : String?
      decode(source.to_slice)
    end

    # A view of an AST node avoids copying its quoted source before decoding.
    def self.decode(bytes : Bytes) : String?
      return if bytes.size < 2
      quote = bytes[0]
      return unless quote.unsafe_chr.in?('\'', '"', '`') && bytes[-1] == quote
      pos = 1
      while pos < bytes.size - 1
        byte = bytes[pos]
        return if byte == quote || (quote != '`'.ord && byte.in?(10, 13))
        return escaped(bytes, pos, quote) if byte == '\\'.ord || byte == 13
        return if quote == '`'.ord && byte == '$'.ord && bytes[pos + 1] == '{'.ord
        pos += 1
      end
      value = String.new(bytes[1, bytes.size - 2])
      value if value.valid_encoding?
    end

    private def self.hex(bytes : Bytes, pos : Int32, width : Int32, last : Int32) : Int32?
      return if pos + width > last
      value = 0
      width.times do |offset|
        digit = case byte = bytes[pos + offset]
                when 48..57  then byte.to_i - 48
                when 65..70  then byte.to_i - 55
                when 97..102 then byte.to_i - 87
                else              return
                end
        value = value * 16 + digit
      end
      value
    end

    private def self.escaped(bytes : Bytes, pos : Int32, quote : UInt8) : String?
      last = bytes.size - 1
      io = String::Builder.new
      io.write(bytes[1...pos])
      from = pos
      while pos < last
        byte = bytes[pos]
        pos += 1
        return if byte == quote || (quote != '`'.ord && byte.in?(10, 13))
        return if quote == '`'.ord && byte == '$'.ord && bytes[pos] == '{'.ord
        if byte == 13
          io.write(bytes[from...pos - 1])
          pos += 1 if bytes[pos] == 10
          io.write_byte(10_u8)
          from = pos
          next
        end
        if byte == '\\'.ord
          io.write(bytes[from...pos - 1])
          return if pos == last
          byte = bytes[pos]
          pos += 1
          if byte == 13
            pos += 1 if bytes[pos] == 10
            from = pos
            next
          end
          if byte == 10
            from = pos
            next
          end
          if byte == 0xe2 && pos + 1 < last && bytes[pos] == 0x80 && bytes[pos + 1].in?(0xa8, 0xa9)
            pos += 2
            from = pos
            next
          end
          case byte
          when 'n'.ord then byte = 10_u8
          when 'r'.ord then byte = 13_u8
          when 't'.ord then byte = 9_u8
          when 'u'.ord
            if bytes[pos] == '{'.ord
              pos += 1
              start = pos
              value = 0
              while pos < last && bytes[pos] != '}'.ord
                digit = hex(bytes, pos, 1, last) || return
                value = value * 16 + digit
                return if value > 0x10ffff
                pos += 1
              end
              return if pos == start || pos == last || (0xd800..0xdfff).includes?(value)
              io << value.chr
              pos += 1
              from = pos
              next
            end
            value = hex(bytes, pos, 4, last) || return
            pos += 4
            if (0xd800..0xdbff).includes?(value)
              return unless pos + 6 <= last && bytes[pos] == '\\'.ord && bytes[pos + 1] == 'u'.ord
              low = hex(bytes, pos + 2, 4, last) || return
              return unless (0xdc00..0xdfff).includes?(low)
              value = 0x10000 + (value - 0xd800) * 1024 + low - 0xdc00
              pos += 6
            elsif (0xdc00..0xdfff).includes?(value)
              return
            end
            io << value.chr
            from = pos
            next
          when 'x'.ord
            value = hex(bytes, pos, 2, last) || return
            pos += 2
            io << value.chr
            from = pos
            next
          when '0'.ord
            return if bytes[pos].unsafe_chr.ascii_number?
            byte = 0_u8
          when 'b'.ord then byte = 8_u8
          when 'f'.ord then byte = 12_u8
          when 'v'.ord then byte = 11_u8
          else
            return if byte.unsafe_chr.ascii_number? || byte.unsafe_chr.in?('x', 'u')
          end
          io.write_byte(byte)
          from = pos
        end
      end
      io.write(bytes[from...last])
      value = io.to_s
      value if value.valid_encoding?
    end
  end
end
