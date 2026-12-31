module Noir::CrystalLexer
  extend self

  private alias OuterString = NamedTuple(quote: UInt8, triple_quoted: Bool, depth: Int32)

  HEREDOC_OPEN = /\A<<-(?:'([^'\r\n]+)'|"([^"\r\n]+)"|([\p{L}_][\p{L}\p{N}_]*))/

  # Every masked span crosses a line break or covers entire heredoc
  # rows. Slice out just the surviving prefix and suffix, preserving
  # physical row numbers without copying the file or storing blank rows.
  def each_statement_line(source : String, & : String, Int32 ->) : Nil
    spans = [] of Tuple(Int32, Int32)
    openers = [] of Tuple(Int32, Int32)
    walk_code(source, source.bytesize, spans, heredoc_openers: openers) { }
    start = span_index = opener_index = 0
    row = 1
    while start < source.bytesize
      finish = source.byte_index('\n', start) || source.bytesize
      left, right = start, finish
      while (span = spans[span_index]?) && span[0] < finish
        if span[1] > finish
          right = span[0]
          break
        end
        left = span[1]
        span_index += 1
      end
      while (opener = openers[opener_index]?) && opener[0] < left
        opener_index += 1
      end
      if right > left
        if (opener = openers[opener_index]?) && opener[0] < right
          line, opener_index = without_heredoc_openers(source, left, right, openers, opener_index)
          yield line, row
        else
          yield source.byte_slice(left, right - left), row
        end
      end
      row += 1
      start = finish + 1
    end
  end

  # Reconstructed bodies retain blank physical rows instead of heredoc data.
  # Replace the opening syntax too, so parsing that body again cannot hide
  # executable statements after the removed terminator.
  private def without_heredoc_openers(source : String, left : Int32, right : Int32,
                                      openers : Array(Tuple(Int32, Int32)), index : Int32) : Tuple(String, Int32)
    line = String.build do |io|
      cursor = left
      while (opener = openers[index]?) && opener[0] < right
        io << source.byte_slice(cursor, opener[0] - cursor)
        io << "(nil)"
        cursor = opener[1]
        index += 1
      end
      io << source.byte_slice(cursor, right - cursor)
    end
    {line, index}
  end

  private def heredoc_end(source : String, start : Int32, delimiter : String) : Int32
    while start < source.bytesize
      finish = source.byte_index('\n', start) || source.bytesize
      # Crystal permits indentation but requires the entire remaining
      # line to equal the delimiter. Include the terminator in the mask
      # so a delimiter named `end` cannot close the surrounding block.
      while start < finish && source.byte_at(start).in?(' '.ord, '\t'.ord)
        start += 1
      end
      stop = finish
      stop -= 1 if stop > start && source.byte_at(stop - 1) == '\r'.ord
      if stop - start == delimiter.bytesize && source.to_slice[start, delimiter.bytesize] == delimiter.to_slice
        return finish
      end
      start = finish + 1
    end
    source.bytesize
  end

  # True when a byte offset is executable code, including a Crystal string
  # interpolation, rather than literal string or percent-string content.
  def code_position?(content : String, byte_offset : Int32) : Bool
    walk_code(content, byte_offset) { }
  end

  # Expose code positions to the statement parser in the same pass that
  # tracks percent strings, interpolation and escaped delimiters.
  def walk_code(content : String, byte_offset : Int32, multiline : Array(Tuple(Int32, Int32))? = nil, *, include_interpolation : Bool = false, heredoc_openers : Array(Tuple(Int32, Int32))? = nil, &) : Bool
    quote = nil.as(UInt8?)
    triple_quoted = false
    escaped = false
    percent_open = nil.as(UInt8?)
    percent_close = nil.as(UInt8?)
    percent_depth = 0
    percent_start = quote_start = 0
    pending = nil.as(Array(String)?)
    percent_escaped = false
    regex_class = false
    percent_regex = false
    interpolation_depth = 0
    outer_strings = nil.as(Array(OuterString)?)
    last_newline = -1
    offset = 0

    while offset < byte_offset
      byte = content.byte_at(offset)
      last_newline = offset if byte == '\n'.ord
      yield offset, byte if !quote && !percent_close && (include_interpolation || interpolation_depth == 0)

      if percent_close
        if percent_escaped
          percent_escaped = false
        elsif byte == '\\'.ord
          percent_escaped = true
        elsif percent_regex && byte == '['.ord
          regex_class = true
        elsif percent_regex && regex_class && byte == ']'.ord
          regex_class = false
        elsif percent_regex && regex_class
          # A slash in a regex character class does not close the literal.
        elsif percent_open && byte == percent_open
          percent_depth += 1
        elsif byte == percent_close
          percent_depth -= 1
          if percent_depth == 0
            if multiline && interpolation_depth == 0 && last_newline > percent_start
              multiline << {percent_start, offset + 1}
            end
            percent_open = nil
            percent_close = nil
          end
        end
      elsif quote
        if escaped
          escaped = false
        elsif byte == '\\'.ord
          escaped = true
        elsif triple_quoted && byte == '"'.ord && triple_quote?(content, offset)
          if multiline && interpolation_depth == 0 && last_newline > quote_start
            multiline << {quote_start, offset + 3}
          end
          quote = nil
          triple_quoted = false
          offset += 3
          next
        elsif quote != '\''.ord && byte == '#'.ord && offset + 1 < byte_offset && content.byte_at(offset + 1) == '{'.ord
          (outer_strings ||= [] of OuterString) << {quote: quote, triple_quoted: triple_quoted, depth: interpolation_depth}
          quote = nil
          triple_quoted = false
          interpolation_depth = 1
          offset += 2
          next
        elsif !triple_quoted && byte == quote
          if multiline && quote != '\''.ord && interpolation_depth == 0 && last_newline > quote_start
            multiline << {quote_start, offset + 1}
          end
          quote = nil
        end
      elsif byte == '"'.ord && triple_quote?(content, offset)
        quote_start = offset if interpolation_depth == 0
        quote = byte
        triple_quoted = true
        offset += 3
        next
      elsif byte.in?('"'.ord, '\''.ord, '`'.ord)
        quote_start = offset if interpolation_depth == 0
        quote = byte
      elsif byte == '<'.ord && content.byte_at?(offset + 1) == '<'.ord && content.byte_at?(offset + 2) == '-'.ord
        # Limit UTF-8 validation by the regex engine to this row.
        finish = content.byte_index('\n', offset) || byte_offset
        if marker = HEREDOC_OPEN.match(content.byte_slice(offset, finish - offset))
          (pending ||= [] of String) << (marker[1]? || marker[2]? || marker[3])
          heredoc_openers.try &.push({offset, offset + marker.byte_end(0)})
          offset += marker.byte_end(0)
          next
        end
      elsif byte == '\n'.ord && (delimiters = pending)
        delimiters.each do |delimiter|
          start = offset + 1
          finish = heredoc_end(content, start, delimiter)
          multiline.try &.push({start, finish}) if interpolation_depth == 0 && finish > start
          return false if byte_offset < finish
          offset = finish
          break if offset == byte_offset
        end
        pending = nil
      elsif byte == '#'.ord
        finish = content.byte_index('\n', offset) || content.bytesize
        return false if byte_offset <= finish
        offset = finish
        next
      elsif byte == '/'.ord && regex_opener?(content, offset)
        # Slash-delimited regexes can contain interpolation, parentheses
        # and comment markers. Reuse the non-nesting %r/.../ state.
        percent_start = offset
        percent_regex = true
        percent_close = byte
        percent_depth = 1
      elsif byte == '%'.ord
        delimiter_offset = offset + 1
        if delimiter_offset < byte_offset && content.byte_at(delimiter_offset).in?('q'.ord, 'Q'.ord, 'w'.ord, 'W'.ord, 'i'.ord, 'r'.ord, 'x'.ord)
          delimiter_offset += 1
        end
        if delimiter_offset < byte_offset
          opener = content.byte_at(delimiter_offset)
          closer = case opener
                   when '('.ord          then ')'.ord.to_u8
                   when '['.ord          then ']'.ord.to_u8
                   when '{'.ord          then '}'.ord.to_u8
                   when '<'.ord          then '>'.ord.to_u8
                   when '/'.ord, '|'.ord then opener
                   end
          if closer
            percent_start = offset
            percent_regex = content.byte_at?(offset + 1) == 'r'.ord
            percent_open = opener if opener != closer
            percent_close = closer
            percent_depth = 1
            offset = delimiter_offset + 1
            next
          end
        end
      elsif interpolation_depth > 0 && byte == '{'.ord
        interpolation_depth += 1
      elsif interpolation_depth > 0 && byte == '}'.ord
        interpolation_depth -= 1
        if interpolation_depth == 0 && outer_strings
          outer_string = outer_strings.pop
          interpolation_depth = outer_string[:depth]
          quote = outer_string[:quote]
          triple_quoted = outer_string[:triple_quoted]
        end
      end

      offset += 1
    end

    if multiline && percent_close && last_newline > percent_start
      multiline << {percent_start, byte_offset}
    end
    if multiline && quote && last_newline > quote_start
      multiline << {quote_start, byte_offset}
    end
    quote.nil? && percent_close.nil?
  end

  # Offsets must be sorted in source order. Inspect all requested positions
  # during one lexical pass instead of rescanning each preceding prefix.
  def code_positions(content : String, offsets : Array(Int32)) : Array(Bool)
    result = Array(Bool).new(offsets.size, false)
    return result if offsets.empty?
    index = 0
    walk_code(content, Math.min(offsets.last + 1, content.bytesize), include_interpolation: true) do |offset, _|
      while (target = offsets[index]?) && target <= offset
        result[index] = target == offset
        index += 1
      end
    end
    result
  end

  # A compact code-range cursor for monotonically increasing candidate offsets.
  class CodeCursor
    @ranges = [] of Tuple(Int32, Int32)
    @index = 0

    def initialize(source : String)
      start = finish = -1
      CrystalLexer.walk_code(source, source.bytesize, include_interpolation: true) do |offset, _|
        if offset == finish
          finish += 1
        else
          @ranges << {start, finish} if start >= 0
          start = offset
          finish = offset + 1
        end
      end
      @ranges << {start, finish} if start >= 0
    end

    def code?(offset : Int32) : Bool
      while range = @ranges[@index]?
        return false if offset < range[0]
        return true if offset < range[1]
        @index += 1
      end
      false
    end
  end

  private def triple_quote?(source : String, offset : Int32) : Bool
    source.byte_at?(offset + 1) == '"'.ord && source.byte_at?(offset + 2) == '"'.ord
  end

  private def regex_opener?(source : String, offset : Int32) : Bool
    previous = offset - 1
    while previous >= 0 && source.byte_at(previous).in?(' '.ord, '\t'.ord)
      previous -= 1
    end
    return false unless previous < 0 || source.byte_at(previous).in?('('.ord, ','.ord, '='.ord, '~'.ord, '['.ord, '\n'.ord)
    following = source.byte_at?(offset + 1)
    !!(following && !following.unsafe_chr.ascii_whitespace? && following != '/'.ord)
  end

  def strip_comment(line : String) : String
    return line unless line.includes?('#')
    walk_code(line, line.bytesize) do |offset, byte|
      return line.byte_slice(0, offset) if byte == '#'.ord
    end
    line
  end
end
