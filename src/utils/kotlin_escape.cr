module Noir::KotlinEscape
  extend self

  # Kotlin strings support UTF-16 Unicode escapes and this fixed escape set.
  # Consume escaped backslashes in the same pass as surrogate pairs so a
  # literal backslash cannot become a new Unicode escape.
  private ESCAPES = /\\(?:u([Dd][89AaBb][0-9A-Fa-f]{2})\\u([Dd][CcDdEeFf][0-9A-Fa-f]{2})|u([0-9A-Fa-f]{4})|([tbnr'"\\$]))/

  def decode(text : String) : String
    return text unless text.includes?('\\')
    text.gsub(ESCAPES) do |escape, match|
      if high = match[1]?
        (0x10000 + ((high.to_i(16) - 0xD800) << 10) + match[2].to_i(16) - 0xDC00).chr.to_s
      elsif hex = match[3]?
        code = hex.to_i(16)
        (0xD800..0xDFFF).includes?(code) ? escape : code.chr.to_s
      else
        case char = match[4]
        when "t" then "\t"
        when "b" then "\b"
        when "n" then "\n"
        when "r" then "\r"
        else          char
        end
      end
    end
  end
end
