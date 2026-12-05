require "../utils/top_level_split"

# A module-level literal table (`SECTIONS = {"docs": views.docs}`,
# `MOUNTS = [("/a", a_bp)]`, `PAGES = ("a", "b")`) and the `for` loops and
# list comprehensions that walk it, read as text. Everything here returns
# nil unless the value is certain: a table another line could mutate or
# rebind, an element that is not a plain string or (dotted) name, or a
# filter that is not a comparison against literals leaves the loop unread.
module Noir::PythonLiteralTable
  STRING_RE     = /'[^'\\\n]*'|"[^"\\\n]*"/
  ITEM_RE       = /(?:#{STRING_RE}|[A-Za-z_][\w.]*)/
  DICT_ENTRY_RE = /(#{ITEM_RE})\s*:\s*(#{ITEM_RE})/
  PAIR_RE       = /[(\[]\s*(#{ITEM_RE})\s*,\s*(#{ITEM_RE})\s*,?\s*[)\]]/
  DICT_RE       = /\A\{\s*(?:#{DICT_ENTRY_RE}\s*,\s*)*#{DICT_ENTRY_RE}\s*,?\s*\}\z/
  LIST_RE       = /\A[\[(]\s*(?:#{PAIR_RE}\s*,\s*)*#{PAIR_RE}\s*,?\s*[\])]\z/
  ITEMS_RE      = /\A([\[({])\s*((?:#{ITEM_RE}\s*,\s*)*#{ITEM_RE})\s*(,?)\s*([\])}])\z/
  NAME_RE       = /\A[A-Za-z_]\w*\z/
  FILTER_RE     = /\A([A-Za-z_]\w*)\s*(==|!=|not\s+in\b|in\b)\s*(.+)\z/m
  CLOSERS       = {'[' => ']', '(' => ')', '{' => '}'}

  # `[element for targets in iterable if filter]`, one row of bound target
  # texts per element the comprehension yields.
  record Comprehension, element : String, rows : Array(Hash(String, String))

  # The text of a plain `'...'` / `"..."` literal, else nil.
  def self.string_value(token : String) : String?
    token[1...-1] if token.matches?(/\A(?:#{STRING_RE})\z/)
  end

  # The {first, second} element texts of a dict (`dict`) `{k: v, ...}`, or
  # of a list/tuple of 2-item tuples or lists.
  def self.pairs(literal : String, dict : Bool) : Array(Tuple(String, String))?
    literal = literal.strip
    return unless literal.matches?(dict ? DICT_RE : LIST_RE)
    pairs = literal.scan(dict ? DICT_ENTRY_RE : PAIR_RE).map { |m| {m[1], m[2]} }
    # `(("/a", bp))` is one 2-tuple, not a tuple of one pair.
    return if literal.starts_with?('(') && pairs.size == 1 && !literal.matches?(/,\s*\)\z/)
    pairs
  end

  # The element texts of a flat list, tuple or set literal. `("a")` is a
  # parenthesized string, not a tuple.
  def self.items(literal : String) : Array(String)?
    m = literal.strip.match(ITEMS_RE) || return
    return unless CLOSERS[m[1][0]] == m[4][0]
    items = m[2].scan(ITEM_RE).map(&.[0])
    return if m[1] == "(" && items.size == 1 && m[3].empty?
    items
  end

  # Lines `start` onward joined until their (), [] and {} balance, full
  # comment lines dropped, with the index of the last line read.
  def self.literal_span(lines : Array(String), start : Int32) : Tuple(String, Int32)?
    pieces = [] of String
    depth = 0
    (start...lines.size).each do |i|
      line = lines[i]
      unless line.lstrip.starts_with?('#')
        pieces << line.strip
        depth += bracket_delta(line)
      end
      return {pieces.join(' '), i} if depth <= 0
    end
  end

  # The literal the module-level `name` is bound to, when that binding is
  # the only line naming it besides loops reading it (`for k in name:`,
  # `[... for k, v in name.items()]`). The caller still checks other modules.
  def self.module_binding(lines : Array(String), name : String) : String?
    word = /\b#{name}\b/
    binding_re = /\A#{name}[ \t]*(?::[^=]*)?=[ \t]*(?=[\[({])/
    source_re = /\bin\s+#{name}(?:\.items\(\))?(?![\w.\[(])/
    binding = nil
    lines.each_with_index do |line, idx|
      next if !line.matches?(word) || line.lstrip.starts_with?('#')
      if line.matches?(binding_re) && binding.nil?
        binding = idx
      elsif !line.matches?(/\bfor\b/) || line.gsub(source_re, "").matches?(word)
        return
      end
    end
    text, _ = literal_span(lines, binding || return) || return
    text.sub(binding_re, "")
  end

  # One row of bound texts per item `for targets in iterable` visits: a
  # literal, or a table name `lookup` turns into one. Two targets unpack
  # pairs (`d.items()` or a list of pairs); one target walks keys or items.
  def self.rows(targets : Array(String), iterable : String, &lookup : String -> String?) : Array(Hash(String, String))?
    table = iterable.strip
    dict = table.ends_with?(".items()")
    table = table.rchop(".items()").rstrip if dict
    table = lookup.call(table) || return if table.matches?(NAME_RE)
    case targets.size
    when 2
      pairs = pairs(table, dict) || return
      return if dict && pairs.uniq(&.[0]).size != pairs.size
      pairs.map { |pair| {targets[0] => pair[0], targets[1] => pair[1]} }
    when 1
      return if dict
      keys = table.strip.starts_with?('{') ? pairs(table, true).try(&.map(&.[0])) : nil
      keys ||= items(table) || return
      return if keys.uniq.size != keys.size
      keys.map { |key| {targets[0] => key} }
    end
  end

  # `text` read as one list comprehension with a single `for` clause and at
  # most one literal-comparison filter.
  def self.comprehension(text : String, &lookup : String -> String?) : Comprehension?
    text = text.strip
    return unless text.starts_with?('[') && text.ends_with?(']')
    inner = " #{text[1...-1].gsub(/[\t\n]/, ' ')} "
    # `[a] + [b]` closes the first bracket early.
    return unless "])}".each_char.all? { |close| top_level(inner, close).size == 1 }
    return unless [" async ", " lambda ", " yield ", " await ", " else ", ":="].all? { |word| top_level(inner, word).size == 1 }
    element, clause = top_level(inner, " for ").tap { |parts| return unless parts.size == 2 }
    return if top_level(element, " if ").size > 1
    targets, _, rest = clause.partition(" in ")
    return if rest.empty?
    targets = target_names(targets) || return
    parts = top_level(" #{rest}", " if ")
    return if parts.size > 2
    rows = rows(targets, parts[0]) { |name| lookup.call(name) } || return
    if condition = parts[1]?
      rows = rows.select { |row| keep?(condition, row).tap { |keep| return if keep.nil? } }
    end
    Comprehension.new(element.strip, rows)
  end

  # `expression` with the row's targets bound: an f-string field naming a
  # string target reads its value, and a bare target that is a whole
  # argument of the outer call (`view`, `name=slug`) becomes its text. Nil
  # when a target is used any other way or an f-string keeps a field it
  # cannot fill.
  def self.bind(expression : String, row : Hash(String, String)) : String?
    chars = expression.chars
    buffer = IO::Memory.new
    depth = 0
    i = 0
    while i < chars.size
      ch = chars[i]
      if ch.ascii_letter? || ch == '_'
        j = i
        while j < chars.size && (chars[j].ascii_alphanumeric? || chars[j] == '_')
          j += 1
        end
        word = chars[i...j].join
        if word.matches?(/\A[rRuUbBfF]{1,2}\z/) && (chars[j]? == '\'' || chars[j]? == '"')
          i = bind_string(chars, j, word, row, buffer) || return
          next
        end
        if row.has_key?(word) && !buffer.to_s.rstrip.ends_with?('.')
          return unless depth == 1
          word = bound_argument(chars, j, word, row, buffer.to_s) || return
        end
        buffer << word
        i = j
      elsif ch == '\'' || ch == '"'
        i = bind_string(chars, i, "", row, buffer) || return
      else
        depth += 1 if CLOSERS.has_key?(ch)
        depth -= 1 if CLOSERS.values.includes?(ch)
        buffer << ch
        i += 1
      end
    end
    buffer.to_s
  end

  # The text a target standing as a whole argument binds to.
  private def self.bound_argument(chars : Array(Char), after : Int32, word : String,
                                  row : Hash(String, String), before : String) : String?
    rest = chars[after..].join.lstrip
    return word if rest.matches?(/\A=(?!=)/) # a keyword's name
    before = before.rstrip
    return unless rest.starts_with?(',') || rest.starts_with?(')')
    return unless before.ends_with?('(') || before.ends_with?(',') || before.matches?(/[^=!<>]=\z/)
    row[word]
  end

  # Copies the literal whose quote is at `start` (prefix `prefix` already
  # read) to `buffer`, filling f-string fields; the index after it.
  private def self.bind_string(chars : Array(Char), start : Int32, prefix : String,
                               row : Hash(String, String), buffer : IO) : Int32?
    quote = chars[start]
    return if chars[start + 1]? == quote && chars[start + 2]? == quote
    close = start + 1
    raw = prefix.downcase.includes?('r')
    while close < chars.size && chars[close] != quote
      return if chars[close] == '\n'
      close += 1 if chars[close] == '\\' && !raw
      close += 1
    end
    return if close >= chars.size
    body = chars[(start + 1)...close].join
    if prefix.downcase.includes?('f')
      body = body.gsub(/\{\{|\}\}|\{([^{}]*)\}/) do |field, m|
        next field[0].to_s if m[1]?.nil?
        value = row[m[1].strip]?.try { |text| string_value(text) }
        return if value.nil? || value.includes?(quote) || value.includes?('{')
        value
      end
      prefix = prefix.delete("fF")
    end
    buffer << prefix << quote << body << quote
    close + 1
  end

  # `a`, `a, b`, `(a, b)` as distinct names.
  private def self.target_names(text : String) : Array(String)?
    text = text.strip
    text = text[1...-1] if text.starts_with?('(') && text.ends_with?(')')
    names = text.split(',').map(&.strip)
    names if names.all?(&.matches?(NAME_RE)) && names.uniq.size == names.size
  end

  # Whether `row` passes `condition`: `t == "x"`, `t != "x"`, `t in (...)`,
  # `t not in [...]` with a real tuple, list or set of string literals.
  private def self.keep?(condition : String, row : Hash(String, String)) : Bool?
    m = condition.strip.match(FILTER_RE) || return
    value = row[m[1]]?.try { |text| string_value(text) } || return
    op = m[2].gsub(/\s+/, " ")
    if op == "==" || op == "!="
      other = string_value(m[3].strip) || return
      return (value == other) == (op == "==")
    end
    members = items(m[3]) || return
    return unless members.all? { |item| string_value(item) }
    members.map { |item| string_value(item) }.includes?(value) == (op == "in")
  end

  private def self.top_level(text : String, separator : Char | String) : Array(String)
    Noir::TopLevelSplit.split(text, separator, Noir::TopLevelSplit::Rules::PYTHON)
  end

  # Net count of brackets opened on `line` outside quoted runs.
  private def self.bracket_delta(line : String) : Int32
    depth = 0
    quote : Char? = nil
    escaped = false
    line.each_char do |ch|
      if quote
        if escaped
          escaped = false
        elsif ch == '\\'
          escaped = true
        elsif ch == quote
          quote = nil
        end
      elsif ch == '\'' || ch == '"'
        quote = ch
      elsif CLOSERS.has_key?(ch)
        depth += 1
      elsif CLOSERS.values.includes?(ch)
        depth -= 1
      end
    end
    depth
  end
end
