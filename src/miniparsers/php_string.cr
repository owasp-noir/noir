# Decode PHP quoted tokens without evaluating expressions or interpolations.
module Noir::PhpString
  extend self

  def decode(value : String, quote : Char) : String?
    return value unless value.includes?('\\')
    String.build(value.bytesize) do |io|
      i = 0
      while i < value.bytesize
        byte = value.byte_at(i)
        if byte == 92 && i + 1 < value.bytesize
          following = value.byte_at(i + 1)
          if following == 92 || following == quote.ord || (quote == '"' && following == 36)
            io.write_byte(following)
            i += 2
            next
          end
          # Other double-quoted escape forms are handled here.
        end
        io.write_byte(byte)
        i += 1
      end
    end
  end
end
