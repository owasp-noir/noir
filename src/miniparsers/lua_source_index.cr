require "./lua_callee_extractor"
require "../utils/char_offsets"

module Noir
  # Lua's call sugar allows a single literal argument without parentheses.
  # Read names from the code view, but slice literals from the aligned
  # original source so quotes, commas and Unicode keep their positions.
  class LuaSourceIndex
    # Masked Lua is usually ASCII even when the original strings contain
    # Unicode. Use the existing bytes directly in that case.
    private struct CodeChars
      include Indexable(Char)

      def initialize(mask : CharOffsets)
        @bytes = mask.content.to_slice
        @chars = mask.ascii? ? nil : mask.chars
      end

      def size : Int32
        @chars.try(&.size) || @bytes.size
      end

      def unsafe_fetch(index : Int) : Char
        if chars = @chars
          chars.unsafe_fetch(index)
        else
          @bytes.unsafe_fetch(index).unsafe_chr
        end
      end
    end

    record Literal, text : String, finish : Int32
    record Call, receiver : String?, name : String, assigned : String?, start : Int32,
      row : Int32, first : Literal?, second : Literal?, close : Int32? do
      def limits(source : String | CharOffsets, after : Int32) : Tuple(Int32, Int32)
        if finish = close
          {finish, finish}
        elsif source.is_a?(CharOffsets)
          {source.line_end(after), source.content.size}
        else
          {LuaCalleeExtractor.line_end_at(source, after), source.size}
        end
      end
    end

    getter source : String do
      content = @offsets.content
      LuaCalleeExtractor.comments_or_brackets?(content) ? LuaCalleeExtractor.strip_comments(raw) : content
    end

    def raw : Array(Char)
      @offsets.chars
    end

    getter code : String
    getter calls : Array(Call)
    getter pairs = {} of Int32 => Int32
    getter offsets : CharOffsets
    getter mask : CharOffsets

    # A grouped call can be the first statement after a parameter list.
    @parameter_end : Int32?

    def initialize(content : String)
      @offsets = CharOffsets.new(content, paired_newlines: true, collect_chars: true)
      @mask = LuaCalleeExtractor.code_offsets(@offsets)
      @code = @mask.content
      @masked_chars = CodeChars.new(@mask)
      openers = index_delimiters
      @calls = Array(Call).new(openers.size)
      openers.each { |open| read_call(open) }
    end

    # Collect possible call sites while pairing delimiters so we can
    # reserve space for calls and read their closing positions in order.
    private def index_delimiters
      stack = [] of Int32
      openers = [] of Int32
      @masked_chars.each_with_index do |char, i|
        case char
        when '(', '{'
          stack << i
        when '['
          stack << i
          next unless @masked_chars[i + 1]? == '['
        when ')', ']', '}'
          stack.pop?.try { |left| @pairs[left] = i }
          next
        when '"', '\''
          # The mask places both quotes at the start of a string.
          next unless @masked_chars[i + 1]? == char
        else
          next
        end
        last = before_space(i) - 1
        openers << i if last >= 0 && (identifier_char?(@masked_chars[last]) || @masked_chars[last] == ')')
      end
      openers
    end

    # Unwrap only a complete identifier or a single dotted field. The
    # first parentheses in factory(f)(x) hold the arguments of factory.
    private def grouped_start(start : Int32, right : Int32) : Int32?
      loop do
        left = before_space(start) - 1
        return unless left >= 0 && @masked_chars[left] == '('
        start = left
        break if @pairs[left]? == right
      end
      previous = before_space(start)
      if previous > 0 && previous - 1 != @parameter_end
        char = @masked_chars[previous - 1]
        return if char.in?(')', ']', '}', '"', '\'')
        if identifier_char?(char)
          word = identifier_start(previous) || return
          return unless LuaCalleeExtractor::KEYWORDS.includes?(@mask.slice(word, previous))
        end
      end
      start
    end

    # Adjacent calls often share a receiver and method. Identifiers are
    # ASCII, so their byte length equals their character count.
    private def call_identifier(start : Int32, finish : Int32, previous : String?) : String
      byte = @mask.byte(start)
      length = finish - start
      if previous && previous.bytesize == length && @code.to_slice[byte, length] == previous.to_slice
        return previous
      end
      @code.byte_slice(byte, length)
    end

    private def read_call(open : Int32)
      finish = before_space(open)
      if @masked_chars[finish - 1] == ')'
        right = finish - 1
        return if right == @parameter_end
        finish = before_space(right)
        while finish > 0 && @masked_chars[finish - 1] == ')'
          finish = before_space(finish - 1)
        end
      end
      name = identifier_start(finish) || return
      prior = @calls.last?
      start = name
      previous = before_space(name)
      separator = previous - 1
      # A double colon terminates a label.
      colon = separator >= 0 && @masked_chars[separator] == ':' &&
              (separator == 0 || @masked_chars[separator - 1] != ':')
      if colon || member_dot?(separator)
        last = before_space(separator)
        start = identifier_start(last) || return
        previous = before_space(start)
        return if member_dot?(previous - 1)
        receiver = call_identifier(start, last, prior.try(&.receiver))
      end

      if right
        return if colon
        start = grouped_start(start, right) || return
        previous = before_space(start)
      end
      if LuaCalleeExtractor.function_keyword_at?(@masked_chars, previous - "function".size)
        @parameter_end = @pairs[open]?
        return
      end
      identifier = call_identifier(name, finish, prior.try(&.name))
      if !receiver && LuaCalleeExtractor::KEYWORDS.includes?(identifier)
        @parameter_end = @pairs[open]? if identifier == "function"
        return
      end

      first, second, close = call_arguments_at(open)
      @calls << Call.new(receiver, identifier, assigned_before(previous), start,
        @offsets.line(start), first, second, close)
    end

    private def call_arguments_at(open : Int32)
      parens = @masked_chars[open] == '('
      close = parens ? @pairs[open]? : nil
      first = if parens
                literal_at(open + 1, argument: true)
              elsif token = string_at(open)
                # In f "x" .. "y", concatenation applies to the call result.
                token if token.text.valid_encoding?
              end
      second = if first && @masked_chars[comma = skip_space(first.finish)]? == ','
                 literal_at(comma + 1, argument: parens)
               end
      {first, second, close}
    end

    private def before_space(pos : Int32) : Int32
      while pos > 0 && @masked_chars[pos - 1].ascii_whitespace?
        pos -= 1
      end
      pos
    end

    private def identifier_char?(char : Char) : Bool
      char.ascii_alphanumeric? || char == '_'
    end

    private def identifier_start(finish : Int32) : Int32?
      i = finish
      while i > 0 && identifier_char?(@masked_chars[i - 1])
        i -= 1
      end
      i if i < finish && !@masked_chars[i].ascii_number?
    end

    private def assigned_before(previous : Int32) : String?
      equals = previous - 1
      return unless equals > 0 && @masked_chars[equals] == '='
      finish = before_space(equals)
      name = identifier_start(finish) || return
      @mask.slice(name, finish) unless member_at?(name)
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
      member_dot?(before_space(start) - 1)
    end

    private def member_dot?(i : Int32) : Bool
      i >= 0 && @masked_chars[i] == '.' && (i == 0 || @masked_chars[i - 1] != '.')
    end

    # Grouping does not change the order of literal concatenation. Track
    # nesting without recursion and append all operands to one buffer.
    def literal_at(pos : Int32, *, argument : Bool = false) : Literal?
      depth = 0
      builder = nil
      pos = skip_space(pos)
      loop do
        while @masked_chars[pos]? == '('
          depth += 1
          pos = skip_space(pos + 1)
        end
        part = string_at(pos) || return
        finish = part.finish
        op = skip_space(finish)
        while depth > 0 && @masked_chars[op]? == ')'
          depth -= 1
          finish = op + 1
          op = skip_space(finish)
        end
        if @masked_chars[op]? == '.'
          return unless @masked_chars[op + 1]? == '.'
          (builder ||= String::Builder.new) << part.text
          pos = skip_space(op + 2)
          next
        end
        return unless depth == 0
        # A comparison or another expression can start with a string.
        if argument && (following = @masked_chars[op]?)
          return unless following == ',' || following == ')'
        end
        # Adjacent literals can split a UTF-8 code point.
        text = builder ? (builder << part.text).to_s : part.text
        return unless text.valid_encoding?
        return Literal.new(text, finish)
      end
    end

    private def string_at(start : Int32) : Literal?
      # The original view is reused only when no string or comment
      # markers exist. In that case we never need a raw character array.
      return if @mask.same?(@offsets)
      chars = raw
      if chars[start]? == '[' && (equals = LuaCalleeExtractor.long_bracket_equals(chars, start))
        finish = LuaCalleeExtractor.long_bracket_end(chars, start, chars.size) || return
        width = equals + 2
        body = @offsets.slice(start + width, finish - width)
        body = body.gsub(/\r\n|\n\r|\r/, "\n") if body.byte_index('\r')
        return Literal.new(body.lchop('\n'), finish)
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
      chars = raw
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

    private def identifier_end(start : Int32) : Int32?
      char = @masked_chars[start]? || return
      return unless char.ascii_letter? || char == '_'
      finish = start + 1
      while finish < @masked_chars.size && identifier_char?(@masked_chars[finish])
        finish += 1
      end
      finish
    end

    # Read one static component of a field access, either .key or ["key"].
    def field_at(pos : Int32) : Literal?
      start = skip_space(pos)
      case @masked_chars[start]?
      when '.'
        name = skip_space(start + 1)
        finish = identifier_end(name) || return
        Literal.new(@mask.slice(name, finish), finish)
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
          if finish = identifier_end(i)
            equals = skip_space(finish)
            if assignment_at?(equals)
              result << {@mask.slice(i, finish), equals + 1}
              i = equals + 1
              field_start = false
              next
            end
          elsif @masked_chars[i] == '[' && (name = literal_at(i + 1)) && (finish = @pairs[i]?)
            equals = skip_space(finish + 1)
            if skip_space(name.finish) == finish && assignment_at?(equals)
              result << {name.text, equals + 1}
            end
          end
        end
        # Commas and semicolons within a closure separate statements or
        # locals, not fields of the enclosing table.
        if @masked_chars[i] == 'f' && LuaCalleeExtractor.function_keyword_at?(@masked_chars, i) &&
           (finish = LuaCalleeExtractor.function_end_at(@mask.chars, i, close))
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
