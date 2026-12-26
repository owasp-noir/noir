module Noir::CrystalLexer
  extend self

  HEREDOC_OPEN = /\G<<-['"]?([A-Za-z_]\w*)/

  # Read multiline strings and heredocs in source order. Neither can
  # introduce another literal while the lexer is inside its body.
  def statement_lines(source : String) : Array(String)
    spans = [] of Tuple(Int32, Int32)
    walk_code(source, source.bytesize, spans) { }
    return source.lines if spans.empty?

    bytes = source.to_slice.dup
    spans.each do |start, finish|
      (start...finish).each { |i| bytes[i] = ' '.ord.to_u8 unless bytes[i] == '\n'.ord }
    end
    String.new(bytes).lines
  end

  private def heredoc_end(source : String, start : Int32, delimiter : String) : Int32
    while start < source.bytesize
      finish = source.byte_index('\n', start) || source.bytesize
      return start if heredoc_terminator?(source.byte_slice(start, finish - start).lstrip, delimiter)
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
  def walk_code(content : String, byte_offset : Int32, multiline : Array(Tuple(Int32, Int32))? = nil, &) : Bool
    quote = nil.as(UInt8?)
    triple_quoted = false
    escaped = false
    percent_open = nil.as(UInt8?)
    percent_close = nil.as(UInt8?)
    percent_depth = 0
    percent_start = quote_start = 0
    pending = nil.as(Array(String)?)
    percent_escaped = false
    interpolation_depths = [] of Int32
    outer_strings = [] of NamedTuple(quote: UInt8, triple_quoted: Bool)
    last_newline = -1
    offset = 0

    while offset < byte_offset
      byte = content.byte_at(offset)
      last_newline = offset if byte == '\n'.ord
      yield offset, byte if !quote && !percent_close && interpolation_depths.empty?

      if percent_close
        if percent_escaped
          percent_escaped = false
        elsif byte == '\\'.ord
          percent_escaped = true
        elsif percent_open && byte == percent_open
          percent_depth += 1
        elsif byte == percent_close
          percent_depth -= 1
          if percent_depth == 0
            if multiline && interpolation_depths.empty? && last_newline > percent_start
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
        elsif triple_quoted && byte == '"'.ord && content.byte_slice(offset, 3) == "\"\"\""
          if multiline && interpolation_depths.empty? && last_newline > quote_start
            multiline << {quote_start, offset + 3}
          end
          quote = nil
          triple_quoted = false
          offset += 3
          next
        elsif quote == '"'.ord && byte == '#'.ord && offset + 1 < byte_offset && content.byte_at(offset + 1) == '{'.ord
          outer_strings << {quote: quote, triple_quoted: triple_quoted}
          quote = nil
          triple_quoted = false
          interpolation_depths << 1
          offset += 2
          next
        elsif !triple_quoted && byte == quote
          if multiline && quote == '"'.ord && interpolation_depths.empty? && last_newline > quote_start
            multiline << {quote_start, offset + 1}
          end
          quote = nil
        end
      elsif byte == '"'.ord && content.byte_slice(offset, 3) == "\"\"\""
        quote_start = offset if interpolation_depths.empty?
        quote = byte
        triple_quoted = true
        offset += 3
        next
      elsif byte == '"'.ord || byte == '\''.ord
        quote_start = offset if interpolation_depths.empty?
        quote = byte
      elsif multiline && byte == '<'.ord && content.byte_at?(offset + 1) == '<'.ord
        if marker = HEREDOC_OPEN.match_at_byte_index(content, offset)
          (pending ||= [] of String) << marker[1]
        end
      elsif multiline && byte == '\n'.ord && (delimiters = pending)
        delimiters.each do |delimiter|
          start = offset + 1
          finish = heredoc_end(content, start, delimiter)
          multiline << {start, finish}
          offset = content.byte_index('\n', finish) || byte_offset
          break if offset == byte_offset
        end
        pending = nil
      elsif multiline && byte == '#'.ord
        offset = content.byte_index('\n', offset) || byte_offset
        next
      elsif byte == '/'.ord && regex_opener?(content, offset)
        # Slash-delimited regexes can contain interpolation, parentheses
        # and comment markers. Reuse the non-nesting %r/.../ state.
        percent_start = offset
        percent_close = byte
        percent_depth = 1
      elsif byte == '%'.ord
        delimiter_offset = offset + 1
        if delimiter_offset < byte_offset && content.byte_at(delimiter_offset).in?('q'.ord, 'Q'.ord, 'w'.ord, 'i'.ord, 'r'.ord, 'x'.ord)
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
            percent_open = opener if opener != closer
            percent_close = closer
            percent_depth = 1
            offset = delimiter_offset + 1
            next
          end
        end
      elsif !interpolation_depths.empty? && byte == '{'.ord
        interpolation_depths[-1] += 1
      elsif !interpolation_depths.empty? && byte == '}'.ord
        interpolation_depths[-1] -= 1
        if interpolation_depths.last == 0
          interpolation_depths.pop
          outer_string = outer_strings.pop
          quote = outer_string[:quote]
          triple_quoted = outer_string[:triple_quoted]
        end
      end

      offset += 1
    end

    quote.nil? && percent_close.nil?
  end

  private def heredoc_terminator?(stripped : String, delim : String) : Bool
    return false unless stripped.starts_with?(delim)
    rest = stripped[delim.size..]
    rest.empty? || !(rest[0].alphanumeric? || rest[0] == '_')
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
