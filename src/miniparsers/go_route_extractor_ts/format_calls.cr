# Bounded Go fmt folding. Unknown arguments retain the extractor's existing
# unresolved marker; known arguments must have a supported representation.
module Noir::TreeSitterGoRouteExtractor
  SPRINTF_VERB = /\G%([#+\- 0]*)([0-9]*)(\.[0-9]+)?(?:\[([0-9]+)\])?([vTtbcdoOqxXeEfFgGspU])/
  record FormattedSlot, text : String, numeric : Bool = false

  private def sprint_format(args, source, values, depth) : String?
    previous_number = false
    String.build do |io|
      PathAST.each_named_arg(args) do |arg|
        value = string_expr_text(arg, source, values, depth + 1)
        numeric = value.nil?
        unless value
          if number = static_integer(arg, source)
            value = number.to_s
          elsif PathAST.node_type(PathAST.unwrap_expression(arg)).in?("true", "false")
            value = PathAST.node_text(PathAST.unwrap_expression(arg), source)
          else
            return
          end
        end
        return if io.bytesize.to_i64 + value.bytesize + (numeric && previous_number ? 1 : 0) > MAX_STATIC_STRING_BYTES
        io << ' ' if numeric && previous_number
        io << value
        previous_number = numeric
      end
    end
  end

  private def sprintf_format(args, source, values, depth) : String?
    nodes = [] of LibTreeSitter::TSNode
    PathAST.each_named_arg(args) { |arg| nodes << arg }
    format_node = nodes.shift? || return
    format = string_expr_text(format_node, source, values, depth + 1)
    return unless format && format.bytesize <= MAX_STATIC_STRING_BYTES && format.valid_encoding?
    seen = Hash(String, Int32).new
    slot = 0
    indexed = false
    offset = 0
    String.build do |io|
      while start = format.byte_index('%', offset)
        io << format.byte_slice(offset, start - offset)
        if format.to_slice[start + 1]? == '%'.ord
          io << '%'
          offset = start + 2
          next
        end
        match = SPRINTF_VERB.match_at_byte_index(format, start) || return
        if index = match[4]?
          number = index.to_i? || return
          return unless number > 0
          slot = number - 1
          indexed = true
        end
        node = nodes[slot]? || return
        width = match[2].empty? ? 0 : (match[2].to_i? || return)
        precision = match[3]?.try { |text| text.lchop('.').to_i? || return }
        return if width > 256 || (precision && precision > 256)
        flags = match[1]
        formatted = sprintf_slot(node, match[5], flags, width, precision, source, values, depth, seen) || return
        value = formatted.text
        unless value.includes?(UNREAD_PREFIX)
          if flags.includes?('-')
            value = value.ljust(width)
          else
            value = value.rjust(width, flags.includes?('0') && !formatted.numeric ? '0' : ' ')
          end
        end
        return if io.bytesize.to_i64 + value.bytesize > MAX_STATIC_STRING_BYTES
        io << value
        slot += 1
        offset = match.byte_end(0)
      end
      return unless indexed || slot == nodes.size
      tail = format.byte_slice(offset)
      return if io.bytesize.to_i64 + tail.bytesize > MAX_STATIC_STRING_BYTES
      io << tail
    end
  end

  private def sprintf_slot(node, verb, flags, width, precision, source, values, depth, seen) : FormattedSlot?
    node = PathAST.unwrap_expression(node)
    if text = string_expr_text(node, source, values, depth + 1)
      if verb.in?("x", "X")
        return if flags.includes?('#')
        bytes = precision ? text.to_slice[0, {text.bytesize, precision}.min] : text.to_slice
        return if bytes.size > MAX_STATIC_STRING_BYTES // (flags.includes?(' ') ? 3 : 2)
        hex = bytes.map(&.to_s(16, upcase: verb == "X").rjust(2, '0')).join(flags.includes?(' ') ? " " : "")
        return FormattedSlot.new(hex)
      end
      return unless verb.in?("s", "v", "q")
      return if verb == "q" && flags.includes?('#')
      return unless text.valid_encoding?
      text = text.each_char.first(precision).join if precision
      if verb == "q" || (verb == "v" && flags.includes?('#'))
        text = quote_go_ascii(text) || return
      end
      return FormattedSlot.new(text)
    end
    if number = static_integer(node, source)
      if verb == "c"
        return if precision
        char = number < 0 || number > 0x10ffff || (0xd800..0xdfff).includes?(number) ? '\ufffd' : number.to_i.chr
        return FormattedSlot.new(char.to_s)
      end
      base = case verb
             when "v", "d" then 10
             when "x", "X" then 16
             when "b"      then 2
             when "o", "O" then 8
             else               return
             end
      flags = flags.delete('+').delete('#') if verb == "v"
      return FormattedSlot.new("", true) if number == 0 && precision == 0
      sign = number < 0 ? "-" : (flags.includes?('+') ? "+" : (flags.includes?(' ') ? " " : ""))
      digits = number.abs.to_s(base, upcase: verb == "X")
      digits = digits.rjust(precision, '0') if precision
      if precision.nil? && flags.includes?('0') && !flags.includes?('-')
        digits = digits.rjust({width - sign.size, 0}.max, '0')
      end
      digits = "0#{digits}" if verb == "O" && flags.includes?('#') && !digits.starts_with?('0')
      prefix = if verb == "O"
                 "0o"
               elsif flags.includes?('#')
                 case verb
                 when "x" then "0x"
                 when "X" then "0X"
                 when "b" then "0b"
                 when "o" then digits.starts_with?('0') ? "" : "0"
                 else          ""
                 end
               else
                 ""
               end
      return FormattedSlot.new(sign + prefix + digits, true)
    end
    case PathAST.node_type(node)
    when "true", "false"
      return FormattedSlot.new(PathAST.node_text(node, source)) if verb.in?("t", "v") && precision.nil?
      return
    when "int_literal", "float_literal", "imaginary_literal", "rune_literal", "nil", "unary_expression"
      return
    end
    name = safe_placeholder(placeholder_name(node, source))
    n = seen[name]?
    seen[name] = (n || 0) + 1
    FormattedSlot.new("{#{n ? "#{name}#{n + 1}" : name}}#{UNREAD_PREFIX}")
  end

  # ASCII quoting avoids substituting JSON or Crystal's different escape
  # spellings for Go's representation of controls and non-ASCII runes.
  private def quote_go_ascii(text) : String?
    return unless text.ascii_only?
    return if text.bytesize > (MAX_STATIC_STRING_BYTES - 2) // 4
    String.build do |io|
      io << '"'
      text.each_byte do |byte|
        case byte
        when  7 then io << "\\a"
        when  8 then io << "\\b"
        when  9 then io << "\\t"
        when 10 then io << "\\n"
        when 11 then io << "\\v"
        when 12 then io << "\\f"
        when 13 then io << "\\r"
        when 34 then io << "\\\""
        when 92 then io << "\\\\"
        else
          if byte < 32 || byte == 127
            io << "\\x" << byte.to_s(16).rjust(2, '0')
          else
            io.write_byte(byte)
          end
        end
      end
      io << '"'
    end
  end
end
