module Noir::DartComments
  # Dart permits nested block comments and both single and triple quoted
  # strings. The general C-family stripper does not model either feature,
  # so Dart source needs its own pass before regex-based parsing.
  #
  # Comment and literal contents are replaced one character at a time,
  # preserving character offsets and newlines. Set `mask_literals` for a
  # code-only view that can be used to reject regex matches inside strings.
  def self.strip(text : String, mask_literals : Bool = false) : String
    return text unless mask_literals || text.includes?("//") || text.includes?("/*")

    chars = text.chars
    result = String::Builder.new
    i = 0

    while i < chars.size
      if raw_string_prefix?(chars, i)
        quote_index = i + 1
        finish = string_end(chars, quote_index, raw: true) || chars.size
        append_range(result, chars, i, finish, mask_literals)
        i = finish
      elsif quote?(chars[i])
        finish = string_end(chars, i, raw: false) || chars.size
        append_range(result, chars, i, finish, mask_literals)
        i = finish
      elsif chars[i] == '/' && chars[i + 1]? == '/'
        result << "  "
        i += 2
        while i < chars.size && chars[i] != '\n'
          result << ' '
          i += 1
        end
      elsif chars[i] == '/' && chars[i + 1]? == '*'
        i = append_block_comment(result, chars, i)
      else
        result << chars[i]
        i += 1
      end
    end

    result.to_s
  end

  # Regex matches keep the character offsets of `strip`, so compare the
  # original and masked character arrays at the token start to discard
  # matches that originated inside a string literal.
  def self.code_at?(source : Array(Char), code : Array(Char), index : Int32?) : Bool
    return false unless index

    source[index]? == code[index]?
  end

  private def self.append_block_comment(result : String::Builder, chars : Array(Char), start : Int32) : Int32
    depth = 1
    i = start + 2
    result << "  "

    while i < chars.size
      if chars[i] == '/' && chars[i + 1]? == '*'
        depth += 1
        result << "  "
        i += 2
      elsif chars[i] == '*' && chars[i + 1]? == '/'
        depth -= 1
        result << "  "
        i += 2
        return i if depth == 0
      else
        result << (chars[i] == '\n' ? '\n' : ' ')
        i += 1
      end
    end

    i
  end

  # Adjacent string literals form one value, even with different delimiters.
  # Callers may pass the remainder of a route declaration after the value.
  def self.leading_string(text : String) : String?
    chars = text.strip.chars
    pos = 0
    value = String::Builder.new
    loop do
      raw = raw_string_prefix?(chars, pos)
      pos += 1 if raw
      quote = chars[pos]?
      break unless quote?(quote)
      width = chars[pos + 1]? == quote && chars[pos + 2]? == quote ? 3 : 1
      finish = string_end(chars, pos, raw) || return
      (pos + width...finish - width).each { |i| value << chars[i] }
      pos = finish
      while chars[pos]?.try(&.whitespace?)
        pos += 1
      end
    end
    value.to_s if pos > 0
  end

  private def self.string_end(chars : Array(Char), quote_index : Int32, raw : Bool) : Int32?
    quote = chars[quote_index]
    triple = chars[quote_index + 1]? == quote && chars[quote_index + 2]? == quote
    i = quote_index + (triple ? 3 : 1)
    escaped = false

    while i < chars.size
      char = chars[i]
      if !raw && escaped
        escaped = false
      elsif !raw && char == '\\'
        escaped = true
      elsif !raw && char == '$' && chars[i + 1]? == '{'
        i = interpolation_end(chars, i + 2)
        next
      elsif triple
        return i + 3 if char == quote && chars[i + 1]? == quote && chars[i + 2]? == quote
      elsif char == quote
        return i + 1
      end
      i += 1
    end

    nil
  end

  private def self.interpolation_end(chars : Array(Char), start : Int32) : Int32
    depth = 1
    i = start

    while i < chars.size
      if raw_string_prefix?(chars, i)
        i = string_end(chars, i + 1, raw: true) || chars.size
      elsif quote?(chars[i])
        i = string_end(chars, i, raw: false) || chars.size
      elsif chars[i] == '/' && chars[i + 1]? == '/'
        i += 2
        while i < chars.size && chars[i] != '\n'
          i += 1
        end
      elsif chars[i] == '/' && chars[i + 1]? == '*'
        i = skip_block_comment(chars, i)
      else
        case chars[i]
        when '{'
          depth += 1
        when '}'
          depth -= 1
          return i + 1 if depth == 0
        else
          # Continue through the interpolation expression.
        end
        i += 1
      end
    end

    chars.size
  end

  private def self.skip_block_comment(chars : Array(Char), start : Int32) : Int32
    depth = 1
    i = start + 2
    while i < chars.size
      if chars[i] == '/' && chars[i + 1]? == '*'
        depth += 1
        i += 2
      elsif chars[i] == '*' && chars[i + 1]? == '/'
        depth -= 1
        i += 2
        return i if depth == 0
      else
        i += 1
      end
    end

    i
  end

  private def self.append_range(result : String::Builder, chars : Array(Char), start : Int32, finish : Int32, mask : Bool)
    while start < finish
      char = chars[start]
      result << (mask && char != '\n' ? ' ' : char)
      start += 1
    end
  end

  private def self.quote?(char : Char?) : Bool
    char == '"' || char == '\''
  end

  private def self.raw_string_prefix?(chars : Array(Char), index : Int32) : Bool
    return false unless chars[index]? == 'r' || chars[index]? == 'R'
    return false unless quote?(chars[index + 1]?)
    return true if index == 0

    previous = chars[index - 1]
    !(previous.alphanumeric? || previous == '_')
  end
end
