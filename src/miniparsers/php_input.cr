require "./php_calls"
require "../utils/char_offsets"

# Literal keys read by PHP scripts and framework handlers. Code slices and
# their offsets refer to the same lexer, including switch case bodies.
module Noir::PhpInput
  # Match a complete PHP string, respecting escapes and the opposite quote.
  KEY = /'(?:[^'\\]++|\\.)++'|"(?:[^"\\]++|\\.)++"/m.source
  # Ignore a plain assignment target. Comparisons, array keys (=>), compound
  # assignments and ??= still read the value.
  READ                = /(?!\s*=(?![=>]))/.source
  SUPERGLOBAL_READ_RE = /(?<!\$)\$_(GET|POST|REQUEST|SERVER|COOKIE|FILES)\s*\[\s*(#{KEY})\s*\]#{READ}/
  FILTER_NAME_RE      = /\bfilter_(?:input|has_var)\b/i
  FILTER_TYPE         = /\\?INPUT_(GET|POST|SERVER|COOKIE)/.source
  # The key must occupy the entire argument. PHP 8 allows the two
  # named arguments in either order.
  FILTER_READ_RE = /
    (?<![\w$\\])\\?(?i:filter_input|filter_has_var)\s*\(\s*
    (?:
      (?:(?:input_)?type\s*:\s*)?#{FILTER_TYPE}\s*,\s*(?:var_name\s*:\s*)?(#{KEY})
      |
      var_name\s*:\s*(#{KEY})\s*,\s*(?:input_)?type\s*:\s*#{FILTER_TYPE}
    )\s*(?=[,)])
  /x

  # A dynamic property or static field can have a superglobal's spelling.
  private def member_access?(masked : Array(Char), pos : Int32) : Bool
    while pos > 0 && masked[pos - 1].ascii_whitespace?
      pos -= 1
    end
    pos >= 2 && ((masked[pos - 2] == ':' && masked[pos - 1] == ':') ||
      (masked[pos - 2] == '-' && masked[pos - 1] == '>'))
  end

  protected def each_superglobal_read(code : String, lexer : Noir::PhpLexer, offset : Int32 = 0, & : String, String ->) : Nil
    # MatchData#begin repeatedly counts the entire UTF-8 prefix. ASCII
    # handlers need no index at all.
    offsets = Noir::CharOffsets.new(code) unless code.ascii_only?
    code.scan(SUPERGLOBAL_READ_RE) do |m|
      pos = offset + (offsets ? offsets.begin(m) : m.byte_begin(0))
      next unless lexer.masked[pos]? == '$'
      next if member_access?(lexer.masked, pos)
      if name = literal_input_name(m[2])
        yield m[1], name
      end
    end
    return unless code.matches?(FILTER_NAME_RE)
    code.scan(FILTER_READ_RE) do |m|
      pos = offset + (offsets ? offsets.begin(m) : m.byte_begin(0))
      next unless lexer.in_code?(pos)
      next if member_access?(lexer.masked, pos)
      if name = literal_input_name(m[2]? || m[3])
        yield m[1]? || m[4], name
      end
    end
  end

  private def literal_input_name(token : String) : String?
    quote = token.starts_with?("'") ? "'" : "\""
    name = token.byte_slice(1, token.bytesize - 2)
    return unless static_php_input_name?(name, quote)
    return name unless name.includes?('\\')
    escapes = quote == "'" ? /\\['\\]/ : /\\["\\$]/
    name.gsub(escapes, &.byte_slice(1, 1))
  end

  # PHP interpolates `$name` and `{$name}` only in double-quoted strings.
  # Such a read is not a literal input name; single-quoted names remain
  # static even when they contain a dollar sign.
  protected def static_php_input_name?(name : String, quote : String) : Bool
    return true unless quote == "\""

    bytes = name.to_slice
    bytes.each_with_index do |byte, index|
      next unless byte == '$'.ord.to_u8
      following = bytes[index + 1]?
      next unless following == '{'.ord.to_u8 || following == '_'.ord.to_u8 ||
                  (following && ((following >= 65_u8 && following <= 90_u8) ||
                  (following >= 97_u8 && following <= 122_u8) || following >= 128_u8))

      slashes = 0
      cursor = index - 1
      while cursor >= 0 && bytes[cursor] == '\\'.ord.to_u8
        slashes += 1
        cursor -= 1
      end
      return false if slashes.even?
    end
    true
  end

  # First-level keys read off `json_vars` in `code`, in first-seen order:
  # `$data['orderId']` (array style) or `$json->orderId` (object style).
  # `$data['customer']['email']` is the `customer` key, and a method call
  # (`$json->toArray()`) is not a key. Scan once for any variable access;
  # compiling and running a separate whole-source regex for each decoded
  # variable made large handlers scale with both file size and variable count.
  PHP_JSON_KEY_READ_RE = /(?<!\$)\$(\w+)\s*(?:\[\s*(#{KEY})\s*\]|\??->\s*([A-Za-z_]\w*)(?!\w|\s*\())#{READ}/

  protected def php_json_keys(code : String, json_vars : Array(String), lexer : Noir::PhpLexer, offset : Int32 = 0) : Array(String)
    return [] of String if json_vars.empty?

    keys_by_variable = {} of String => Set(String)
    json_vars.each { |variable| keys_by_variable[variable] = Set(String).new }
    offsets = Noir::CharOffsets.new(code) unless code.ascii_only?
    code.scan(PHP_JSON_KEY_READ_RE) do |m|
      keys = keys_by_variable[m[1]]? || next
      pos = offset + (offsets ? offsets.begin(m) : m.byte_begin(0))
      next unless lexer.masked[pos]? == '$'
      next if member_access?(lexer.masked, pos)
      name = m[3]? || literal_input_name(m[2])
      keys << name if name
    end

    # Keep the established variable order (and each variable's source
    # order), even when reads from decoded values are interleaved.
    keys = Set(String).new
    keys_by_variable.each_value { |names| keys.concat(names) }
    keys.to_a
  end

  # Actual stream reads, in source order, let a switch case infer POST
  # without treating a quoted example of the stream URI as an input.
  record Body, variables : Array(String), positions : Array(Int32) do
    def read_in?(span : Range(Int32, Int32)) : Bool
      pos = positions.bsearch { |start| start >= span.begin }
      !!pos && pos < span.end
    end
  end

  def self.body(parser : Noir::PhpBlockParser) : Body
    inputs = Set(Noir::PhpBlockParser::Span).new
    positions = [] of Int32
    raw = {} of String => Int32
    json = Set(String).new
    # Inner calls precede their enclosing decode in this traversal. Account
    # for the optional leading backslash in both arguments and assignments.
    parser.calls.reverse_each do |call|
      start = parser.function_start(call) || next
      name = call.name.downcase
      if name.in?("file_get_contents", "fopen", "readfile", "file") && parser.literal(call.argument(0, "filename")) == "php://input"
        positions << start
        # Only file_get_contents returns the whole body as a string.
        next unless name == "file_get_contents"
      else
        # A wrapper such as trim(file_get_contents(...)).
        next if inputs.empty?
        arg = call.argument(0, "json", "string") || next
        next unless inputs.includes?(arg)
      end
      inputs << (start...call.stop)
      if var = parser.binding_at(start)
        if name == "json_decode"
          json << var
        else
          raw["$#{var}"] = call.stop
        end
      end
    end

    unless raw.empty?
      parser.calls.each do |call|
        next unless call.name.compare("json_decode", case_insensitive: true) == 0
        start = parser.function_start(call) || next
        input = call.argument(0, "json") || next
        assigned = raw[parser.text(input)]? || next
        next if assigned > start
        parser.binding_at(start).try { |var| json << var }
      end
    end
    Body.new(json.to_a, positions.reverse!)
  end
end
