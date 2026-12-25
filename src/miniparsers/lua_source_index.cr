require "./lua_callee_extractor"
require "../utils/char_offsets"

module Noir
  # Lua's call sugar allows a single literal argument without parentheses.
  # Read names from the code view, but slice literals from the aligned
  # comment-free view so quotes, commas and Unicode keep their positions.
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

    getter source : String
    getter code : String
    getter calls = [] of Call
    getter pairs = {} of Int32 => Int32
    getter offsets : CharOffsets
    getter mask : CharOffsets

    CALL = /(?<![.\w:])(?:([A-Za-z_]\w*)\s*[:.]\s*)?([A-Za-z_]\w*)\s*(?=[("'\{]|\[\[)/

    def initialize(content : String)
      @raw = chars = content.chars
      @source = LuaCalleeExtractor.strip_comments(chars)
      @code = LuaCalleeExtractor.strip_non_code(chars)
      @offsets = CharOffsets.new(@source)
      @mask = CharOffsets.new(@code)
      stack = [] of Int32
      @mask.chars.each_with_index do |char, i|
        case char
        when '(', '[', '{' then stack << i
        when ')', ']', '}' then stack.pop?.try { |left| @pairs[left] = i }
        end
      end
      @code.scan(CALL) do |match|
        start = @mask.begin(match)
        open = @mask.end(match)
        parens = @mask.chars[open]? == '('
        close = parens ? @pairs[open]? : nil
        first = literal_at(parens ? open + 1 : open)
        second = if first && @offsets.chars[comma = skip_space(first.finish)]? == ','
                   literal_at(comma + 1)
                 end
        @calls << Call.new(match[1]?, match[2], assigned_before(start), start,
          @offsets.line(start), first, second, close)
      end
    end

    private def assigned_before(start : Int32) : String?
      i = start - 1
      chars = @mask.chars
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
      @mask.slice(i + 1, finish) if finish > i + 1 && (i < 0 || chars[i] != '.')
    end

    def skip_space(start : Int32) : Int32
      i = start
      while @mask.chars[i]?.try(&.whitespace?)
        i += 1
      end
      i
    end

    private def literal_at(pos : Int32) : Literal?
      start = skip_space(pos)
      # The comment-free view hides long strings. Read them from the original
      # input only after the masked view has identified the token position.
      chars = @raw
      if chars[start]? == '[' && (equals = LuaCalleeExtractor.long_bracket_equals(chars, start))
        finish = LuaCalleeExtractor.long_bracket_end(chars, start, chars.size) || return
        return if chars[skip_space(finish)]? == '.'
        width = equals + 2
        body = chars[(start + width)...(finish - width)].join
        return Literal.new(body.gsub(/\r\n|\n\r|\r/, "\n").lchop('\n'), finish)
      end
      quote = chars[start]?
      return unless quote == '"' || quote == '\''
      i = start + 1
      while char = chars[i]?
        return Literal.new(@offsets.slice(start + 1, i), i + 1) if char == quote
        i += char == '\\' ? 2 : 1
      end
    end

    # Bracket keys can contain characters that would terminate a regular
    # identifier. Require a single assignment operator after the closing ']'.
    def each_string_key(&)
      @pairs.each do |open, close|
        next unless @mask.chars[open] == '['
        key = literal_at(open + 1)
        next unless key && skip_space(key.finish) == close
        equals = skip_space(close + 1)
        next unless @mask.chars[equals]? == '=' && @mask.chars[equals + 1]? != '='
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
          elsif @mask.chars[i] == '[' && (name = literal_at(i + 1)) && (finish = @pairs[i]?)
            equals = skip_space(finish + 1)
            if skip_space(name.finish) == finish && @mask.chars[equals]? == '=' && @mask.chars[equals + 1]? != '='
              result << {name.text, equals + 1}
            end
          end
        end
        field_start = @mask.chars[i].in?(',', ';')
        i = (@pairs[i]? || i) + 1
      end
      result
    end
  end
end
