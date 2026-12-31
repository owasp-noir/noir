module Noir
  # Decode an entire static JavaScript string literal. Expressions and
  # incomplete literals have no statically known string value.
  module JSStringLiteral
    def self.decode(source : String) : String?
      return if source.bytesize < 2
      bytes = source.to_slice
      quote = bytes[0]
      return unless quote.unsafe_chr.in?('\'', '"', '`') && bytes[-1] == quote
      pos = 1
      while pos < bytes.size - 1
        byte = bytes[pos]
        return if byte == quote || byte == '\\'.ord || byte.in?(10, 13)
        return if quote == '`'.ord && byte == '$'.ord && bytes[pos + 1] == '{'.ord
        pos += 1
      end
      source.byte_slice(1, source.bytesize - 2)
    end
  end
end
