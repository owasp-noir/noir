require "../utils/line_comment"
require "../models/endpoint"
require "./callee_extractor_base"

module Noir::CrystalCalleeExtractor
  extend self
  include Noir::CalleeExtractorBase

  RESERVED = Set{
    "abstract", "alias", "annotation", "as", "asm", "begin",
    "break", "case", "class", "def", "do", "else", "elsif",
    "end", "ensure", "enum", "extend", "false", "for", "fun",
    "if", "in", "include", "lib", "macro", "module", "next",
    "nil", "of", "out", "private", "protected", "require",
    "rescue", "return", "self", "struct", "super", "then",
    "true", "type", "union", "unless", "until", "when", "while",
    "with", "yield",
  }

  RECEIVER_CALL_REGEX = /((?:@{1,2})?[A-Za-z_]\w*(?:::[A-Za-z_]\w*)*(?:\.[A-Za-z_]\w*[!?=]?)+)\s*(?:\(|\b|$)/
  BARE_CALL_REGEX     = /(?<![.\w:])([a-z_]\w*[!?=]?)(?:\s*\(|(?=\s+(?:[:'"]|@{1,2}[A-Za-z_]|[A-Za-z_]\w*[!?=]?)))/
  HEREDOC_OPEN        = /(?<!['"])<<-['"]?([A-Za-z_]\w*)/

  # Crystal heredocs contain literal data. Mask their bodies before the
  # line-based route, parameter, or CLI scans, preserving source line numbers.
  def mask_heredoc_bodies(lines : Array(String)) : Array(String)
    return lines unless lines.any?(&.includes?("<<-"))

    pending = [] of String
    lines.map do |line|
      if pending.empty?
        if line.includes?("<<-")
          strip_comment(line).scan(HEREDOC_OPEN) do |match|
            next unless code_position?(line, match.begin(0))

            pending << match[1]
          end
        end
        line
      elsif heredoc_terminator?(line.lstrip, pending.first)
        pending.shift
        line
      else
        ""
      end
    end
  end

  # True when a byte offset is executable code, including a Crystal string
  # interpolation, rather than literal string or percent-string content.
  def code_position?(content : String, byte_offset : Int32) : Bool
    quote = nil.as(UInt8?)
    triple_quoted = false
    escaped = false
    percent_open = nil.as(UInt8?)
    percent_close = nil.as(UInt8?)
    percent_depth = 0
    percent_escaped = false
    interpolation_depths = [] of Int32
    outer_strings = [] of NamedTuple(quote: UInt8, triple_quoted: Bool)
    offset = 0

    while offset < byte_offset
      byte = content.byte_at(offset)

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
          quote = nil
        end
      elsif byte == '"'.ord && content.byte_slice(offset, 3) == "\"\"\""
        quote = byte
        triple_quoted = true
        offset += 3
        next
      elsif byte == '"'.ord || byte == '\''.ord
        quote = byte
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
                   else                       nil
                   end
          if closer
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

  def callees_for_body(body : String, file_path : String, start_line : Int32) : Array(Entry)
    entries = [] of Entry

    body.lines.each_with_index do |line, index|
      scan_line(strip_comment(line), file_path, start_line + index, entries)
    end

    entries.uniq
  end

  private def scan_line(line : String, file_path : String, line_number : Int32, entries : Array(Entry))
    line.scan(RECEIVER_CALL_REGEX) do |match|
      next unless code_position?(line, match.begin(0))

      name = match[1]
      next if skip_callee?(name)

      entries << {name, file_path, line_number}
    end

    line.scan(BARE_CALL_REGEX) do |match|
      next unless code_position?(line, match.begin(0))

      name = match[1]
      next if skip_callee?(name)

      entries << {name, file_path, line_number}
    end
  end

  private def skip_callee?(name : String) : Bool
    return true if name.empty?

    last = name.split('.').last
    RESERVED.includes?(last)
  end

  def strip_comment(line : String) : String
    Noir::LineComment.strip(line, '#')
  end
end
