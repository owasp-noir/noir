require "../utils/js_string_literal"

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

    # Only escaped keys take the shared full-literal decoder. The ordinary
    # reader keeps its allocation-free reuse path for repeated field names.
    private def self.escaped(bytes, start, pos, quote)
      while pos < bytes.size
        byte = bytes[pos]
        if byte == quote
          value = JSStringLiteral.decode(bytes[start - 1, pos - start + 2]) || return
          return if value.empty? || value.each_byte.any? { |unit| unit < 32 || unit == 127 }
          return {value, pos + 1}
        end
        pos += byte == '\\'.ord ? 2 : 1
      end
      nil
    end
  end
end
