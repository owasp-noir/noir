require "../ext/tree_sitter/tree_sitter"

module Noir::JavaStringLiteral
  extend self

  # Resolve Java string expressions in source order. Each extractor supplies
  # its own lookup rules for identifiers, imports and framework constants.
  def resolve(node : LibTreeSitter::TSNode, source : String, & : String -> String?) : String?
    # Keep unvisited right operands on a stack so long chains need only
    # one output buffer and no recursive calls.
    pending = nil
    buffer = nil
    right_operand = false
    loop do
      value = case TreeSitter.java_node_type(node)
              when "string_literal"
                decode(node, source)
              when "identifier", "field_access", "scoped_identifier"
                yield TreeSitter.node_text(node, source)
              when "decimal_integer_literal", "true", "false", "character_literal"
                # Only render a primitive next to a string. For example,
                # "v" + 2 is a string, but "v" + (1 + 2) needs arithmetic.
                return unless right_operand || (pending && TreeSitter.node_type?(pending.last, "string_literal"))
                if TreeSitter.node_type?(node, "character_literal")
                  decode(node, source)
                else
                  TreeSitter.node_text(node, source).delete('_').rchop('L').rchop('l')
                end
              when "parenthesized_expression"
                node = TreeSitter.first_named_arg(node) || return
                next
              when "binary_expression"
                operator = TreeSitter.field(node, "operator") || return
                return unless TreeSitter.node_type?(operator, "+")
                right = TreeSitter.field(node, "right") || return
                node = TreeSitter.field(node, "left") || return
                pending ||= [] of LibTreeSitter::TSNode
                return if pending.size >= TreeSitter::MAX_AST_DEPTH
                pending << right
                right_operand = false
                next
              end
      return unless value
      return value unless pending
      buffer ||= String::Builder.new
      buffer << value
      node = pending.pop? || return buffer.to_s
      right_operand = true
    end
  end

  def decode(node : LibTreeSitter::TSNode, source : String) : String
    start = LibTreeSitter.ts_node_start_byte(node).to_i
    size = LibTreeSitter.ts_node_end_byte(node).to_i - start
    return "" if size < 2
    block = size >= 6 && source.byte_at(start + 1) === '"' && source.byte_at(start + 2) === '"'
    width = block ? 3 : 1
    text = source.byte_slice(start + width, size - 2 * width)
    return text unless block || text.includes?('\\')
    text = translate_unicode(text)
    text = text_block(text) if block
    unescape(text)
  end

  private def text_block(text : String) : String
    text = text.gsub(/\r\n?/, "\n") if text.includes?('\r')
    # Strip incidental indentation (JLS 3.10.6). The last line counts
    # even when it contains only whitespace before the closing delimiter.
    lines = text.partition('\n')[2].split('\n')
    indent = nil
    lines.map_with_index! do |line, index|
      trimmed = line.rstrip { |char| java_whitespace?(char) }
      unless trimmed.empty? && index < lines.size - 1
        width = line.size - line.lstrip { |char| java_whitespace?(char) }.size
        indent = Math.min(indent || width, width)
      end
      trimmed
    end
    lines.join('\n') { |line| line.empty? ? "" : line[(indent || 0)..] }
  end

  # Character.isWhitespace excludes nonbreaking spaces and includes
  # the ASCII file, group, record and unit separators.
  private def java_whitespace?(char : Char) : Bool
    case char
    when '\u00a0', '\u2007', '\u202f', '\u0085' then false
    when '\u001c'..'\u001f'                     then true
    else                                             char.whitespace?
    end
  end

  # Unicode escapes are translated before ordinary literal escapes (JLS 3.3).
  private def translate_unicode(text : String) : String
    return text unless text.includes?("\\u")

    # Match escaped backslashes first, then UTF-16 pairs and single units.
    # Keep unpaired surrogates in source form to avoid invalid UTF-8.
    text.gsub(/\\\\|\\u+([dD][89aAbB][0-9a-fA-F]{2})\\u+([dD][c-fC-F][0-9a-fA-F]{2})|\\u+([0-9a-fA-F]{4})/) do |raw, match|
      if high = match[1]?
        code = 0x10000 + ((high.to_i(16) - 0xd800) << 10) + match[2].to_i(16) - 0xdc00
        code.chr.to_s
      elsif unit = match[3]?
        code = unit.to_i(16)
        (0xd800..0xdfff).includes?(code) ? raw : code.chr.to_s
      else
        raw
      end
    end
  end

  private def unescape(text : String) : String
    return text unless text.includes?('\\')

    bytes = text.to_slice
    String.build(text.bytesize) do |io|
      offset = 0
      while slash = text.byte_index('\\', offset)
        break if slash + 1 == bytes.size
        io.write(bytes[offset...slash])
        code = bytes[slash + 1]
        offset = slash + 2
        case code
        when 'n'             then io << '\n'
        when 'r'             then io << '\r'
        when 't'             then io << '\t'
        when '\\', '"', '\'' then io.write_byte(code)
        when 'b'             then io << '\b'
        when 'f'             then io << '\f'
        when 's'             then io << ' '
        when '0'.ord..'7'.ord
          value = code.to_i - '0'.ord
          (value <= 3 ? 2 : 1).times do
            break if offset == bytes.size
            break unless '0'.ord <= bytes[offset] <= '7'.ord
            value = value * 8 + bytes[offset] - '0'.ord
            offset += 1
          end
          io << value.chr
        when '\n' # Text block line continuation
        else
          io.write_byte('\\'.ord.to_u8)
          io.write_byte(code)
        end
      end
      io.write(bytes[offset..])
    end
  end
end
