require "./php_calls"
require "../utils/char_offsets"

# Literal keys read by PHP scripts and framework handlers. Code slices and
# their offsets refer to the same lexer, including switch case bodies.
module Noir::PhpInput
  # Match a complete PHP string, respecting escapes and the opposite quote.
  KEY = /[bB]?(?:'(?:[^'\\]++|\\[\s\S])*+'|"(?:[^"\\]++|\\[\s\S])*+")/m.source
  # Ignore a plain assignment target. Comparisons, array keys (=>), compound
  # assignments and ??= still read the value.
  READ                = /(?!\s*=(?![=>]))/.source
  INPUT_SOURCES       = /GET|POST|REQUEST|SERVER|COOKIE|FILES/.source
  INPUT_NAME_RE       = /\$_(?:#{INPUT_SOURCES})\b|\$GLOBALS\b|(?i:\bfilter_(?:input(?:_array)?|has_var)\b)/
  INPUT_ARRAY         = /\$(?:_(#{INPUT_SOURCES})|GLOBALS\s*\[\s*['"]_(#{INPUT_SOURCES})['"]\s*\])/.source
  SUPERGLOBAL_READ_RE = /(?<!\$)#{INPUT_ARRAY}\s*\[\s*(#{KEY})\s*\]#{READ}/
  COMPLEX_INPUT_RE    = /(?<!\$)#{INPUT_ARRAY}\s*\[/
  INPUT_ARRAY_RE      = /\A#{INPUT_ARRAY}\z/
  INPUT_CALL_RE       = /\b(?:array_key_exists|key_exists|filter_input_array|(unset))\s*\(/i
  FILTER_NAME_RE      = /\bfilter_(?:input|has_var)\b/i
  FILTER_TYPE         = /\\?INPUT_(GET|POST|SERVER|COOKIE)/.source
  ARRAY_TYPE_RE       = /\A#{FILTER_TYPE}\z/

  FILTER_READ_RE = /\b(?i:filter_input|filter_has_var)\b(?=\s*\()(?:\s*\(\s*(?:
    (?:(?:input_)?type\s*:\s*)?#{FILTER_TYPE}\s*,\s*(?:var_name\s*:\s*)?(#{KEY})
    | var_name\s*:\s*(#{KEY})\s*,\s*(?:input_)?type\s*:\s*#{FILTER_TYPE}
  )\s*(?=[,)]))?/x

  private def input_function?(masked : Array(Char), pos : Int32) : Bool
    return false if pos > 0 && masked[pos - 1] == '$'
    if pos > 0 && masked[pos - 1] == '\\'
      pos -= 1
      if pos > 0
        prev = masked[pos - 1]
        return false if prev == '\\' || prev == '_' || prev.ascii_alphanumeric? || prev.ord >= 128
      end
    end
    while pos > 0 && masked[pos - 1].ascii_whitespace?
      pos -= 1
    end
    if pos >= 3 && masked[pos - 3].downcase(:ascii) == 'n' &&
       masked[pos - 2].downcase(:ascii) == 'e' && masked[pos - 1].downcase(:ascii) == 'w'
      prev = masked[pos - 4]? if pos > 3
      return false unless prev && (prev == '_' || prev.ascii_alphanumeric? || prev.ord >= 128)
    end
    true
  end

  # A dynamic property or static field can have a superglobal's spelling.
  private def member_access?(masked : Array(Char), pos : Int32) : Bool
    while pos > 0 && masked[pos - 1].ascii_whitespace?
      pos -= 1
    end
    pos >= 2 && ((masked[pos - 2] == ':' && masked[pos - 1] == ':') ||
      (masked[pos - 2] == '-' && masked[pos - 1] == '>'))
  end

  # Matches are ordered. Walk the UTF-8 prefix at most once per scan,
  # without a file-sized byte-to-character table for a handful of keys.
  private def input_matches(code : String, pattern : Regex, offset : Int32, ascii_pattern : Regex? = nil, & : Regex::MatchData, Int32, Int32 ->) : Nil
    ascii = code.ascii_only?
    pattern = ascii_pattern if ascii && ascii_pattern
    bytes = code.to_slice
    cursor = 0
    pos = offset
    code.scan(pattern) do |match|
      first, last = match.byte_begin(0), match.byte_end(0)
      if ascii
        yield match, offset + first, offset + last
      else
        # Count UTF-8 leading bytes. Matches always start and end at
        # character boundaries, and no code point needs decoding.
        while cursor < first
          pos += 1 unless (bytes[cursor] & 0xc0) == 0x80
          cursor += 1
        end
        start = pos
        while cursor < last
          pos += 1 unless (bytes[cursor] & 0xc0) == 0x80
          cursor += 1
        end
        yield match, start, pos
      end
    end
  end

  protected def each_superglobal_read(code : String, lexer : Noir::PhpLexer, offset : Int32 = 0,
                                      parser : Noir::PhpBlockParser? = nil, & : String, String ->) : Nil
    # Only matches in this slice participate, even when the shared parser
    # also sees the other handlers of a switch.
    deleted = nil
    has_calls = code.includes?('(')
    if has_calls
      input_matches(code, INPUT_CALL_RE, offset) do |match, start, stop|
        next unless lexer.in_code?(start)
        next if member_access?(lexer.masked, start)
        next if start > 0 && lexer.masked[start - 1] == '$'
        tree = parser ||= Noir::PhpBlockParser.new(lexer)
        if match[1]? # unset
          targets = deleted ||= {} of Int32 => Int32
          tree.array_entries(stop - 1).try &.each do |entry|
            targets[entry.value.begin] = entry.value.end
          end
        else
          call = tree.calls.bsearch { |candidate| candidate.start >= start }
          next unless call && call.start == start && tree.function_start(call)
          input_call_keys(tree, call) { |source, name| yield source, name }
        end
      end
    end
    masked = lexer.masked
    input_matches(code, SUPERGLOBAL_READ_RE, offset) do |match, start, stop|
      next unless masked[start]? == '$'
      next if member_access?(masked, start)
      # In $a['outer'][$_GET['index']] = ... the outer key is written
      # but any input inside the subscript is still read independently.
      pos = skip_input_space(masked, stop)
      if masked[pos]? == '['
        tree = parser ||= Noir::PhpBlockParser.new(lexer)
        stop = subscript_read_end(tree, pos) || next
      end
      next if deleted.try(&.[start]?) == stop
      # Slice the key once, without allocating the enclosing quoted token.
      first = match.byte_begin(3)
      first += 1 if code.byte_at(first).in?(66, 98)
      key = code.byte_slice(first + 1, match.byte_end(3) - first - 2)
      if name = decode_input_name(key, code.byte_at(first) == '\''.ord ? "'" : "\"")
        yield match[1]? || match[2], name
      end
    end
    # Keep the common single-token read on the regex fast path. Only a
    # compound literal key needs balanced expression boundaries.
    if has_calls || code.includes?('.')
      input_matches(code, COMPLEX_INPUT_RE, offset) do |match, start, stop|
        next unless masked[start]? == '$'
        next if member_access?(masked, start)
        first = stop
        while first < masked.size
          if lexer.source_char(first).ascii_whitespace?
            first += 1
          elsif (token = lexer.span_at(first)) && token[0] == :comment
            first = token[2]
          else
            break
          end
        end
        token = lexer.span_at(first)
        compound = token && token[0] == :string && masked[skip_input_space(masked, token[2])]? == '.'
        next unless compound || masked[first]? == '('
        tree = parser ||= Noir::PhpBlockParser.new(lexer)
        close = tree.close_of(stop - 1) || next
        name = input_literal(tree, first...close) || next
        finish = close + 1
        after = skip_input_space(masked, finish)
        if masked[after]? == '['
          finish = subscript_read_end(tree, after) || next
        else
          next if masked[after]? == '=' && !masked[after + 1]?.in?('=', '>')
        end
        next if deleted.try(&.[start]?) == finish
        yield match[1]? || match[2], name
      end
    end
    return unless has_calls
    input_matches(code, FILTER_READ_RE, offset) do |match, start, _|
      next unless lexer.in_code?(start)
      next if member_access?(masked, start)
      next unless input_function?(masked, start)
      if source = match[1]? || match[4]?
        if name = literal_input_name(match[2]? || match[3])
          yield source, name
        end
        next
      end
      tree = parser ||= Noir::PhpBlockParser.new(lexer)
      call = tree.calls.bsearch { |candidate| candidate.start >= start }
      next unless call && call.start == start && tree.function_start(call)
      input_call_keys(tree, call) { |source, name| yield source, name }
    end
  end

  # Called at the first nested bracket. A simple array write can create
  # its parent, whereas assigning through -> needs the parent object.
  private def subscript_read_end(tree : Noir::PhpBlockParser, pos : Int32) : Int32?
    masked = tree.lexer.masked
    stop = pos
    while masked[pos]? == '[' && (close = tree.close_of(pos))
      stop = close + 1
      pos = skip_input_space(masked, stop)
    end
    return if masked[pos]? == '=' && !masked[pos + 1]?.in?('=', '>')
    stop
  end

  private def skip_input_space(masked : Array(Char), pos : Int32) : Int32
    while masked[pos]?.try(&.ascii_whitespace?)
      pos += 1
    end
    pos
  end

  private def input_call_keys(parser : Noir::PhpBlockParser, call : Noir::PhpBlockParser::Call, & : String, String ->) : Nil
    if call.name.downcase == "filter_input_array"
      type = call.argument(0, "type") || return
      source = ARRAY_TYPE_RE.match(parser.text(parser.ungroup(type))) || return
      # Only the outer definition keys are request fields. Inner arrays
      # contain filter configuration such as flags and default values.
      parser.entries(call.argument(1, "options")).each do |entry|
        if name = input_literal(parser, entry.key)
          yield source[1], name
        end
      end
    elsif call.name.downcase.in?("filter_input", "filter_has_var")
      type = call.argument(0, "type", "input_type") || return
      source = ARRAY_TYPE_RE.match(parser.text(parser.ungroup(type))) || return
      if name = input_literal(parser, call.argument(1, "var_name"))
        yield source[1], name
      end
    else
      array = call.argument(1, "array") || return
      source = INPUT_ARRAY_RE.match(parser.text(parser.ungroup(array))) || return
      if name = input_literal(parser, call.argument(0, "key"))
        yield source[1]? || source[2], name
      end
    end
  end

  private def input_literal(parser : Noir::PhpBlockParser, span : Noir::PhpBlockParser::Span?) : String?
    return unless span
    parser.route_literal(span, interpolation: false)
  end

  private def literal_input_name(token : String) : String?
    first = token.byte_at(0).in?(66, 98) ? 1 : 0
    quote = token.byte_at(first) == 39 ? "'" : "\""
    decode_input_name(token.byte_slice(first + 1, token.bytesize - first - 2), quote)
  end

  private def decode_input_name(name : String, quote : String) : String?
    return unless static_php_input_name?(name, quote)
    # Regex subjects were already validated; only escape decoding can
    # introduce new binary bytes into this token.
    return name unless name.includes?('\\')
    PhpString.decode_utf8(name, quote == "'" ? '\'' : '"')
  end

  # PHP interpolates `$name` and `{$name}` only in double-quoted strings.
  # Such a read is not a literal input name; single-quoted names remain
  # static even when they contain a dollar sign.
  protected def static_php_input_name?(name : String, quote : String) : Bool
    quote != "\"" || !PhpString.interpolated?(name)
  end

  # First-level keys read off `json_vars` in `code`, in first-seen order:
  # `$data['orderId']` (array style) or `$json->orderId` (object style).
  # `$data['customer']['email']` is the `customer` key, and a method call
  # (`$json->toArray()`) is not a key. Scan once for any variable access;
  # compiling and running a separate whole-source regex for each decoded
  # variable made large handlers scale with both file size and variable count.
  STATIC_KEY           = /(?:#{KEY})(?:\s*\.\s*(?:#{KEY}))*/.source
  SINGLE_KEY_RE        = /\A(?:#{KEY})\z/
  JSON_ACCESS          = /(?:\[\s*(#{STATIC_KEY})\s*\]|\??->\s*(?:([A-Za-z_\x{80}-\x{10ffff}][\w\x{80}-\x{10ffff}]*)|\{\s*(#{STATIC_KEY})\s*\})(?!\w|\s*\())#{READ}/.source
  PHP_JSON_KEY_READ_RE = /(?<!\$)\$([\w\x{80}-\x{10ffff}]+)\s*#{JSON_ACCESS}/

  PHP_JSON_KEY_READ_RE_ASCII = Regex.new(PHP_JSON_KEY_READ_RE.source.gsub("\\x{80}-\\x{10ffff}", ""))

  private def json_access_name(match : Regex::MatchData) : String?
    if name = match[3]?
      return name
    end
    token = match[2]? || match[4]
    return literal_input_name(token) if token.matches?(SINGLE_KEY_RE)
    parser = Noir::PhpBlockParser.new(token, php_mode: true)
    parser.route_literal(0...token.size, interpolation: false)
  end

  protected def php_json_keys(code : String, json_vars : Array(String), lexer : Noir::PhpLexer, offset : Int32 = 0) : Array(String)
    return [] of String if json_vars.empty?

    keys_by_variable = {} of String => Set(String)
    json_vars.each { |variable| keys_by_variable[variable] = Set(String).new }
    input_matches(code, PHP_JSON_KEY_READ_RE, offset, PHP_JSON_KEY_READ_RE_ASCII) do |m, pos, _|
      keys = keys_by_variable[m[1]]? || next
      next unless lexer.masked[pos]? == '$'
      next if member_access?(lexer.masked, pos)
      name = json_access_name(m)
      keys << name if name
    end

    # Keep the established variable order (and each variable's source
    # order), even when reads from decoded values are interleaved.
    keys = Set(String).new
    keys_by_variable.each_value { |names| keys.concat(names) }
    keys.to_a
  end
end
