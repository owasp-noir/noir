require "../utils/top_level_split"
require "../utils/line_comment"
require "./python_literal_table"

# Python names bound around one statement, read as text: the `def` or
# `class` scope it sits in, the `for` loop or function body it runs
# directly in, and the calls a module makes to a function with the
# arguments each passes. Everything returns nil unless the reading is
# certain.
module Noir::PythonCallBindings
  DEF_RE           = /\A\s*(?:async\s+)?def\s/
  FOR_RE           = /\A\s*for\s/
  SCOPE_RE         = /\A\s*(?:(?:async\s+)?def|class)\s/
  STRING_PREFIX_RE = /\A(?:[rRuUfFbB]|[rR][fF]|[fF][rR]|[rR][bB]|[bB][rR])\z/
  LEAVES_RE        = /\A\s*(?:break|continue|return|raise|yield)\b/
  # A statement that can leave a loop, also after an inline `if x:` / `;`.
  EXITS_RE = /(?:\A\s*|[:;]\s*)(?:break|continue|return|raise|yield)\b/
  NAME_RE  = /\A[A-Za-z_]\w*\z/

  # A line naming a function: its `def`, or one call of it (`callee` as
  # written there, maybe dotted) made in `scope` (nil: module level).
  record Site, index : Int32, callee : String, definition : Bool, scope : Int32?

  # Line of the `def` / `class` whose body holds `lines[index]`, nil at
  # module level.
  def self.enclosing_scope(lines : Array(String), index : Int32, docstrings : Array(Bool)) : Int32?
    limit = indent(lines[index])
    (index - 1).downto(0) do |j|
      return if limit == 0
      line = lines[j]
      next if line.blank? || line.lstrip.starts_with?('#') || docstrings[j]?
      next unless (level = indent(line)) < limit
      return j if line.matches?(SCOPE_RE)
      limit = level
    end
  end

  # Lines of `scope` (nil: module level) that bind `name`.
  def self.bindings(lines : Array(String), name : String, scope : Int32?, docstrings : Array(Bool)) : Array(Int32)
    binds = binding_regex([name])
    (0...lines.size).select do |i|
      lines[i].includes?(name) && !docstrings[i]? && code(lines[i]).matches?(binds) && enclosing_scope(lines, i, docstrings) == scope
    end
  end

  # Whether another module mutates a module-level table through an imported
  # module attribute or a subscripted name, e.g. `main_app.ROUTES["/x"] = ...`.
  def self.attribute_rebinding?(lines : Array(String), name : String) : Bool
    escaped_name = Regex.escape(name)
    attribute = /\b(?:[A-Za-z_]\w*\.)+#{escaped_name}\s*(?:[-+*\/%@&|^]|\/\/|\*\*|>>|<<)?=(?!=)/
    subscript = /\b(?:[A-Za-z_]\w*\.)*#{escaped_name}(?:\s*\[[^\]]*\])+\s*(?:[-+*\/%@&|^]|\/\/|\*\*|>>|<<)?=(?!=)/
    quote = 0_u8
    triple = false
    lines.each do |line|
      text, quote, triple = code_without_strings(line, quote, triple)
      return true if text.matches?(attribute) || text.matches?(subscript)
    end
    false
  end

  # A statement that (re)binds one of `names`.
  def self.binding_regex(names : Array(String)) : Regex
    alt = names.map { |name| Regex.escape(name) }.join('|')
    /\A\s*(?:(?:[\w.\[\]*]+\s*,\s*)*\*?(?:#{alt})\s*(?:,[^=]*|:[^=]*)?(?:[-+*\/%@&|^]|\/\/|\*\*|>>|<<)?=(?!=)|(?:async\s+)?(?:def|class)\s+(?:#{alt})\b|(?:global|nonlocal|del)\b.*\b(?:#{alt})\b|(?:from\s+\S+\s+)?import\b.*\b(?:#{alt})\b)|\bfor\b[^:]*\b(?:#{alt})\b[^:]*\bin\b|\bas\s+(?:#{alt})\b|\b(?:#{alt})\s*:=/
  end

  def self.rebinds?(lines : Array(String), from : Int32, to : Int32, names : Array(String)) : Bool
    binds = binding_regex(names)
    (from...to).any? { |i| code(lines[i]).matches?(binds) }
  end

  # `{header, header line, last header line}` of the `def` / `for`
  # (`opener`) whose body runs the statement at `index`, reached without a
  # statement that can leave the block first.
  def self.direct_block(lines : Array(String), index : Int32, opener : Regex) : Tuple(String, Int32, Int32)?
    level = indent(lines[index])
    return if level == 0
    header_index = (index - 1).downto(0).find { |j| indent(lines[j]) < level && lines[j].matches?(opener) } || return
    header, header_end = Noir::PythonLiteralTable.literal_span(lines, header_index) || return
    return unless header_end < index
    ((header_end + 1)...index).each do |i|
      next if lines[i].blank? || lines[i].lstrip.starts_with?('#')
      return if indent(lines[i]) < level || lines[i].matches?(LEAVES_RE)
    end
    {header, header_index, header_end}
  end

  # Whether the body of the block opened at `header_index` (header ending
  # at `header_end`) holds, anywhere outside a nested `def` / `class`, a
  # statement that can leave it, so it may not run once per item.
  def self.body_exits?(lines : Array(String), header_index : Int32, header_end : Int32) : Bool
    level = indent(lines[header_index])
    nested : Int32? = nil
    ((header_end + 1)...lines.size).each do |i|
      line = lines[i]
      next if line.blank? || line.lstrip.starts_with?('#')
      depth = indent(line)
      break if depth <= level
      next if (scope = nested) && depth > scope
      nested = line.matches?(SCOPE_RE) ? depth : nil
      return true if nested.nil? && code(line).matches?(EXITS_RE)
    end
    false
  end

  # The targets, one row per item and the header line of the literal-table
  # `for` loop the statement at `index` sits directly in, when nothing
  # rebinds a target before it and nothing in the body can leave the loop.
  # `lookup` reads a module-level table name.
  def self.loop_rows(lines : Array(String), index : Int32, &lookup : String -> String?) : Tuple(Array(String), Array(Hash(String, String)), Int32)?
    header, header_index, header_end = direct_block(lines, index, FOR_RE) || return
    return if body_exits?(lines, header_index, header_end)
    m = header.match(/\Afor\s+(.+?)\s+in\s+(.+?)\s*:\z/m) || return
    targets = m[1].strip.lchop('(').rchop(')').split(',').map(&.strip).reject(&.empty?)
    return unless targets.all?(&.matches?(NAME_RE)) && targets.uniq.size == targets.size
    return if rebinds?(lines, header_end + 1, index, targets)
    rows = Noir::PythonLiteralTable.rows(targets, m[2]) { |name| lookup.call(name) } || return
    {targets, rows, header_index}
  end

  # The `def` and calls of the function `name` in a module. Nil when a line
  # names it any other way: not exactly one call, or an import under
  # another name.
  def self.call_sites(lines : Array(String), name : String, docstrings : Array(Bool)) : Array(Site)?
    word = /\b#{Regex.escape(name)}\b/
    call_re = /(?<![\w.])((?:[A-Za-z_]\w*\.)*#{Regex.escape(name)})\s*\(/
    def_re = /\A\s*(?:async\s+)?def\s+#{Regex.escape(name)}\s*\(/
    sites = [] of Site
    quote = 0_u8
    triple = false
    lines.each_with_index do |line, i|
      text, quote, triple = code_without_strings(line, quote, triple)
      next unless text.matches?(word)
      if text.matches?(/\A\s*(?:from|import)\s/)
        return if text.matches?(/\b#{Regex.escape(name)}\s+as\b/)
        next
      end
      definition = text.matches?(def_re)
      calls = text.scan(call_re)
      return unless definition || (calls.size == 1 && text.scan(word).size == 1)
      sites << Site.new(i, definition ? name : calls[0][1], definition, enclosing_scope(lines, i, docstrings))
    end
    sites
  end

  # Parameter name -> argument text of the call of `callee` that `text`
  # holds, positional arguments taken by `params` in order. Nil for a
  # `*args` / `**kwargs` argument or a positional one past `params`.
  def self.call_arguments(text : String, callee : String, params : Array(String)) : Hash(String, String)?
    m = text.match(/(?<![\w.])#{Regex.escape(callee)}\s*\(/) || return
    args = Noir::TopLevelSplit.split(text[m.end..], ')', Noir::TopLevelSplit::Rules::PYTHON)[0]
    values = Hash(String, String).new
    Noir::TopLevelSplit.split(args, ',', Noir::TopLevelSplit::Rules::PYTHON).map(&.strip).reject(&.empty?).each_with_index do |arg, position|
      return if arg.starts_with?('*')
      if keyword = arg.match(/\A([A-Za-z_]\w*)\s*=(?!=)\s*(.+)\z/m)
        values[keyword[1]] = keyword[2].strip
      else
        values[params[position]? || return] = arg
      end
    end
    values
  end

  # `line` without a trailing `#` comment.
  def self.code(line : String) : String
    Noir::LineComment.strip(line, '#')
  end

  # `line` with comments and quoted values removed. Call-site counting must
  # ignore helper names mentioned in defaults, messages, and documentation;
  # otherwise an ordinary string reference invalidates a real call graph.
  private def self.code_without_strings(line : String, quote : UInt8, triple : Bool) : Tuple(String, UInt8, Bool)
    if quote == 0_u8 && !line.includes?('"') && !line.includes?('\'')
      return {code(line), quote, triple}
    end

    bytes = line.to_slice
    builder = String::Builder.new
    copied_to = 0
    i = 0
    escaped = false
    builder << ' ' if quote != 0_u8
    while i < bytes.size
      byte = bytes[i]
      if quote != 0_u8
        if escaped
          escaped = false
        elsif byte == '\\'.ord
          escaped = true
        elsif triple
          if byte == quote && i + 2 < bytes.size && bytes[i + 1] == quote && bytes[i + 2] == quote
            quote = 0_u8
            triple = false
            i += 3
            copied_to = i
            next
          end
        elsif byte == quote
          quote = 0_u8
          i += 1
          copied_to = i
          next
        end
        i += 1
      elsif byte == '#'.ord
        builder.write(bytes[copied_to, i - copied_to])
        return {builder.to_s, quote, triple}
      elsif byte == '"'.ord || byte == '\''.ord
        prefix_start = i
        while prefix_start > copied_to && i - prefix_start < 2 && bytes[prefix_start - 1].unsafe_chr.ascii_letter?
          prefix_start -= 1
        end
        prefix = line.byte_slice(prefix_start, i - prefix_start)
        code_end = !prefix.empty? && prefix.matches?(STRING_PREFIX_RE) ? prefix_start : i
        builder.write(bytes[copied_to, code_end - copied_to])
        builder << ' '
        quote = byte
        triple = i + 2 < bytes.size && bytes[i + 1] == byte && bytes[i + 2] == byte
        i += triple ? 3 : 1
        copied_to = i
      else
        i += 1
      end
    end
    if quote == 0_u8
      builder.write(bytes[copied_to, bytes.size - copied_to])
    end
    continued = escaped
    quote = 0_u8 if !triple && !continued
    {builder.to_s, quote, triple}
  end

  private def self.indent(line : String) : Int32
    line.size - line.lstrip.size
  end
end
