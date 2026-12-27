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
  private record MacroDefinition, start : Int32, body : Int32, finish : Int32, calls : Array(Int32)

  ATTR_RE        = /#\s*\[\s*(?:::\s*)?(?:(?:r#)?\w+\s*::\s*)*(?:r#)?routes\s*::\s*(?:r#)?routes\s*\(/
  ROUTES_RE      = /\G\s*(?:r#)?routes\s*\(/
  OWNER_RE       = /\G(?:pub(?:\s*\([^)]*\)\s*|\s+))?struct\s+(?:r#)?([_\p{L}][_\p{L}\p{N}\p{M}]*)/
  MAX_ATTR       =  20_000
  MAX_INVOCATION = 500_000
  CALL_RE        = /\A\s*(get|post|put|patch|delete|head|options|sub)\s*\(\s*((?:::\s*)?(?:r#)?[_\p{L}][_\p{L}\p{M}\p{N}]*(?:\s*::\s*(?:r#)?[_\p{L}][_\p{L}\p{M}\p{N}]*)*)\s*\)\s*\z/
  MACRO_RE       = /\bmacro_rules\s*!\s*(\w+)\s*[{(\[]|\b(\w+)\s*!\s*(?=[{(\[])|[{}]/
  MOD_VAR_RE     = /\bmod\s+\$(\w+)/
  KEY_VAR_RE     = /(\w+)\s*:\s*\$(\w+)\s*:\s*\w+/

  def self.extract(source : String) : Array(Table)
    tables = [] of Table
    return tables unless source.includes?('#') && source.matches?(/routes\s*(?:::|\/)/)
    code = RustCodeView.byte_view(source)
    bytes = code.to_slice
    regions = RustCfg.test_regions(source, code)
    macro_definitions = nil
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
      owner = table_owner(code, pos, utf) || next
      open = routes_argument(code, attr_open + 1, attr_close, utf) || next
      close = RustCodeView.delimiter_close(bytes, open, attr_close) || next
      entries = [] of Entry
      each_span(bytes, open + 1, close) do |start, finish|
        line += bytes[counted, start - counted].count('\n'.ord.to_u8)
        counted = start
        clean = RustCodeView.byte_view(source.byte_slice(start, finish - start), comments_only: true)
        entry_line = line
        clean.each_byte do |byte|
          break if byte > 32
          entry_line += 1 if byte == '\n'.ord
        end
        text = clean.strip
        next if text.empty?
        if text.starts_with?("$(")
          macro_definitions ||= index_macros(source, code, regions)
          expand_repetition(text, source, code, macro_definitions, attr_open, entry_line, entries)
        else
          parse_entry(text, entry_line, entries)
        end
      end
      tables << Table.new(owner, entries)
    end
    tables
  end

  # Only a direct argument can supply the table. Nested attributes and
  # helper expressions may contain their own routes(...) calls.
  private def self.routes_argument(code : String, start : Int32, finish : Int32, utf : Regex::MatchOptions) : Int32?
    each_span(code.to_slice, start, finish) do |from, to|
      match = ROUTES_RE.match_at_byte_index(code, from, utf) || next
      next if match.byte_end > to
      open = match.byte_end - 1
      close = RustCodeView.delimiter_close(code.to_slice, open, to) || next
      return open if skip_space(code.to_slice, close + 1) == to
    end
    nil
  end

  private def self.skip_space(bytes : Bytes, i : Int32) : Int32
    while i < bytes.size && bytes[i] <= 32
      i += 1
    end
    i
  end

  private def self.table_owner(code : String, pos : Int32, utf : Regex::MatchOptions) : String?
    bytes = code.to_slice
    i = skip_space(bytes, pos)
    return unless bytes[i]? == ']'.ord
    i = skip_space(bytes, i + 1)
    while bytes[i]? == '#'.ord
      open = skip_space(bytes, i + 1)
      return unless bytes[open]? == '['.ord
      finish = RustCodeView.delimiter_close(bytes, open) || return
      i = skip_space(bytes, finish + 1)
    end
    OWNER_RE.match_at_byte_index(code, i, utf).try(&.[1])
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

  # Index local macro invocations once, only when a repetition needs
  # expansion. Restore shadowed definitions when leaving a brace scope.
  private def self.index_macros(source : String, code : String, regions : Array(Tuple(Int32, Int32))) : Array(MacroDefinition)
    definitions = [] of MacroDefinition
    active = {} of String => MacroDefinition
    shadowed = [] of Tuple(Int32, String, MacroDefinition?)
    bytes = code.to_slice
    depth = skip_to = 0
    code.scan(MACRO_RE) do |match|
      start = match.byte_begin
      next if start < skip_to || RustCfg.region_contains_byte?(start, regions)
      if name = match[1]?
        body = match.byte_end - 1
        finish = bounded_close(source, bytes, body, start, MAX_INVOCATION) || next
        definition = MacroDefinition.new(start, body, finish, [] of Int32)
        definitions << definition
        shadowed << {depth, name, active[name]?} if depth > 0
        active[name] = definition
        skip_to = finish + 1
      elsif name = match[2]?
        definition = active[name]? || next
        i = start - 1
        while i >= 0 && bytes[i] <= 32
          i -= 1
        end
        next if i >= 1 && bytes[i] == ':'.ord && bytes[i - 1] == ':'.ord
        definition.calls << match.byte_end
      elsif bytes[start] == '{'.ord
        depth += 1
      elsif depth > 0
        while shadowed.last?.try(&.[0]) == depth
          _, key, previous = shadowed.pop
          if previous
            active[key] = previous
          else
            active.delete(key)
          end
        end
        depth -= 1
      end
    end
    definitions
  end

  # What an arm of the enclosing `macro_rules!` accepts: records
  # `{key: $var:frag, ..}` (one, or a `$( {..} SEP )SEP*` repetition).
  private record Shape, keys : Array(String), vars : Array(String), repeat : Bool, inner_sep : Bool, outer_sep : Bool, optional_tail : Bool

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
    end_group = RustCodeView.delimiter_close(RustCodeView.byte_view(text).to_slice, 1) || return
    template = text.byte_slice(2, end_group - 2).strip.rchop(',').rstrip
    definition = macro_definition_before(macro_definitions, attr_open) || return
    return unless attr_open < definition.finish
    bytes = code.to_slice
    arm = enclosing_arm(code, definition.body, definition.finish, attr_open) || return
    shape = arm_shape(arm[0]) || return
    mod_vars = arm[1].scan(MOD_VAR_RE).map(&.[1])
    vars = {} of String => String
    definition.calls.each do |open|
      close = bounded_close(source, bytes, open, open, MAX_INVOCATION) || next
      initial = entries.size
      matched = each_record(source, bytes, open + 1, close, shape) do |values|
        shape.vars.each_with_index { |var, i| vars[var] = values[i] }
        filled = template.gsub(/\$(\w+)/) { |_, md| vars[md[1]]? || md[0] }
        modules = mod_vars.empty? ? nil : mod_vars.compact_map { |v| vars[v]? }.to_set
        parse_entry(filled, line, entries, modules)
      end
      unless matched
        while entries.size > initial
          entries.pop
        end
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
  private def self.enclosing_arm(code : String, body_open : Int32, body_close : Int32, at : Int32) : Tuple(String, String)?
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
      return {code.byte_slice(i + 1, m_close - i - 1), code.byte_slice(j + 1, t_close - j - 1)} if at > j && at < t_close
      i = t_close + 1
    end
    nil
  end

  private def self.arm_shape(matcher : String) : Shape?
    matcher = matcher.strip
    if matcher.starts_with?("$(")
      r_close = RustCodeView.delimiter_close(matcher.to_slice, 1) || return
      group = matcher.byte_slice(2, r_close - 2).strip
      suffix = matcher.byte_slice(r_close + 1).gsub(/\s+/, "")
      optional = suffix.ends_with?("$(,)?")
      suffix = suffix.rchop("$(,)?")
      return unless suffix.in?("*", "+", ",*", ",+")
      outer = suffix.starts_with?(',')
      inner = group.ends_with?(',')
      return if inner && (outer || optional)
      record = group.rchop(',').rstrip
      repeat = true
    else
      record = matcher
      repeat = inner = outer = optional = false
    end
    return unless record.starts_with?('{') && RustCodeView.delimiter_close(record.to_slice, 0) == record.bytesize - 1
    pairs = record.scan(KEY_VAR_RE)
    return if pairs.empty?
    Shape.new(pairs.map(&.[1]), pairs.map(&.[2]), repeat, inner, outer, optional)
  end

  # Validate the whole invocation. A mismatched record means this arm
  # cannot supply even the entries parsed before that record.
  private def self.each_record(source : String, bytes : Bytes, start : Int32, finish : Int32, shape : Shape, &) : Bool
    i = skip_space(bytes, start)
    while i < finish
      return false unless bytes[i] == '{'.ord
      close = RustCodeView.delimiter_close(bytes, i, finish) || return false
      rec = RustCodeView.byte_view(source.byte_slice(i, close - i + 1), comments_only: true)
      values = parse_record(rec, bytes[i + 1, close - i - 1], shape.keys) || return false
      yield values
      i = skip_space(bytes, close + 1)
      return i == finish unless shape.repeat
      if shape.inner_sep
        return false unless bytes[i]? == ','.ord
        i = skip_space(bytes, i + 1)
      elsif i < finish && (shape.outer_sep || shape.optional_tail)
        if bytes[i] == ','.ord
          i = skip_space(bytes, i + 1)
          return shape.optional_tail if i == finish
          return false unless shape.outer_sep
        elsif shape.outer_sep
          return false
        end
      end
    end
    true
  end

  # `{k1: v1, k2: v2}` read by the arm's key order: a value runs to the
  # depth-0 comma that is followed by the next key, so generics, `->` and
  # `<` in a value need no angle counting. Nil when the keys differ.
  private def self.parse_record(rec : String, bytes : Bytes, keys : Array(String)) : Array(String)?
    body = rec.byte_slice(1, rec.bytesize - 2)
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
      value = body.byte_slice(from, i - from).strip
      return if value.empty?
      values << value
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

  private def self.parse_entry(text : String, line : Int32, entries : Array(Entry), modules : Set(String)? = nil)
    finish = RustCodeView.string_literal_end(text.to_slice, 0) || return
    arrow = skip_space(text.to_slice, finish)
    return unless text.to_slice[arrow]? == '='.ord && text.to_slice[arrow + 1]? == '>'.ord
    path = RustStringLiteral.read(text, 0, finish) || return
    rhs = text.byte_slice(skip_space(text.to_slice, arrow + 2))
    if rhs.starts_with?('[') && rhs.ends_with?(']')
      code = rhs.includes?('"') || rhs.includes?('\'') ? RustCodeView.byte_view(rhs) : rhs
      each_span(code.to_slice, 1, rhs.bytesize - 1) do |start, stop|
        parse_call(rhs.byte_slice(start, stop - start), path, line, entries, modules)
      end
    else
      parse_call(rhs, path, line, entries, modules)
    end
  end

  private def self.parse_call(item : String, path : String, line : Int32, entries : Array(Entry), modules : Set(String)?)
    call = CALL_RE.match(item) || return
    verb = call[1]
    arg = call[2]
    arg = arg.gsub(/\s+|r#/, "") if arg.includes?(':') || arg.includes?('#')
    if verb == "sub"
      entries << Entry.new(path, nil, nil, arg, line)
    else
      generated = modules && arg.includes?("::") && modules.includes?(arg.partition("::")[0])
      entries << Entry.new(path, verb.upcase, arg, nil, line, !!generated)
    end
  end

  # Commas inside nested groups never split a table, verb list or record.
  private def self.each_span(bytes : Bytes, start : Int32, finish : Int32, &)
    depth = 0
    (start...finish).each do |i|
      case bytes[i]
      when '('.ord, '['.ord, '{'.ord then depth += 1
      when ')'.ord, ']'.ord, '}'.ord then depth -= 1
      when ','.ord
        next unless depth == 0
        yield start, i
        start = i + 1
      end
    end
    yield start, finish
  end
end
