require "./entry_point_syntax"

module Noir::RubyStringLiteral
  extend self
  alias TS = TreeSitter
  alias Node = LibTreeSitter::TSNode

  record Interpolation, start_byte : Int32, end_byte : Int32
  private record Bounds, start_byte : Int32, end_byte : Int32, single : Bool, opener : Char, closer : Char

  # Retain byte ranges, never TSNodes or a second copy of a dynamic literal.
  def interpolations(node : Node) : Array(Interpolation)?
    spans = nil.as(Array(Interpolation)?)
    start = nil.as(Int32?)
    TS.each_named_child(node) do |child|
      next unless TS.ruby_node_type(child) == "interpolation"
      offset = start ||= LibTreeSitter.ts_node_start_byte(node).to_i
      (spans ||= [] of Interpolation) << Interpolation.new(
        LibTreeSitter.ts_node_start_byte(child).to_i - offset,
        LibTreeSitter.ts_node_end_byte(child).to_i - offset)
    end
    spans
  end

  def static_value(node : Node, source : String) : String?
    TS.each_named_child(node) { |child| return if TS.ruby_node_type(child) == "interpolation" }
    decode(TS.node_text(node, source))
  end

  def contents(text : String) : String?
    bounds(text).try { |part| text.byte_slice(part.start_byte, part.end_byte - part.start_byte) }
  end

  # `read` may put a value in place of an interpolated expression.
  def decode(text : String, spans : Array(Interpolation)? = nil, read : Proc(String, String?)? = nil) : String?
    # Ordinary quotes dominate source indexes. Avoid building delimiter state
    # or entering the escape decoder when the literal needs no decoding.
    if spans.nil? && text.bytesize >= 2
      quote = text.byte_at(0)
      if (quote == 39 || quote == 34) && text.byte_at(text.bytesize - 1) == quote && !text.includes?('\\')
        return text.byte_slice(1, text.bytesize - 2)
      end
    end
    part = bounds(text) || return
    body = text.byte_slice(part.start_byte, part.end_byte - part.start_byte)
    return body unless spans || body.includes?('\\')

    span_index = 0
    index = part.start_byte
    decoded = String.build do |io|
      while index < part.end_byte
        span = spans.try(&.[span_index]?)
        if span && span.start_byte == index
          return if span.end_byte > part.end_byte
          code = text.byte_slice(index, span.end_byte - index)
          value = (read.call(code.lchop("\#{").rchop('}').strip) if read && code.starts_with?("\#{")) || placeholder(code) || return
          io << value
          index = span.end_byte
          span_index += 1
        elsif text.byte_at(index) == '\\'.ord
          return if index + 1 >= part.end_byte
          if part.single
            byte = text.byte_at(index + 1)
            # Read only one UTF-8 character, never copy the remaining suffix.
            char = byte < 0x80 ? byte.unsafe_chr : text.byte_slice(index + 1, Math.min(4, part.end_byte - index - 1)).each_char.first
            io << '\\' unless char == '\\' || char == part.opener || char == part.closer
            io << char
            index += 1 + char.bytesize
          else
            index = decode_escape(text, index, part.end_byte, io) || return
          end
        else
          io.write_byte(text.byte_at(index))
          index += 1
        end
      end
    end
    decoded if decoded.valid_encoding?
  end

  # Regex escapes keep their meaning; only actual interpolation nodes change.
  def regex_template(pattern : String, spans : Array(Interpolation)) : String?
    from = 0
    String.build do |io|
      spans.each do |span|
        io << pattern.byte_slice(from, span.start_byte - from)
        io << (placeholder(pattern.byte_slice(span.start_byte, span.end_byte - span.start_byte)) || return)
        from = span.end_byte
      end
      io << pattern.byte_slice(from, pattern.bytesize - from)
    end
  end

  private def placeholder(text : String) : String?
    name = if text.starts_with?("\#{") && text.ends_with?('}')
             text.byte_slice(2, text.bytesize - 3).strip
           elsif text.starts_with?("\#@@")
             text.byte_slice(3)
           elsif text.starts_with?("\#@") || text.starts_with?("\#$")
             text.byte_slice(2)
           else
             return
           end
    "{#{name}}" unless name.empty?
  end

  private def bounds(text : String) : Bounds?
    offset = text.starts_with?(':') ? 1 : 0
    return if text.bytesize <= offset + 1
    opener = text[offset]
    if opener == '\'' || opener == '"'
      return unless text.ends_with?(opener)
      return Bounds.new(offset + 1, text.bytesize - 1, opener == '\'', opener, opener)
    end
    return unless opener == '%'
    modifier = text.byte_at(offset + 1).unsafe_chr
    single = modifier.in?('q', 's')
    offset += modifier.in?('q', 'Q', 's') ? 2 : 1
    return if offset >= text.bytesize
    opener = text[offset]
    return if opener.ascii_alphanumeric? || opener.whitespace?
    closer = case opener
             when '(' then ')'
             when '[' then ']'
             when '{' then '}'
             when '<' then '>'
             else          opener
             end
    return unless text.ends_with?(closer)
    start = offset + opener.bytesize
    finish = text.bytesize - closer.bytesize
    Bounds.new(start, finish, single, opener, closer) if finish >= start
  end

  private def digit(byte : UInt8, base : Int32) : Int32?
    value = case byte
            when 48..57  then byte.to_i - 48
            when 65..70  then byte.to_i - 55
            when 97..102 then byte.to_i - 87
            else              return
            end
    value if value < base
  end

  private def codepoint(text : String) : Int32?
    return if text.empty? || text.bytesize > 6
    value = 0
    text.each_byte do |byte|
      number = digit(byte, 16) || return
      value = value * 16 + number
    end
    value if value <= 0x10ffff && !(0xd800..0xdfff).includes?(value)
  end

  private def decode_escape(text : String, start : Int32, limit : Int32, io : String::Builder) : Int32?
    index = start + 1
    byte = text.byte_at(index)
    index += 1
    case byte
    when 48..55
      value = byte.to_i - 48
      2.times do
        break if index >= limit
        number = digit(text.byte_at(index), 8) || break
        value = value * 8 + number
        index += 1
      end
      io.write_byte((value & 255).to_u8)
    when 'x'.ord
      value = 0
      count = 0
      2.times do
        break if index >= limit
        number = digit(text.byte_at(index), 16) || break
        value = value * 16 + number
        count += 1
        index += 1
      end
      return if count == 0
      io.write_byte(value.to_u8)
    when 'u'.ord
      if index < limit && text.byte_at(index) == '{'.ord
        close = text.byte_index('}'.ord.to_u8, index + 1) || return
        return if close >= limit
        values = text.byte_slice(index + 1, close - index - 1).split
        return if values.empty?
        values.each { |value| io << (codepoint(value) || return).chr }
        index = close + 1
      else
        return if index + 4 > limit
        io << (codepoint(text.byte_slice(index, 4)) || return).chr
        index += 4
      end
    when 10
      # Escaped newlines are continuations in double-quoted strings.
    when 13
      if index < limit && text.byte_at(index) == 10
        index += 1
      else
        io.write_byte(byte)
      end
    when 'a'.ord then io.write_byte(7_u8)
    when 'b'.ord then io.write_byte(8_u8)
    when 'e'.ord then io.write_byte(27_u8)
    when 'f'.ord then io.write_byte(12_u8)
    when 'n'.ord then io.write_byte(10_u8)
    when 'r'.ord then io.write_byte(13_u8)
    when 's'.ord then io.write_byte(32_u8)
    when 't'.ord then io.write_byte(9_u8)
    when 'v'.ord then io.write_byte(11_u8)
    when 'c'.ord, 'C'.ord, 'M'.ord
      # Control/meta escape combinations remain unresolved.
      return
    else
      io.write_byte(byte)
    end
    index
  end
end
