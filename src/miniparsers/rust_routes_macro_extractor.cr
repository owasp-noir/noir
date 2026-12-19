require "../utils/top_level_split"

# Route tables declared through a project-local `#[routes::routes(...)]`
# attribute (Meilisearch's actix-web DSL):
#
#   #[routes::routes(routes(
#       "" => [get(list), post(create)],
#       "/{uid}/documents" => sub(documents::DocumentsApi),
#   ))]
#   pub struct IndexesApi;
#
# A `"path" => verb(handler)` entry is a route; `"path" => sub(Type)` mounts
# the table declared on `Type` under `path`. No file I/O: `extract` takes
# source text, the analyzer resolves `sub` across files.
module Noir::RustRoutesMacro
  # `generated`: the handler is `mod::fn` where `mod` is a module a
  # `macro_rules!` transcriber declares (`pub mod $attr`) for this very record.
  record Entry, path : String, verb : String?, handler : String?, sub : String?, line : Int32, generated : Bool = false
  record Table, owner : String, entries : Array(Entry)
  private record MacroDefinition, start : Int32, name : String, length : Int32

  ATTR_RE        = /#\[\s*(?:\w+::)*routes\s*::\s*routes\s*\(/
  ROUTES_RE      = /(?<![\w])routes\s*\(/
  OWNER_RE       = /\G\s*\]\s*(?:#\[[^\]]*\]\s*)*(?:pub(?:\([^)]*\))?\s+)?struct\s+(\w+)/
  MAX_ATTR       =  20_000
  MAX_INVOCATION = 500_000
  VERBS          = %w[get post put patch delete head options]
  RULES          = Noir::TopLevelSplit::Rules.new(quotes: "\"")
  ENTRY_ARROW_RE = /\A=>\s*(.+)\z/m
  RUST_ESCAPE_RE = /\\(n|r|t|0|\\|"|'|x[0-9a-fA-F]{2}|u\{[0-9a-fA-F_]+\}|\r?\n\s*)/
  CALL_RE        = /\A(\w+)\s*\(\s*([\w:]+)\s*\)\z/
  MACRO_RE       = /macro_rules!\s+(\w+)/
  MOD_VAR_RE     = /\bmod\s+\$(\w+)/
  KEY_VAR_RE     = /(\w+)\s*:\s*\$(\w+)\s*:\s*\w+/

  def self.extract(source : String) : Array(Table)
    tables = [] of Table
    code = rust_code_view(source)
    macro_definitions = code.scan(MACRO_RE).map do |m|
      MacroDefinition.new(m.begin(0), m[1], m[0].size)
    end
    pos = 0
    while m = ATTR_RE.match(code, pos)
      attr_open = m.end(0) - 1
      # `MAX_ATTR` bounds the cost of character indexing on non-ASCII attributes.
      tail = source[attr_open, MAX_ATTR]
      close_rel = matching_paren(tail, 0)
      attr_close = attr_open + (close_rel || 1)
      pos = attr_close
      next unless close_rel
      args = tail[1...close_rel]
      r = ROUTES_RE.match(args) || next
      r_open = (r.end(0) - 1)
      r_close = matching_paren(args, r_open) || next
      owner = OWNER_RE.match(code, attr_close + 1).try(&.[1]) || next
      base_line = source[0, attr_open + 1 + r_open + 1].count('\n') + 1
      body = args[(r_open + 1)...r_close]
      entries = [] of Entry
      split_route_spans(body).each do |part, off|
        line = base_line + body[0, off.clamp(0, body.size)].count('\n')
        text = strip_comments(part).strip
        if text.starts_with?("$(")
          expand_repetition(text, source, code, macro_definitions, attr_open, line, entries)
        else
          parse_entry(text, line, entries)
        end
      end
      tables << Table.new(owner, entries)
    end
    tables
  end

  # What an arm of the enclosing `macro_rules!` accepts: records
  # `{key: $var:frag, ..}` (one, or a `$( {..} SEP )SEP*` repetition).
  private record Shape, keys : Array(String), vars : Array(String), repeat : Bool, inner_sep : Bool, outer_sep : Bool

  # A `$( $route => [get($attr::get), ...] ),*` repetition inside a table
  # declared in a `macro_rules! NAME`: the arm whose transcriber holds the
  # table says which `NAME!({key: value, ..}, ..)` invocations feed it and
  # which `$var` each record key binds; every matching record fills the
  # template. Not a macro expander: only brace records of the enclosing
  # macro's own invocations; an arm shaped otherwise expands nothing.
  # Matcher fragments are read as text, and only `{}` record delimiters are recognized.
  private def self.expand_repetition(text : String, source : String, code : String,
                                     macro_definitions : Array(MacroDefinition), attr_open : Int32,
                                     line : Int32, entries : Array(Entry))
    template = text[2...-1]? || return
    definition = macro_definition_before(macro_definitions, attr_open) || return
    start = definition.start
    macro_text = source[start, MAX_INVOCATION]
    arm = enclosing_arm(macro_text, definition.length, attr_open - start) || return
    shape = arm_shape(arm) || return
    macro_code = code[start, MAX_INVOCATION]
    mod_vars = macro_code.scan(MOD_VAR_RE).map(&.[1])
    pos = 0
    inv = Regex.new("(?<![\\w])#{Regex.escape(definition.name)}!\\s*\\(")
    while im = inv.match(code, pos)
      open = im.end(0) - 1
      pos = open + 1
      itail = source[open, MAX_INVOCATION]
      close = matching_paren(itail, 0) || next
      args = itail[1...close]
      next unless shape_accepts?(shape, args, args.rstrip.ends_with?(','))
      split_route_spans(args).each do |rec, _|
        rec = rec.strip
        next if rec.empty?
        values = parse_record(rec, shape.keys) || next
        vars = {} of String => String
        shape.vars.each_with_index { |var, i| vars[var] = values[i] }
        filled = template.gsub(/\$(\w+)/) { |_, md| vars[md[1]]? || md[0] }
        parse_entry(filled.strip, line, entries, mod_vars.compact_map { |v| vars[v]? }.to_set)
      end
    end
  end

  private def self.macro_definition_before(definitions : Array(MacroDefinition), offset : Int32) : MacroDefinition?
    low = 0
    high = definitions.size
    while low < high
      middle = (low + high) // 2
      if definitions[middle].start <= offset
        low = middle + 1
      else
        high = middle
      end
    end
    low > 0 ? definitions[low - 1] : nil
  end

  # The matcher text of the arm of the macro (its text starts at
  # `macro_rules! NAME`; `from` is past the name) whose transcriber contains
  # char offset `at`.
  private def self.enclosing_arm(macro_text : String, from : Int32, at : Int32) : String?
    chars = macro_text.chars
    body_open = (from...chars.size).find { |k| chars[k] == '{' } || return
    body_close = matching_delim(chars, body_open, '{', '}') || return
    i = body_open + 1
    while i < body_close
      while i < body_close && (chars[i].whitespace? || chars[i] == ';')
        i += 1
      end
      break if i >= body_close
      m_open = i
      m_close = matching_delim(chars, m_open, chars[m_open], closer(chars[m_open])) || return
      j = m_close + 1
      while j < body_close && chars[j].whitespace?
        j += 1
      end
      return unless chars[j]? == '=' && chars[j + 1]? == '>'
      j += 2
      while j < body_close && chars[j].whitespace?
        j += 1
      end
      t_close = matching_delim(chars, j, chars[j], closer(chars[j])) || return
      return chars[(m_open + 1)...m_close].join if at > j && at < t_close
      i = t_close + 1
    end
    nil
  end

  private def self.closer(open : Char) : Char
    open == '(' ? ')' : (open == '[' ? ']' : '}')
  end

  private def self.arm_shape(matcher : String) : Shape?
    if rep = matcher.index("$(")
      r_close = matching_paren(matcher, rep + 1) || return
      group = matcher[(rep + 2)...r_close]
      rb_open = group.index('{') || return
      rb_close = matching_delim(group.chars, rb_open, '{', '}') || return
      pairs = group[rb_open..rb_close].scan(KEY_VAR_RE)
      return if pairs.empty?
      outer = matcher[(r_close + 1)..].gsub(/[*+?]/, "").strip
      Shape.new(pairs.map(&.[1]), pairs.map(&.[2]), true, group[(rb_close + 1)..].strip == ",", outer == ",")
    else
      pairs = matcher.scan(KEY_VAR_RE)
      return if pairs.empty?
      Shape.new(pairs.map(&.[1]), pairs.map(&.[2]), false, false, false)
    end
  end

  # Whether an invocation's argument list is one the arm matches: a
  # trailing comma exactly where its separators ask for one.
  private def self.shape_accepts?(shape : Shape, args : String, trailing : Bool) : Bool
    return !trailing && !args.blank? unless shape.repeat
    return true if args.blank?
    shape.inner_sep ? trailing : !trailing
  end

  # `{k1: v1, k2: v2}` read by the arm's key order: a value runs to the
  # depth-0 comma that is followed by the next key, so generics, `->` and
  # `<` in a value need no angle counting. Nil when the keys differ.
  private def self.parse_record(rec : String, keys : Array(String)) : Array(String)?
    return unless rec.starts_with?('{') && rec.ends_with?('}')
    chars = rec[1...-1].chars
    i = 0
    values = [] of String
    keys.each_with_index do |key, ki|
      while i < chars.size && chars[i].whitespace?
        i += 1
      end
      return unless chars[i, key.size]? == key.chars
      i += key.size
      while i < chars.size && chars[i].whitespace?
        i += 1
      end
      return unless chars[i]? == ':'
      i += 1
      from = i
      depth = 0
      quote = false
      stop = nil
      while i < chars.size
        c = chars[i]
        if !quote
          if raw_end = raw_string_end(chars, i)
            i = raw_end
            next
          end
        end
        if !quote && c == '\''
          if literal_end = char_literal_end(chars, i)
            i = literal_end
            next
          end
        end
        if quote
          i += 1 if c == '\\'
          quote = false if c == '"'
        elsif c == '"'
          quote = true
        elsif c == '(' || c == '[' || c == '{'
          depth += 1
        elsif c == ')' || c == ']' || c == '}'
          depth -= 1
        elsif c == ',' && depth == 0 && (ki == keys.size - 1 || key_follows?(chars, i + 1, keys[ki + 1]))
          stop = i
          break
        end
        i += 1
      end
      return if stop.nil? && ki < keys.size - 1
      values << chars[from...(stop || chars.size)].join.strip
      i = stop ? stop + 1 : chars.size
    end
    while i < chars.size && (chars[i].whitespace? || chars[i] == ',')
      i += 1
    end
    i == chars.size ? values : nil
  end

  private def self.key_follows?(chars : Array(Char), from : Int32, key : String) : Bool
    i = from
    while i < chars.size && chars[i].whitespace?
      i += 1
    end
    return false unless chars[i, key.size]? == key.chars
    i += key.size
    while i < chars.size && chars[i].whitespace?
      i += 1
    end
    chars[i]? == ':' && chars[i + 1]? != ':'
  end

  private def self.parse_entry(text : String, line : Int32, entries : Array(Entry), modules : Set(String) = Set(String).new)
    key = parse_entry_key(text) || return
    path, rhs = key
    items = rhs.starts_with?('[') && rhs.ends_with?(']') ? Noir::TopLevelSplit.split(rhs[1...-1], ',', RULES) : [rhs]
    items.each do |item|
      cm = CALL_RE.match(strip_comments(item).strip) || next
      verb = cm[1]
      arg = cm[2]
      next if arg.includes?('$') # macro_rules! fragment, not a real name
      if verb == "sub"
        entries << Entry.new(path, nil, nil, arg, line)
      elsif VERBS.includes?(verb)
        entries << Entry.new(path, verb.upcase, arg, nil, line, arg.includes?("::") && modules.includes?(arg.split("::")[0]))
      end
    end
  end

  # Route entries are Rust fragments, so a generic quoted-string splitter
  # mistakes quotes inside raw strings for their terminator. Keep offsets in
  # character units, matching the rest of this extractor.
  private def self.split_route_spans(text : String) : Array(Tuple(String, Int32))
    chars = text.chars
    spans = [] of Tuple(String, Int32)
    stack = [] of Char
    start = 0
    i = 0
    while i < chars.size
      c = chars[i]
      if raw_end = raw_string_end(chars, i)
        i = raw_end
        next
      elsif c == '"'
        i += 1
        while i < chars.size
          if chars[i] == '\\'
            i += 2
          elsif chars[i] == '"'
            i += 1
            break
          else
            i += 1
          end
        end
        next
      elsif c == '\''
        if literal_end = char_literal_end(chars, i)
          i = literal_end
          next
        end
      elsif c == '/' && chars[i + 1]? == '/'
        i += 2
        i += 1 while i < chars.size && chars[i] != '\n'
        next
      elsif c == '/' && chars[i + 1]? == '*'
        i += 2
        depth = 1
        while i < chars.size && depth > 0
          if chars[i] == '/' && chars[i + 1]? == '*'
            depth += 1
            i += 2
          elsif chars[i] == '*' && chars[i + 1]? == '/'
            depth -= 1
            i += 2
          else
            i += 1
          end
        end
        next
      elsif c.in?('(', '[', '{')
        stack << (c == '(' ? ')' : c == '[' ? ']' : '}')
      elsif c.in?(')', ']', '}')
        stack.pop if stack.last? == c
      elsif c == ',' && stack.empty?
        spans << {chars[start...i].join, start}
        start = i + 1
      end
      i += 1
    end
    spans << {chars[start..].join, start}
    spans
  end

  # `"/path" => ...` and Rust raw string keys (`r##"/path"## => ...`).
  # The latter may contain quotes and comment markers without escapes.
  private def self.parse_entry_key(text : String) : Tuple(String, String)?
    chars = text.chars
    return if chars.empty?

    if chars[0] == '"'
      i = 1
      while i < chars.size
        if chars[i] == '\\'
          i += 2
        elsif chars[i] == '"'
          path = decode_rust_string(chars[1...i].join)
          tail = chars[(i + 1)..].join.strip
          rhs = ENTRY_ARROW_RE.match(tail).try(&.[1]) || return
          return {path, rhs.strip}
        else
          i += 1
        end
      end
      return
    end

    return unless chars[0] == 'r'
    i = 1
    hashes = 0
    while chars[i]? == '#'
      hashes += 1
      i += 1
    end
    return unless chars[i]? == '"'
    content_start = i + 1
    i = content_start
    while i < chars.size
      if chars[i] == '"'
        closing_hashes = 0
        while closing_hashes < hashes && chars[i + closing_hashes + 1]? == '#'
          closing_hashes += 1
        end
        if closing_hashes == hashes
          path = chars[content_start...i].join
          tail = chars[(i + 1 + hashes)..].join.strip
          rhs = ENTRY_ARROW_RE.match(tail).try(&.[1]) || return
          return {path, rhs.strip}
        end
      end
      i += 1
    end
    nil
  end

  private def self.decode_rust_string(text : String) : String
    return text unless text.includes?('\\')
    text.gsub(RUST_ESCAPE_RE) do |sequence, match|
      escape = match[1]
      if escape.starts_with?("\n") || escape.starts_with?("\r\n")
        ""
      else
        case escape
        when "n" then "\n"
        when "r" then "\r"
        when "t" then "\t"
        when "0" then "\0"
        when "\\" then "\\"
        when "\"" then "\""
        when "'" then "'"
        else
          hex = escape.starts_with?("x") ? escape[1..] : escape[2...-1].gsub("_", "")
          code = hex.to_i?(16)
          if code.nil?
            sequence
          elsif code <= Char::MAX_CODEPOINT && !(0xD800..0xDFFF).includes?(code)
            code.chr.to_s
          else
            sequence
          end
        end
      end
    end
  end

  # Mask comments and string literals without changing character offsets, so
  # attribute discovery never treats examples or documentation as Rust code.
  private def self.rust_code_view(source : String) : String
    chars = source.chars
    masked = chars.dup
    mask = ->(from : Int32, to : Int32) do
      (from...to).each { |index| masked[index] = ' ' unless chars[index].in?('\n', '\r') }
    end
    i = 0
    while i < chars.size
      if raw_end = raw_string_end(chars, i)
        mask.call(i, raw_end)
        i = raw_end
      elsif chars[i] == '"'
        start = i
        i += 1
        while i < chars.size
          if chars[i] == '\\'
            i += 2
          elsif chars[i] == '"'
            i += 1
            break
          else
            i += 1
          end
        end
        mask.call(start, i)
      elsif chars[i] == '/' && chars[i + 1]? == '/'
        start = i
        i += 2
        i += 1 while i < chars.size && chars[i] != '\n'
        mask.call(start, i)
      elsif chars[i] == '/' && chars[i + 1]? == '*'
        start = i
        i += 2
        depth = 1
        while i < chars.size && depth > 0
          if chars[i] == '/' && chars[i + 1]? == '*'
            depth += 1
            i += 2
          elsif chars[i] == '*' && chars[i + 1]? == '/'
            depth -= 1
            i += 2
          else
            i += 1
          end
        end
        mask.call(start, i)
      else
        i += 1
      end
    end
    masked.join
  end

  private def self.strip_comments(text : String) : String
    return text unless text.includes?("//") || text.includes?("/*")
    chars = text.chars
    String.build do |output|
      i = 0
      while i < chars.size
        if raw_end = raw_string_end(chars, i)
          output << chars[i...raw_end].join
          i = raw_end
        elsif chars[i] == '"'
          start = i
          i += 1
          while i < chars.size
            if chars[i] == '\\'
              i += 2
            elsif chars[i] == '"'
              i += 1
              break
            else
              i += 1
            end
          end
          output << chars[start...i].join
        elsif chars[i] == '/' && chars[i + 1]? == '/'
          i += 2
          i += 1 while i < chars.size && chars[i] != '\n'
        elsif chars[i] == '/' && chars[i + 1]? == '*'
          i += 2
          depth = 1
          while i < chars.size && depth > 0
            if chars[i] == '/' && chars[i + 1]? == '*'
              depth += 1
              i += 2
            elsif chars[i] == '*' && chars[i + 1]? == '/'
              depth -= 1
              i += 2
            else
              output << '\n' if chars[i] == '\n'
              i += 1
            end
          end
        else
          output << chars[i]
          i += 1
        end
      end
    end
  end

  # Index of the `)` closing the `(` at `open`; skips string literals and
  # Rust line and nested block comments.
  private def self.matching_paren(text : String, open : Int32) : Int32?
    matching_delim(text.chars, open, '(', ')')
  end

  private def self.matching_delim(chars : Array(Char), open : Int32, opener : Char, closer : Char) : Int32?
    depth = 0
    in_str = false
    i = open
    size = chars.size
    while i < size
      c = chars[i]
      unless in_str
        if raw_end = raw_string_end(chars, i)
          i = raw_end
          next
        end
        if c == '\''
          if literal_end = char_literal_end(chars, i)
            i = literal_end
            next
          end
        end
      end
      if in_str
        i += 1 if c == '\\'
        in_str = false if c == '"'
      elsif c == '"'
        in_str = true
      elsif c == '/' && i + 1 < size && chars[i + 1] == '/'
        while i < size && chars[i] != '\n'
          i += 1
        end
      elsif c == '/' && i + 1 < size && chars[i + 1] == '*'
        i += 2
        comment_depth = 1
        while i < size && comment_depth > 0
          if chars[i] == '/' && i + 1 < size && chars[i + 1] == '*'
            comment_depth += 1
            i += 2
          elsif chars[i] == '*' && i + 1 < size && chars[i + 1] == '/'
            comment_depth -= 1
            i += 2
          else
            i += 1
          end
        end
        next
      elsif c == opener
        depth += 1
      elsif c == closer
        depth -= 1
        return i if depth == 0
      end
      i += 1
    end
    nil
  end

  # End offset of an `r#"…"#` / `br#"…"#` literal at `start`, retaining
  # the raw string's quote delimiters and allowing quotes in its contents.
  private def self.raw_string_end(chars : Array(Char), start : Int32) : Int32?
    i = start
    i += 1 if chars[i]? == 'b' && chars[i + 1]? == 'r'
    return unless chars[i]? == 'r'
    i += 1
    hashes = 0
    while chars[i]? == '#'
      hashes += 1
      i += 1
    end
    return unless chars[i]? == '"'
    i += 1
    while i < chars.size
      if chars[i] == '"'
        closing_hashes = 0
        while closing_hashes < hashes && chars[i + closing_hashes + 1]? == '#'
          closing_hashes += 1
        end
        return i + 1 + hashes if closing_hashes == hashes
      end
      i += 1
    end
    chars.size
  end

  # End offset of a Rust character literal. A lifetime such as `'static` has
  # no closing quote at this position and is left to the regular scanner.
  private def self.char_literal_end(chars : Array(Char), start : Int32) : Int32?
    return unless chars[start]? == '\''
    i = start + 1
    if chars[i]? == '\\'
      i += 1
      case chars[i]?
      when 'u'
        if chars[i + 1]? == '{'
          i += 2
          i += 1 while i < chars.size && chars[i] != '}'
          return unless chars[i]? == '}'
          i += 1
        else
          i += 4
        end
      when 'x'
        i += 3
      else
        i += 1
      end
    else
      i += 1
    end
    chars[i]? == '\'' ? i + 1 : nil
  end
end
