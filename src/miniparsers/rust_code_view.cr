# Lexical view of Rust source with comments and string literals masked while
# preserving character offsets and line breaks for source-oriented scanners.
module Noir::RustCodeView
  def self.mask_comments_and_strings(source : String) : String
    chars = source.chars
    masked = chars.dup
    mask = ->(from : Int32, to : Int32) do
      (from...to).each { |index| masked[index] = ' ' unless chars[index].in?('\n', '\r') }
    end
    i = 0
    while i < chars.size
      if raw_end = raw_string_end(chars, i)
        mask.call(i, raw_end)
        i = raw_end
      elsif char_end = char_literal_end(chars, i)
        i = char_end
      elsif chars[i] == '"'
        start = i
        i += 1
        while i < chars.size
          if chars[i] == '\\'
            i += 2
          elsif chars[i] == '"'
            i += 1
            break
          else
            i += 1
          end
        end
        mask.call(start, i)
      elsif chars[i] == '/' && chars[i + 1]? == '/'
        start = i
        i += 2
        while i < chars.size && chars[i] != '\n'
          i += 1
        end
        mask.call(start, i)
      elsif chars[i] == '/' && chars[i + 1]? == '*'
        start = i
        i += 2
        depth = 1
        while i < chars.size && depth > 0
          if chars[i] == '/' && chars[i + 1]? == '*'
            depth += 1
            i += 2
          elsif chars[i] == '*' && chars[i + 1]? == '/'
            depth -= 1
            i += 2
          else
            i += 1
          end
        end
        mask.call(start, i)
      else
        i += 1
      end
    end
    masked.join
  end

  private def self.raw_string_end(chars : Array(Char), start : Int32) : Int32?
    i = start
    i += 1 if chars[i]? == 'b' && chars[i + 1]? == 'r'
    return unless chars[i]? == 'r'
    i += 1
    hashes = 0
    while chars[i]? == '#'
      hashes += 1
      i += 1
    end
    return unless chars[i]? == '"'
    i += 1
    while i < chars.size
      if chars[i] == '"'
        closing_hashes = 0
        while closing_hashes < hashes && chars[i + closing_hashes + 1]? == '#'
          closing_hashes += 1
        end
        return i + 1 + hashes if closing_hashes == hashes
      end
      i += 1
    end
    chars.size
  end

  private def self.char_literal_end(chars : Array(Char), start : Int32) : Int32?
    i = start
    i += 1 if chars[i]? == 'b' && chars[i + 1]? == '\''
    return unless chars[i]? == '\''

    i += 1
    return if chars[i]?.nil? || chars[i] == '\n' || chars[i] == '\r'
    if chars[i] == '\\'
      i += 1
      case chars[i]?
      when 'u'
        if chars[i + 1]? == '{'
          i += 2
          while i < chars.size && chars[i] != '}'
            i += 1
          end
          i += 1 if chars[i]? == '}'
        else
          i += 1
        end
      when 'x'
        i += 3
      else
        i += 1
      end
    else
      i += 1
    end
    i + 1 if chars[i]? == '\''
  end
end
