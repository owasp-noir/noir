require "../utils/top_level_split"
require "./rust_code_view"
require "./rust_string_literal"
require "./rust_cfg"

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
  CALL_RE        = /\A(\w+)\s*\(\s*([\w:]+)\s*\)\z/
  MACRO_RE       = /macro_rules!\s+(\w+)/
  MOD_VAR_RE     = /\bmod\s+\$(\w+)/
  KEY_VAR_RE     = /(\w+)\s*:\s*\$(\w+)\s*:\s*\w+/

  def self.extract(source : String) : Array(Table)
    tables = [] of Table
    code = RustCodeView.byte_view(source)
    bytes = code.to_slice
    regions = RustCfg.test_regions(source, code)
    macro_definitions = code.scan(MACRO_RE).map do |m|
      MacroDefinition.new(m.byte_begin, m[1], m.byte_end - m.byte_begin)
    end
    # Advance the line counter across disjoint ranges, including comments
    # and multiline strings. Never copy or recount a growing source prefix.
    line = 1
    counted = 0
    pos = 0
    utf = code.valid_encoding? ? Regex::MatchOptions::NO_UTF_CHECK : Regex::MatchOptions::None
    code.scan(ATTR_RE) do |m|
      next if m.byte_begin < pos || RustCfg.region_contains_byte?(m.byte_begin, regions)
      attr_open = m.byte_end - 1
      attr_close = bounded_close(source, bytes, attr_open, attr_open, MAX_ATTR) || next
      pos = attr_close + 1
      owner = OWNER_RE.match_at_byte_index(code, pos, utf).try(&.[1]) || next
      # Search only the masked attribute. A tag or doc string containing
      # "routes(...)" cannot hide the actual table.
      args = code.byte_slice(attr_open + 1, attr_close - attr_open - 1)
      r = ROUTES_RE.match(args) || next
      open = attr_open + r.byte_end
      close = RustCodeView.delimiter_close(bytes, open, attr_close) || next
      entries = [] of Entry
      each_part(source, bytes, open + 1, close) do |part, start|
        line += bytes[counted, start - counted].count('\n'.ord.to_u8)
        counted = start
        clean = RustCodeView.byte_view(part, comments_only: true)
        entry_line = line
        clean.each_char do |char|
          break unless char.whitespace?
          entry_line += 1 if char == '\n'
        end
        text = clean.strip
        next if text.empty?
        if text.starts_with?("$(")
          expand_repetition(text, source, code, macro_definitions, attr_open, entry_line, entries, regions)
        else
          parse_entry(text, entry_line, entries)
        end
      end
      tables << Table.new(owner, entries)
    end
    tables
  end

  # A UTF-8 character occupies at most four bytes. Only count characters
  # if the actual span could exceed the original character budget.
  private def self.bounded_close(source : String, bytes : Bytes, open : Int32, start : Int32, budget : Int32) : Int32?
    limit = start + Math.min(bytes.size - start, budget * 4)
    close = RustCodeView.delimiter_close(bytes, open, limit) || return
    size = close - start + 1
    return if size > budget && source.byte_slice(start, size).size > budget
    close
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
                                     line : Int32, entries : Array(Entry), regions : Array(Tuple(Int32, Int32)))
    template = text[2...-1]? || return
    definition = macro_definition_before(macro_definitions, attr_open) || return
    start = definition.start
    bytes = code.to_slice
    body = bytes.index('{'.ord.to_u8, start + definition.length) || return
    return unless body < attr_open
    finish = bounded_close(source, bytes, body, start, MAX_INVOCATION) || return
    arm = enclosing_arm(code, body, finish, attr_open) || return
    shape = arm_shape(arm) || return
    mod_vars = code.byte_slice(body, finish - body).scan(MOD_VAR_RE).map(&.[1])
    inv = Regex.new("(?<![\\w])#{Regex.escape(definition.name)}!\\s*\\(")
    code.scan(inv) do |im|
      next if RustCfg.region_contains_byte?(im.byte_begin, regions)
      open = im.byte_end - 1
      close = bounded_close(source, bytes, open, open, MAX_INVOCATION) || next
      args = code.byte_slice(open + 1, close - open - 1)
      next unless shape_accepts?(shape, args, args.rstrip.ends_with?(','))
      each_part(source, bytes, open + 1, close) do |rec, _|
        rec = RustCodeView.byte_view(rec, comments_only: true).strip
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

  # All offsets are bytes of the same masked source, even when a macro
  # contains non-ASCII comments or raw strings before its route table.
  private def self.enclosing_arm(code : String, body_open : Int32, body_close : Int32, at : Int32) : String?
    bytes = code.to_slice
    i = body_open + 1
    while i < body_close
      while i < body_close && (bytes[i] <= 32 || bytes[i] == ';'.ord)
        i += 1
      end
      break if i >= body_close
      m_close = RustCodeView.delimiter_close(bytes, i, body_close) || return
      j = m_close + 1
      while j < body_close && bytes[j] <= 32
        j += 1
      end
      return unless bytes[j]? == '='.ord && bytes[j + 1]? == '>'.ord
      j += 2
      while j < body_close && bytes[j] <= 32
        j += 1
      end
      t_close = RustCodeView.delimiter_close(bytes, j, body_close) || return
      return code.byte_slice(i + 1, m_close - i - 1) if at > j && at < t_close
      i = t_close + 1
    end
    nil
  end

  private def self.arm_shape(matcher : String) : Shape?
    if rep = matcher.byte_index("$(")
      r_close = RustCodeView.delimiter_close(matcher.to_slice, rep + 1) || return
      group = matcher.byte_slice(rep + 2, r_close - rep - 2)
      rb_open = group.byte_index("{") || return
      rb_close = RustCodeView.delimiter_close(group.to_slice, rb_open) || return
      pairs = group.byte_slice(rb_open, rb_close - rb_open + 1).scan(KEY_VAR_RE)
      return if pairs.empty?
      outer = matcher.byte_slice(r_close + 1).gsub(/[*+?]/, "").strip
      Shape.new(pairs.map(&.[1]), pairs.map(&.[2]), true, group.byte_slice(rb_close + 1).strip == ",", outer == ",")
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
    body = rec.byte_slice(1, rec.bytesize - 2)
    bytes = RustCodeView.byte_view(body).to_slice
    i = 0
    values = [] of String
    keys.each_with_index do |key, ki|
      i = value_start(bytes, i, key) || return
      from = i
      depth = 0
      while i < bytes.size
        case bytes[i]
        when '('.ord, '['.ord, '{'.ord then depth += 1
        when ')'.ord, ']'.ord, '}'.ord then depth -= 1
        when ','.ord
          break if depth == 0 && (ki == keys.size - 1 || value_start(bytes, i + 1, keys[ki + 1]))
        end
        i += 1
      end
      return if i == bytes.size && ki < keys.size - 1
      values << body.byte_slice(from, i - from).strip
      i += 1 if i < bytes.size
    end
    body.byte_slice(i).strip.empty? ? values : nil
  end

  private def self.value_start(bytes : Bytes, i : Int32, key : String) : Int32?
    while i < bytes.size && bytes[i] <= 32
      i += 1
    end
    return unless i + key.bytesize <= bytes.size && bytes[i, key.bytesize] == key.to_slice
    i += key.bytesize
    while i < bytes.size && bytes[i] <= 32
      i += 1
    end
    i + 1 if bytes[i]? == ':'.ord && bytes[i + 1]? != ':'.ord
  end

  private def self.parse_entry(text : String, line : Int32, entries : Array(Entry), modules : Set(String) = Set(String).new)
    key = parse_entry_key(text) || return
    path, rhs = key
    items = rhs.starts_with?('[') && rhs.ends_with?(']') ? Noir::TopLevelSplit.split(rhs[1...-1], ',', RULES) : [rhs]
    items.each do |item|
      cm = CALL_RE.match(item.strip) || next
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

  # Split on visible commas, slicing only the original spans we consume.
  private def self.each_part(source : String, bytes : Bytes, start : Int32, finish : Int32, &)
    depth = 0
    (start...finish).each do |i|
      case bytes[i]
      when '('.ord, '['.ord, '{'.ord then depth += 1
      when ')'.ord, ']'.ord, '}'.ord then depth -= 1
      when ','.ord
        next unless depth == 0
        yield source.byte_slice(start, i - start), start
        start = i + 1
      end
    end
    yield source.byte_slice(start, finish - start), start
  end

  private def self.parse_entry_key(text : String) : Tuple(String, String)?
    finish = RustCodeView.string_literal_end(text.to_slice, 0) || return
    path = RustStringLiteral.read(text, 0, finish) || return
    rhs = ENTRY_ARROW_RE.match(text.byte_slice(finish).strip).try(&.[1]) || return
    {path, rhs.strip}
  end
end
