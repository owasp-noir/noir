# Decode PHP quoted tokens without evaluating expressions or interpolations.
module Noir::PhpString
  extend self

  # Skip escaped bytes as pairs, so escaped dollars stay static and an
  # even backslash run exposes the interpolation that follows it.
  def interpolated?(value : String) : Bool
    bytes = value.to_slice
    i = 0
    while i < bytes.size
      if bytes[i] == 92
        i += 2
        next
      end
      if bytes[i] == 36 && (following = bytes[i + 1]?)
        return true if following == 123 || following == 95 || following >= 128 ||
                       65 <= following <= 90 || 97 <= following <= 122
      end
      i += 1
    end
    false
  end

  # Endpoint names and paths are serialized as UTF-8 text. PHP's binary
  # escapes remain available through decode for byte-oriented consumers.
  def decode_utf8(value : String, quote : Char, *, source_ascii : Bool = false) : String?
    return value if !value.includes?('\\') && (source_ascii || value.ascii_only?)
    decoded = decode(value, quote) || return
    decoded if decoded.valid_encoding?
  end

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
          if quote == '"'
            control = case following
                      when 110 then 10_u8
                      when 114 then 13_u8
                      when 116 then 9_u8
                      when 118 then 11_u8
                      when 101 then 27_u8
                      when 102 then 12_u8
                      end
            if control
              io.write_byte(control)
              i += 2
              next
            end
          end
          if quote == '"' && 48 <= following <= 55
            stop = i + 1
            number = 0
            while stop < value.bytesize && stop < i + 4 && 48 <= value.byte_at(stop) <= 55
              number = number * 8 + value.byte_at(stop) - 48
              stop += 1
            end
            io.write_byte((number & 255).to_u8)
            i = stop
            next
          end
          if quote == '"' && following == 120
            stop = i + 2
            number = 0
            while stop < value.bytesize && stop < i + 4 && (digit = hex_digit(value.byte_at(stop)))
              number = number * 16 + digit
              stop += 1
            end
            if stop > i + 2
              io.write_byte(number.to_u8)
              i = stop
              next
            end
          end
          if quote == '"' && following == 117 && value.byte_at?(i + 2) == 123
            stop = i + 3
            number = 0
            while stop < value.bytesize && value.byte_at(stop) != 125
              digit = hex_digit(value.byte_at(stop)) || return
              number = number * 16 + digit
              return if number > 0x10ffff
              stop += 1
            end
            return if stop == i + 3 || stop >= value.bytesize || (0xd800..0xdfff).includes?(number)
            io << number.chr
            i = stop + 1
            next
          end
        end
        io.write_byte(byte)
        i += 1
      end
    end
  end

  private def hex_digit(byte : UInt8) : Int32?
    case byte
    when 48..57  then byte.to_i - 48
    when 65..70  then byte.to_i - 55
    when 97..102 then byte.to_i - 87
    end
  end
end
