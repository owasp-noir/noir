require "./lua_callee_extractor"
require "../utils/char_offsets"

module Noir
  # Lua's call sugar allows a single literal argument without parentheses.
  # Read names from the code view, but slice literals from the aligned
  # original source so quotes, commas and Unicode keep their positions.
  class LuaSourceIndex
    record Literal, text : String, finish : Int32
    record Call, receiver : String?, name : String, assigned : String?, start : Int32,
      row : Int32, first : Literal?, second : Literal?, close : Int32? do
      def limits(source : String, after : Int32) : Tuple(Int32, Int32)
        if finish = close
          {finish, finish}
        else
          {source.index('\n', after) || source.size, source.size}
        end
      end
    end

    getter source : String { LuaCalleeExtractor.strip_comments(@raw) }
    getter raw : Array(Char)
    getter code : String
    getter calls = [] of Call
    getter pairs = {} of Int32 => Int32
    getter offsets : CharOffsets
    getter mask : CharOffsets

    CALL = /(?<![.\w:])(?:([A-Za-z_]\w*)\s*[:.]\s*)?([A-Za-z_]\w*)\s*(?=[("'\{]|\[\[)/

    def initialize(content : String)
      @offsets = CharOffsets.new(content)
      @raw = @offsets.chars
      @code = LuaCalleeExtractor.strip_non_code(@raw)
      @mask = CharOffsets.new(@code)
      @masked_chars = @mask.chars
      stack = [] of Int32
      @masked_chars.each_with_index do |char, i|
        case char
        when '(', '[', '{' then stack << i
        when ')', ']', '}' then stack.pop?.try { |left| @pairs[left] = i }
        end
      end
      @code.scan(CALL) do |match|
        start = @mask.begin(match)
        next if member_at?(start)
        open = @mask.end(match)
        parens = @masked_chars[open]? == '('
        close = parens ? @pairs[open]? : nil
        first = literal_at(parens ? open + 1 : open)
        second = if first && @masked_chars[comma = skip_space(first.finish)]? == ','
                   literal_at(comma + 1)
                 end
        @calls << Call.new(match[1]?, match[2], assigned_before(start), start,
          @offsets.line(start), first, second, close)
      end
    end

    private def assigned_before(start : Int32) : String?
      i = start - 1
      chars = @masked_chars
      while i >= 0 && chars[i].whitespace?
        i -= 1
      end
      return unless i > 0 && chars[i] == '='
      i -= 1
      while i >= 0 && chars[i].whitespace?
        i -= 1
      end
      finish = i + 1
      while i >= 0 && (chars[i].alphanumeric? || chars[i] == '_')
        i -= 1
      end
      @mask.slice(i + 1, finish) if finish > i + 1 && !member_at?(i + 1)
    end

    def skip_space(start : Int32) : Int32
      i = start
      while i < @masked_chars.size && @masked_chars[i].ascii_whitespace?
        i += 1
      end
      i
    end

    # A space or a masked comment may separate a receiver from its dot.
    # Two dots are concatenation, so the next name starts a new expression.
    def member_at?(start : Int32) : Bool
      i = start - 1
      chars = @masked_chars
      while i >= 0 && chars[i].whitespace?
        i -= 1
      end
      i >= 0 && chars[i] == '.' && (i == 0 || chars[i - 1] != '.')
    end

    # A literal prefix of a dynamic expression is not a complete argument.
    # Fold only chains of literal operands, without repeatedly copying them.
    def literal_at(pos : Int32) : Literal?
      part = string_at(skip_space(pos)) || return
      builder = nil
      loop do
        op = skip_space(part.finish)
        break unless @masked_chars[op]? == '.'
        return unless @masked_chars[op + 1]? == '.'
        (builder ||= String::Builder.new) << part.text
        part = string_at(skip_space(op + 2)) || return
      end
      # Lua strings can contain arbitrary bytes. Emit only complete UTF-8
      # text, even when adjacent literals split a single code point.
      part = Literal.new((builder << part.text).to_s, part.finish) if builder
      part if part.text.valid_encoding?
    end

    private def string_at(start : Int32) : Literal?
      # The mask hides long strings. Read them from the original
      # input only after the masked view has identified the token position.
      chars = @raw
      if chars[start]? == '[' && (equals = LuaCalleeExtractor.long_bracket_equals(chars, start))
        finish = LuaCalleeExtractor.long_bracket_end(chars, start, chars.size) || return
        width = equals + 2
        body = @offsets.slice(start + width, finish - width)
        return Literal.new(body.gsub(/\r\n|\n\r|\r/, "\n").lchop('\n'), finish)
      end
      quote = chars[start]?
      return unless quote == '"' || quote == '\''
      # Keep the common unescaped path to one slice. Escape values are Lua
      # bytes, so a multibyte character may span several escapes or operands.
      segment = i = start + 1
      decoded = nil
      while i < chars.size
        char = chars[i]
        case char
        when quote
          tail = @offsets.slice(segment, i)
          return Literal.new(decoded ? (decoded << tail).to_s : tail, i + 1)
        when '\r', '\n'
          return
        when '\\'
          decoded ||= String::Builder.new
          decoded << @offsets.slice(segment, i) if segment < i
          segment = i = read_escape(decoded, i + 1) || return
        else
          i += 1
        end
      end
    end

    # Return the character position after a Lua short-string escape.
    private def read_escape(out_text : String::Builder, pos : Int32) : Int32?
      chars = @raw
      char = chars[pos]? || return
      i = pos + 1
      case char
      when '\\', '\'', '"' then out_text << char
      when 'a'             then out_text << '\a'
      when 'b'             then out_text << '\b'
      when 'f'             then out_text << '\f'
      when 'n'             then out_text << '\n'
      when 'r'             then out_text << '\r'
      when 't'             then out_text << '\t'
      when 'v'             then out_text << '\v'
      when '\r', '\n'
        out_text << '\n'
        other = char == '\n' ? '\r' : '\n'
        i += 1 if chars[i]? == other
      when 'z'
        while chars[i]?.try(&.ascii_whitespace?)
          i += 1
        end
      when '0'..'9'
        byte = char.ord - '0'.ord
        while i < pos + 3 && chars[i]?.try(&.ascii_number?)
          byte = byte * 10 + chars[i].ord - '0'.ord
          i += 1
        end
        return if byte > 255
        out_text.write_byte(byte.to_u8)
      when 'x'
        high = chars[i]?.try(&.to_i?(16)) || return
        low = chars[i + 1]?.try(&.to_i?(16)) || return
        out_text.write_byte((high * 16 + low).to_u8)
        i += 2
      when 'u'
        return unless chars[i]? == '{'
        i += 1
        codepoint = 0
        while digit = chars[i]?.try(&.to_i?(16))
          codepoint = codepoint * 16 + digit
          return if codepoint > 0x10ffff
          i += 1
        end
        return unless i > pos + 2 && chars[i]? == '}'
        return if 0xd800 <= codepoint <= 0xdfff
        out_text << codepoint.chr
        i += 1
      else
        return
      end
      i
    end

    # Read one static component of a field access, either .key or ["key"].
    def field_at(pos : Int32) : Literal?
      start = skip_space(pos)
      case @masked_chars[start]?
      when '.'
        if name = @mask.match(/\G\.\s*([A-Za-z_]\w*)/, start)
          Literal.new(name[1], @mask.end(name))
        end
      when '['
        close = @pairs[start]? || return
        name = literal_at(start + 1) || return
        Literal.new(name.text, close + 1) if skip_space(name.finish) == close
      end
    end

    def assignment_at?(pos : Int32) : Bool
      equals = skip_space(pos)
      @masked_chars[equals]? == '=' && @masked_chars[equals + 1]? != '='
    end

    # Bracket keys can contain characters that would terminate a regular
    # identifier. Require a single assignment operator after the closing ']'.
    def each_string_key(&)
      @pairs.each do |open, close|
        next unless @masked_chars[open] == '['
        key = literal_at(open + 1)
        next unless key && skip_space(key.finish) == close
        equals = skip_space(close + 1)
        next unless assignment_at?(equals)
        yield key.text, open, equals + 1
      end
    end

    # Read the direct fields of one table, jumping over child containers.
    def fields(open : Int32) : Array(Tuple(String, Int32))
      result = [] of Tuple(String, Int32)
      close = @pairs[open]? || return result
      i = open + 1
      field_start = true
      while i < close
        i = skip_space(i)
        break if i >= close
        if field_start
          if key = @mask.match(/\G([A-Za-z_]\w*)\s*=(?!=)/, i)
            result << {key[1], @mask.end(key)}
          elsif @masked_chars[i] == '[' && (name = literal_at(i + 1)) && (finish = @pairs[i]?)
            equals = skip_space(finish + 1)
            if skip_space(name.finish) == finish && assignment_at?(equals)
              result << {name.text, equals + 1}
            end
          end
        end
        # Commas and semicolons within a closure separate statements or
        # locals, not fields of the enclosing table.
        if @masked_chars[i] == 'f' && (finish = LuaCalleeExtractor.function_end_at(@masked_chars, i, close))
          i = finish + 3
          field_start = false
          next
        end
        field_start = @masked_chars[i].in?(',', ';')
        i = (@pairs[i]? || i) + 1
      end
      result
    end
  end
end
