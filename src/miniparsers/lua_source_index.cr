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
      stack = [] of Int32
      @mask.chars.each_with_index do |char, i|
        case char
        when '(', '[', '{' then stack << i
        when ')', ']', '}' then stack.pop?.try { |left| @pairs[left] = i }
        end
      end
      @code.scan(CALL) do |match|
        start = @mask.begin(match)
        next if member_at?(start)
        open = @mask.end(match)
        parens = @mask.chars[open]? == '('
        close = parens ? @pairs[open]? : nil
        first = literal_at(parens ? open + 1 : open)
        second = if first && @mask.chars[comma = skip_space(first.finish)]? == ','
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
      @mask.slice(i + 1, finish) if finish > i + 1 && !member_at?(i + 1)
    end

    def skip_space(start : Int32) : Int32
      i = start
      while @mask.chars[i]?.try(&.whitespace?)
        i += 1
      end
      i
    end

    # A space or a masked comment may separate a receiver from its dot.
    # Two dots are concatenation, so the next name starts a new expression.
    def member_at?(start : Int32) : Bool
      i = start - 1
      chars = @mask.chars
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
        break unless @mask.chars[op]? == '.'
        return unless @mask.chars[op + 1]? == '.'
        (builder ||= String::Builder.new) << part.text
        part = string_at(skip_space(op + 2)) || return
      end
      return part unless builder
      Literal.new((builder << part.text).to_s, part.finish)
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
      i = start + 1
      while char = chars[i]?
        if char == quote
          text = @offsets.slice(start + 1, i)
          text = text.gsub(/\\(["'\\])/, "\\1") if text.includes?('\\')
          return Literal.new(text, i + 1)
        end
        i += char == '\\' ? 2 : 1
      end
    end

    # Read one static component of a field access, either .key or ["key"].
    def field_at(pos : Int32) : Literal?
      start = skip_space(pos)
      case @mask.chars[start]?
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
      @mask.chars[equals]? == '=' && @mask.chars[equals + 1]? != '='
    end

    # Bracket keys can contain characters that would terminate a regular
    # identifier. Require a single assignment operator after the closing ']'.
    def each_string_key(&)
      @pairs.each do |open, close|
        next unless @mask.chars[open] == '['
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
          elsif @mask.chars[i] == '[' && (name = literal_at(i + 1)) && (finish = @pairs[i]?)
            equals = skip_space(finish + 1)
            if skip_space(name.finish) == finish && assignment_at?(equals)
              result << {name.text, equals + 1}
            end
          end
        end
        # Commas and semicolons within a closure separate statements or
        # locals, not fields of the enclosing table.
        if @mask.chars[i] == 'f' && (finish = LuaCalleeExtractor.function_end_at(@mask.chars, i, close))
          i = finish + 3
          field_start = false
          next
        end
        field_start = @mask.chars[i].in?(',', ';')
        i = (@pairs[i]? || i) + 1
      end
      result
    end
  end
end
