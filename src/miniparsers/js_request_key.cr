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
        return if byte.in?(10, 13)
        return escaped(bytes, start, pos, quote) if byte == '\\'.ord
        return if quote == '`'.ord && byte == '$'.ord && bytes[pos + 1]? == '{'.ord
        pos += 1
      end
      nil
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
        return if byte.in?(10, 13)
        return if quote == '`'.ord && byte == '$'.ord && bytes[pos]? == '{'.ord
        if byte == '\\'.ord
          byte = bytes[pos]? || return
          pos += 1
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
