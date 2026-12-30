require "../utils/char_offsets"
require "../models/endpoint"
require "./callee_extractor_base"

module Noir::LuaCalleeExtractor
  extend self
  include Noir::CalleeExtractorBase

  alias FunctionBody = NamedTuple(body: String, path: String, start_line: Int32)

  KEYWORDS = Set{
    "and", "break", "do", "else", "elseif", "end", "false", "for",
    "function", "goto", "if", "in", "local", "nil", "not", "or",
    "repeat", "return", "then", "true", "until", "while",
  }

  RESERVED = KEYWORDS | Set{
    "assert", "collectgarbage", "dofile", "error", "getmetatable",
    "ipairs", "load", "loadfile", "next", "pairs", "pcall", "print",
    "rawequal", "rawget", "rawlen", "rawset", "require", "select",
    "setmetatable", "tonumber", "tostring", "type", "xpcall",
  }

  # MoonScript-only keywords. These are NOT Lua keywords — `class`,
  # `import`, `from`, `with`, `switch`, … are all legal (and common,
  # e.g. middleclass's `class("Foo")`) Lua function names — so they are
  # filtered ONLY when the source file is `.moon`, where `import X from`,
  # `class … extends …`, and `switch`/`when` are statement keywords that
  # would otherwise surface as phantom callees.
  MOONSCRIPT_RESERVED = Set{
    "import", "export", "from", "class", "extends", "with", "using",
    "switch", "when", "unless", "continue",
  }

  STANDARD_LIB_ROOTS = Set{
    "coroutine", "debug", "io", "math", "os", "package", "string",
    "table", "utf8",
  }

  # Lua permits whitespace on both sides of a method separator. Match the
  # whole chain once, including calls with a single string or table argument.
  # Two dots start a new expression after the concatenation operator.
  # Consume non-call chains too. Otherwise each spaced suffix in a long
  # field read is tried again as a potential call, taking quadratic time.
  LUA_REFERENCE = /(?:(?<![A-Za-z0-9_.:])|(?<=\.\.))([A-Za-z_]\w*(?:\s*[.:]\s*[A-Za-z_]\w*)*)\s*([("'{]|\[\[)?/

  # MoonScript also has command calls, @self, and backslash receivers.
  # Its spaced colon separates a table key from the value expression.
  RECEIVER_CALL_REGEX = /(?<![A-Za-z0-9_@])(@?[A-Za-z_][A-Za-z0-9_]*(?:(?:\s*[.\\]\s*|:)[A-Za-z_][A-Za-z0-9_]*)+)\s*(?:\(|(?=\s+(?:["'{]|\[\[|@)))/
  SELF_CALL_REGEX     = /(?<![A-Za-z0-9_])(@[A-Za-z_][A-Za-z0-9_]*)\s*(?:\(|(?=\s+(?:["'{]|\[\[|[A-Za-z_@])))/
  BARE_CALL_REGEX     = /(?<![A-Za-z0-9_.:\\@])([A-Za-z_][A-Za-z0-9_]*)\s*(?:\(|(?=\s*(?:["'{]|\[\[)))/
  # At line start, let the return alternative consume the keyword so the
  # following command is captured. A boolean operator starts no argument.
  COMMAND_CALL_REGEX = /(?:^\s*|[=,;]\s*|\breturn\s+)(?!return\b)([A-Za-z_][A-Za-z0-9_]*)\s+(?!(?:and|or|if|unless)\b)(?=["'{A-Za-z_@\[])/

  # The structural scanners below address characters by integer index. On a
  # String that is not single-byte-optimizable (any non-ASCII character —
  # even one in a comment), `String#[](Int)` is O(n), so the per-character
  # loops degrade to O(n²) and hang the scan on a large file. They run over an
  # `Array(Char)` (O(1) indexing) while preserving exact character semantics;
  # every structural token matched is ASCII and substrings are rebuilt from
  # the real characters. Public String entry points are kept as thin overloads.

  def function_bodies(source : String, file_path : String) : Hash(String, FunctionBody)
    offsets = Noir::CharOffsets.new(source, paired_newlines: true)
    function_bodies(offsets, code_offsets(offsets), file_path)
  end

  def function_bodies(offsets : Noir::CharOffsets, mask : Noir::CharOffsets, file_path : String) : Hash(String, FunctionBody)
    bodies = {} of String => FunctionBody
    chars = offsets.chars
    stripped = mask.content

    stripped.scan(/\bfunction\s+([A-Za-z_][A-Za-z0-9_]*(?:(?:[:.])[A-Za-z_][A-Za-z0-9_]*)*)\s*\(/) do |match|
      function_index = mask.begin(match)
      next unless function_keyword_at?(chars, function_index)

      if body = extract_function_at(chars, function_index, offsets: offsets)
        name = match[1]
        add_function_body(bodies, name, body, file_path)
      end
    end

    stripped.scan(/(?:^|[\r\n,{])\s*(?:local\s+)?([A-Za-z_][A-Za-z0-9_]*)\s*=\s*function\b/) do |match|
      function_index = mask.end(match) - "function".size
      next unless function_keyword_at?(chars, function_index)

      if body = extract_function_at(chars, function_index, offsets: offsets)
        add_function_body(bodies, match[1], body, file_path)
      end
    end

    bodies
  end

  def callees_for_body(body : String, file_path : String, start_line : Int32) : Array(Entry)
    entries = [] of Entry
    stripped = strip_non_code(body)
    stripped = strip_nested_function_bodies(stripped.chars) if stripped.includes?("function")

    if file_path.ends_with?(".moon")
      stripped.each_line.with_index do |line, offset|
        scan_moonscript_line(line, file_path, start_line + offset, entries) unless line.blank?
      end
    else
      offsets = Noir::CharOffsets.new(stripped, paired_newlines: true)
      stripped.scan(LUA_REFERENCE) do |call|
        next unless call[2]?
        name = normalize_name(call[1])
        next if skip_callee?(name, false)
        line = start_line + offsets.line(offsets.begin(call)) - 1
        entries << {name, file_path, line}
      end
    end

    entries.uniq
  end

  def extract_function_after(source : String,
                             start_index : Int32,
                             search_limit : Int32 = source.size,
                             body_limit : Int32 = source.size) : Tuple(String, Int32)?
    extract_function_after(source.chars, start_index, search_limit, body_limit)
  end

  def extract_function_after(chars : Array(Char), start_index : Int32, search_limit : Int32,
                             body_limit : Int32, offsets : Noir::CharOffsets? = nil) : Tuple(String, Int32)?
    function_index = find_keyword(chars, "function", start_index, search_limit)
    return unless function_index

    extract_function_at(chars, function_index, body_limit, offsets)
  end

  # `{search_limit, body_limit}` for the handler of a route call whose URL
  # ends at `after_url`: both are the call's closing `)` when it has one,
  # otherwise the end of the URL's line and the end of the source.
  def route_call_limits(content : String, route_offset : Int32, after_url : Int32) : Tuple(Int32, Int32)
    chars = content.chars
    if open_paren = first_open_paren_before(chars, route_offset, after_url)
      if close_paren = find_matching_delimiter(chars, open_paren, '(', ')')
        return {close_paren, close_paren}
      end
    end

    {line_end_at(content, after_url), content.size}
  end

  # Stop at the first character of a line break, including a CRLF pair.
  def line_end_at(source : String, start : Int32) : Int32
    byte = source.char_index_to_byte_index(start) || return source.size
    reader = Char::Reader.new(source, byte)
    while reader.has_next? && !line_break?(reader.current_char)
      reader.next_char
      start += 1
    end
    start
  end

  private def first_open_paren_before(chars : Array(Char), start_index : Int32, end_index : Int32) : Int32?
    cursor = start_index
    while cursor < end_index && cursor < chars.size
      return cursor if chars[cursor] == '('
      cursor += 1
    end

    nil
  end

  # Public String overload kept for callers outside this module.
  def extract_function_at(source : String,
                          function_index : Int32,
                          limit : Int32 = source.size) : Tuple(String, Int32)?
    extract_function_at(source.chars, function_index, limit)
  end

  def extract_function_at(chars : Array(Char),
                          function_index : Int32,
                          limit : Int32 = chars.size, offsets : Noir::CharOffsets? = nil) : Tuple(String, Int32)?
    return unless function_keyword_at?(chars, function_index)

    body_start = function_body_start(chars, function_index, limit)
    body_end = matching_function_end(chars, function_index, limit)
    return unless body_end
    return if body_end < body_start

    return {offsets.slice(body_start, body_end), offsets.line(body_start)} if offsets
    {chars[body_start...body_end].join, lua_line_number(chars, body_start)}
  end

  # Extract a MoonScript class-action value: everything from `value_start`
  # (just past a route header's `:`) through the end of the indentation
  # block the header introduces. This keeps the header line's trailing
  # content (`respond_to {`, a wrapper
  # call, an inline arrow) together with every more-indented line that
  # follows, so `respond_to` blocks and wrapped handlers are captured
  # whole. `start_line` is the header line, matching the offsets callers
  # already expect for inline arrows.
  #
  # Public String overload kept for callers outside this module.
  def moonscript_value_region(source : String, value_start : Int32) : Tuple(String, Int32)?
    moonscript_value_region(source.chars, value_start)
  end

  def moonscript_value_region(chars : Array(Char), value_start : Int32, offsets : Noir::CharOffsets? = nil) : Tuple(String, Int32)?
    return if value_start >= chars.size

    header_line_start = line_start_for(chars, value_start)
    header_indent = indentation_at(chars, header_line_start)
    region_end = line_end_for(chars, value_start)
    index = region_end < chars.size ? region_end + 1 : chars.size

    while index < chars.size
      current_end = line_end_for(chars, index)
      line = chars[index...current_end].join

      if line.strip.empty?
        region_end = current_end
        index = current_end < chars.size ? current_end + 1 : chars.size
        next
      end

      break if indentation_at(chars, index) <= header_indent

      region_end = current_end
      index = current_end < chars.size ? current_end + 1 : chars.size
    end

    return if region_end <= value_start
    return {offsets.slice(value_start, region_end), offsets.line(value_start)} if offsets
    {chars[value_start...region_end].join, line_number_for(chars, value_start)}
  end

  # Public String overload kept for callers outside this module.
  def find_matching_delimiter(source : String, open_index : Int32, open_char : Char, close_char : Char,
                              limit : Int32 = source.size) : Int32?
    find_matching_delimiter(source.chars, open_index, open_char, close_char, limit)
  end

  def find_matching_delimiter(chars : Array(Char), open_index : Int32, open_char : Char, close_char : Char,
                              limit : Int32 = chars.size) : Int32?
    depth = 0
    index = open_index

    while index < limit && index < chars.size
      char = chars[index]
      if comment_start?(chars, index)
        index = skip_comment(chars, index, limit)
        next
      elsif long_bracket_start?(chars, index)
        index = skip_long_bracket(chars, index, limit)
        next
      elsif char == '"' || char == '\''
        index = skip_short_string(chars, index, limit)
        next
      elsif char == open_char
        depth += 1
      elsif char == close_char
        depth -= 1
        return index if depth == 0
      end

      index += 1
    end

    nil
  end

  def code_offsets(offsets : Noir::CharOffsets) : Noir::CharOffsets
    return offsets unless needs_mask?(offsets.content)
    Noir::CharOffsets.new(strip_non_code(offsets.chars), paired_newlines: true)
  end

  # The markers are ASCII. Avoid decoding or copying an unchanged input.
  private def needs_mask?(source : String) : Bool
    return true if source.byte_index('"') || source.byte_index('\'')
    comments_or_brackets?(source)
  end

  def comments_or_brackets?(source : String) : Bool
    return true if source.byte_index('-') && source.byte_index("--")
    return false unless source.byte_index('[')
    source.matches?(/\[=*\[/)
  end

  def strip_non_code(source : String) : String
    needs_mask?(source) ? strip_non_code(source.chars) : source
  end

  def strip_non_code(chars : Array(Char)) : String
    mask_source(chars, keep_strings: false)
  end

  # Keep quoted strings verbatim in this view, but blank long strings
  # and comments so that text inside them cannot be read as code.
  def strip_comments(source : String) : String
    comments_or_brackets?(source) ? strip_comments(source.chars) : source
  end

  def strip_comments(chars : Array(Char)) : String
    mask_source(chars, keep_strings: true)
  end

  # Both views preserve character positions and line endings. The code
  # view retains placeholders for Lua calls with a single string argument.
  private def mask_source(chars : Array(Char), *, keep_strings : Bool) : String
    stripped = String::Builder.new(chars.size)
    index = 0
    while index < chars.size
      char = chars[index]
      if char == '-' && comment_start?(chars, index)
        finish = skip_comment(chars, index, chars.size)
        append_mask(stripped, chars, index, finish)
      elsif char == '[' && long_bracket_start?(chars, index)
        finish = skip_long_bracket(chars, index, chars.size)
        append_mask(stripped, chars, index, finish, keep_strings ? "" : "[[]]")
      elsif char == '"' || char == '\''
        finish = skip_short_string(chars, index, chars.size)
        if keep_strings
          while index < finish
            stripped << chars[index]
            index += 1
          end
        else
          append_mask(stripped, chars, index, finish, char == '"' ? %("") : "''")
        end
      else
        stripped << char
        index += 1
        next
      end
      index = finish
    end
    stripped.to_s
  end

  private def add_function_body(bodies : Hash(String, FunctionBody),
                                name : String,
                                body : Tuple(String, Int32),
                                file_path : String)
    body_text, start_line = body
    body_info = {body: body_text, path: file_path, start_line: start_line}
    bodies[name] ||= body_info
    short_name = name.split(/[.:]/).last
    bodies[short_name] ||= body_info
  end

  private def scan_moonscript_line(line : String, file_path : String, line_number : Int32, entries : Array(Entry))
    candidates = [] of Tuple(Int32, String)

    scan_candidates(line, RECEIVER_CALL_REGEX, candidates)
    scan_candidates(line, SELF_CALL_REGEX, candidates)
    scan_candidates(line, BARE_CALL_REGEX, candidates)
    scan_candidates(line, COMMAND_CALL_REGEX, candidates)

    candidates.sort_by! { |position, _| position }
    candidates.each do |_, raw|
      name = normalize_name(raw)
      entries << {name, file_path, line_number} unless skip_callee?(name, true)
    end
  end

  private def normalize_name(name : String) : String
    return name unless name.matches?(/[\s\\:@]/)
    normalized = name.gsub(/\s+/, "").tr("\\:", "..")
    normalized.starts_with?("@") ? "self.#{normalized[1..]}" : normalized
  end

  private def skip_callee?(name : String, moonscript : Bool) : Bool
    if dot = name.byte_index('.')
      return STANDARD_LIB_ROOTS.includes?(name.byte_slice(0, dot))
    end
    RESERVED.includes?(name) || (moonscript && MOONSCRIPT_RESERVED.includes?(name))
  end

  # The index already masks comments and strings. Return only code in the
  # callback's own scope, even if more callbacks follow in the same call.
  def callback_code(mask : Array(Char), function_index : Int32, body_start : Int32, limit : Int32) : String?
    finish = matching_function_end(mask, function_index, limit)
    return unless finish && finish >= body_start
    strip_nested_function_bodies(mask, body_start, finish)
  end

  private def strip_nested_function_bodies(chars : Array(Char), index = 0, limit = chars.size) : String
    stripped = String::Builder.new(limit - index)

    while index < limit
      if function_keyword_at?(chars, index)
        finish = if function_end = matching_function_end(chars, index, limit)
                   function_end + "end".size
                 else
                   Math.min(index + "function".size, limit)
                 end
        append_mask(stripped, chars, index, finish)
        index = finish
        next
      end

      stripped << chars[index]
      index += 1
    end

    stripped.to_s
  end

  private def function_body_start(chars : Array(Char), function_index : Int32, limit : Int32) : Int32
    paren_index = find_char(chars, '(', function_index, limit)
    return function_index + "function".size unless paren_index

    close_index = find_matching_delimiter(chars, paren_index, '(', ')', limit)
    return close_index + 1 if close_index

    function_index + "function".size
  end

  def function_end_at(chars : Array(Char), index : Int32, limit : Int32) : Int32?
    matching_function_end(chars, index, limit) if function_keyword_at?(chars, index)
  end

  private def matching_function_end(chars : Array(Char), function_index : Int32, limit : Int32) : Int32?
    depth = 0
    index = function_index

    while index < limit && index < chars.size
      if comment_start?(chars, index)
        index = skip_comment(chars, index, limit)
        next
      elsif long_bracket_start?(chars, index)
        index = skip_long_bracket(chars, index, limit)
        next
      elsif chars[index] == '"' || chars[index] == '\''
        index = skip_short_string(chars, index, limit)
        next
      elsif identifier_start?(chars[index])
        start = index
        index = identifier_end(chars, start, limit)
        # Every for/while loop has a do, so count only the do. This also
        # handles standalone do blocks inside the loop's iterator expression.
        case chars[start]
        when 'f'
          depth += 1 if token_is?(chars, start, index, "function")
        when 'i'
          depth += 1 if token_is?(chars, start, index, "if")
        when 'd'
          depth += 1 if token_is?(chars, start, index, "do")
        when 'r'
          depth += 1 if token_is?(chars, start, index, "repeat")
        when 'e'
          if token_is?(chars, start, index, "end")
            depth -= 1
            return start if depth == 0
          end
        when 'u'
          depth -= 1 if depth > 1 && token_is?(chars, start, index, "until")
        end
        next
      end

      index += 1
    end

    nil
  end

  private def find_keyword(chars : Array(Char), keyword : String, start_index : Int32, limit : Int32) : Int32?
    index = start_index

    while index < limit && index < chars.size
      if comment_start?(chars, index)
        index = skip_comment(chars, index, limit)
        next
      elsif long_bracket_start?(chars, index)
        index = skip_long_bracket(chars, index, limit)
        next
      elsif chars[index] == '"' || chars[index] == '\''
        index = skip_short_string(chars, index, limit)
        next
      elsif identifier_start?(chars[index])
        token_start = index
        index = identifier_end(chars, index, limit)
        return token_start if token_is?(chars, token_start, index, keyword)
        next
      end

      index += 1
    end

    nil
  end

  private def find_char(chars : Array(Char), target : Char, start_index : Int32, limit : Int32) : Int32?
    index = start_index

    while index < limit && index < chars.size
      if comment_start?(chars, index)
        index = skip_comment(chars, index, limit)
        next
      elsif long_bracket_start?(chars, index)
        index = skip_long_bracket(chars, index, limit)
        next
      elsif chars[index] == '"' || chars[index] == '\''
        index = skip_short_string(chars, index, limit)
        next
      end

      return index if chars[index] == target

      index += 1
    end

    nil
  end

  # The block walkers only need keyword comparisons. Avoid allocating an
  # array slice and a string for every identifier in a function body.
  private def identifier_end(chars : Array(Char), start : Int32, limit : Int32) : Int32
    cursor = start + 1
    while cursor < limit && cursor < chars.size && identifier_part?(chars[cursor])
      cursor += 1
    end
    cursor
  end

  private def token_is?(chars : Indexable(Char), start : Int32, finish : Int32, token : String) : Bool
    return false unless finish - start == token.size
    token.each_char_with_index do |char, offset|
      return false unless chars[start + offset] == char
    end
    true
  end

  def function_keyword_at?(chars : Indexable(Char), index : Int32) : Bool
    return false if index < 0
    finish = index + "function".size
    return false unless chars[index]? == 'f' && finish <= chars.size
    return false if index > 0 && identifier_part?(chars[index - 1])
    token_is?(chars, index, finish, "function") && !identifier_part?(chars[finish]? || '\0')
  end

  private def line_break?(char : Char) : Bool
    char == '\n' || char == '\r'
  end

  private def lua_line_number(chars : Array(Char), limit : Int32) : Int32
    line = 1
    i = 0
    while i < limit
      char = chars[i]
      if line_break?(char)
        other = char == '\n' ? '\r' : '\n'
        i += 1 if chars[i + 1]? == other
        line += 1 if i < limit
      end
      i += 1
    end
    line
  end

  private def comment_start?(chars : Array(Char), index : Int32) : Bool
    index + 1 < chars.size && chars[index] == '-' && chars[index + 1] == '-'
  end

  private def skip_comment(chars : Array(Char), index : Int32, limit : Int32) : Int32
    if index + 2 < limit && long_bracket_start?(chars, index + 2)
      skip_long_bracket(chars, index + 2, limit)
    else
      cursor = index
      while cursor < limit && cursor < chars.size && !line_break?(chars[cursor])
        cursor += 1
      end
      cursor
    end
  end

  private def long_bracket_start?(chars : Array(Char), index : Int32) : Bool
    !!long_bracket_equals(chars, index)
  end

  def long_bracket_equals(chars : Array(Char), index : Int32) : Int32?
    return unless index < chars.size && chars[index] == '['

    cursor = index + 1
    equals = 0
    while cursor < chars.size && chars[cursor] == '='
      equals += 1
      cursor += 1
    end

    return equals if cursor < chars.size && chars[cursor] == '['
    nil
  end

  private def skip_long_bracket(chars : Array(Char), index : Int32, limit : Int32) : Int32
    long_bracket_end(chars, index, limit) || limit
  end

  def long_bracket_end(chars : Array(Char), index : Int32, limit : Int32) : Int32?
    equals = long_bracket_equals(chars, index) || return

    cursor = index + equals + 2
    while cursor < limit && cursor < chars.size
      if chars[cursor] == ']'
        close_cursor = cursor + 1
        seen_equals = 0
        while close_cursor < chars.size && chars[close_cursor] == '='
          seen_equals += 1
          close_cursor += 1
        end
        return close_cursor + 1 if seen_equals == equals && close_cursor < chars.size && chars[close_cursor] == ']'
      end
      cursor += 1
    end

    nil
  end

  private def append_mask(builder : String::Builder, chars : Array(Char),
                          index : Int32, finish : Int32, placeholder : String = "")
    pos = 0
    while index < finish && pos < placeholder.bytesize
      char = chars[index]
      if line_break?(char)
        builder.write_byte(char.ord.to_u8)
      else
        builder.write_byte(placeholder.byte_at(pos))
        pos += 1
      end
      index += 1
    end
    while index < finish
      char = chars[index]
      builder.write_byte(line_break?(char) ? char.ord.to_u8 : ' '.ord.to_u8)
      index += 1
    end
  end

  private def line_start_for(chars : Array(Char), index : Int32) : Int32
    cursor = index
    while cursor > 0 && chars[cursor - 1] != '\n'
      cursor -= 1
    end
    cursor
  end

  private def line_end_for(chars : Array(Char), index : Int32) : Int32
    cursor = index
    while cursor < chars.size && chars[cursor] != '\n'
      cursor += 1
    end
    cursor
  end

  private def indentation_at(chars : Array(Char), line_start : Int32) : Int32
    cursor = line_start
    indent = 0
    while cursor < chars.size
      case chars[cursor]
      when ' '
        indent += 1
      when '\t'
        indent += 2
      else
        break
      end
      cursor += 1
    end
    indent
  end
end
