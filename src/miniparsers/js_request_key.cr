module Noir
  # Static string keys in request properties and reader arguments.
  module JSRequestKey
    # Read the original source since the masked view hides the literal.
    # Return the byte offset immediately after its closing quote.
    def self.read(source : String, pos : Int32, reuse : String? = nil)
      bytes = source.to_slice
      quote = bytes[pos]? || return
      return unless quote.unsafe_chr.in?('\'', '"', '`')
      pos += 1
      start = pos
      while pos < bytes.size
        byte = bytes[pos]
        if byte == quote
          return if pos == start
          name = reuse && bytes[start...pos] == reuse.to_slice ? reuse : source.byte_slice(start, pos - start)
          return {name, pos + 1}
        end
        return if byte < 32 || byte == 127
        return escaped(bytes, start, pos, quote) if byte == '\\'.ord
        return if quote == '`'.ord && byte == '$'.ord && bytes[pos + 1]? == '{'.ord
        pos += 1
      end
      nil
    end

    private def self.hex(bytes, pos, count)
      value = 0
      count.times do
        byte = bytes[pos]? || return
        digit = case byte
                when 48..57  then byte.to_i - 48
                when 65..70  then byte.to_i - 55
                when 97..102 then byte.to_i - 87
                else              return
                end
        value = value * 16 + digit
        pos += 1
      end
      value
    end

    private def self.codepoint(bytes, pos, kind)
      if kind == 'u'.ord && bytes[pos]? == '{'.ord
        pos += 1
        start = pos
        while bytes[pos]? == '0'.ord
          pos += 1
        end
        first = pos
        while pos < bytes.size && bytes[pos] != '}'.ord
          return if pos - first >= 6
          pos += 1
        end
        return if pos == start || pos == bytes.size
        value = hex(bytes, first, pos - first) || return
        return if value > 0x10ffff || (0xd800..0xdfff).includes?(value)
        return {value, pos + 1}
      end
      width = kind == 'x'.ord ? 2 : 4
      value = hex(bytes, pos, width) || return
      pos += width
      if (0xd800..0xdbff).includes?(value)
        return unless bytes[pos]? == '\\'.ord && bytes[pos + 1]? == 'u'.ord
        low = hex(bytes, pos + 2, 4) || return
        return unless (0xdc00..0xdfff).includes?(low)
        value = 0x10000 + (value - 0xd800) * 1024 + low - 0xdc00
        pos += 6
      elsif (0xdc00..0xdfff).includes?(value)
        return
      end
      {value, pos}
    end

    # Allocate a builder only on the first escape. Never accept a
    # partially decoded name or a template with live substitutions.
    private def self.escaped(bytes, start, pos, quote)
      io = String::Builder.new
      io.write(bytes[start...pos])
      while pos < bytes.size
        byte = bytes[pos]
        pos += 1
        if byte == quote
          return {io.to_s, pos} unless io.bytesize == 0
          return
        end
        return if byte < 32 || byte == 127
        return if quote == '`'.ord && byte == '$'.ord && bytes[pos]? == '{'.ord
        if byte == '\\'.ord
          byte = bytes[pos]? || return
          pos += 1
          if byte.in?('x'.ord, 'u'.ord)
            value, pos = codepoint(bytes, pos, byte) || return
            return if value < 32 || value == 127
            io << value.chr
            next
          end
          if byte.in?(10, 13)
            pos += 1 if byte == 13 && bytes[pos]? == 10
            next
          end
          return unless byte.unsafe_chr.in?('\\', '\'', '"', '`', '$', '/')
        end
        io.write_byte(byte)
      end
      nil
    end
  end
end
