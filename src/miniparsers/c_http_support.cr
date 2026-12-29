require "../models/endpoint"
require "./cpp_callee_extractor"
require "../utils/top_level_split"

# Shared parsing for the C embedded HTTP servers (Mongoose, CivetWeb,
# libmicrohttpd). C has no route DSL: a URI is a string literal handed to a
# registration call, or compared against the request URI inside one big
# handler, and a handler is a plain function. These helpers resolve those
# literals (including `#define NAME "/path"`), find a handler's body, and
# read the method and parameter evidence out of it. Offsets are bytes, as in
# `CppCalleeExtractor`.
module Noir::CHttpSupport
  extend self

  # `#define NAME "/p"` (or `PREFIX "/p"` or `ALIAS`), `static const char NAME[] = "/p";`,
  # `const char *NAME = "/p";`, `char const *NAME = "/p";`
  DEFINE_RE = /#[ \t]*define[ \t]+([A-Za-z_]\w*)[ \t]+([^\r\n]+)|\b(?:const\s+char|char\s+const)\s*(?:\*\s*(?:const\s+)?)?([A-Za-z_]\w*)\s*(?:\[\s*\d*\s*\])?\s*=\s*((?:[ \t]*+(?:"(?:[^"\\\r\n]|\\.)*+"|[A-Za-z_]\w*+))++)\s*;/
  # Possessive throughout: a long identifier must not be re-split into
  # shorter adjacent "identifiers" when the match fails.
  STRING_EXPR = /\A(?:\s*+(?:"(?:[^"\\]|\\.)*+"|[A-Za-z_]\w*+))++\s*+\z/
  STRING_PART = /"((?:[^"\\]|\\.)*)"|([A-Za-z_]\w*)/
  # `strcmp(ri->request_method, "POST")`, `mg_match(hm->method, mg_str("POST"), NULL)`,
  # `strcmp("GET", method)`, `strcmp(method, MHD_HTTP_METHOD_POST)`, `method == "POST"`.
  # Negated compares count too: `if (0 != strcmp(method, "GET")) return MHD_NO;` is
  # how a handler says it only serves GET.
  METHOD_RE = /(?:\b|_)method\b(?:\s*\.\s*(?:buf|ptr)\b)?\s*(?:,|[!=]=)\s*(?:(?:mg_str(?:_s|_n)?|mg_mk_str|MG_STR|std::string)\s*\(\s*)?"(GET|POST|PUT|DELETE|PATCH|HEAD|OPTIONS)"|"(GET|POST|PUT|DELETE|PATCH|HEAD|OPTIONS)"\s*(?:,|[!=]=)\s*[&\w>.\-]*(?:\b|_)method\b|MHD_HTTP_METHOD_(GET|POST|PUT|DELETE|PATCH|HEAD|OPTIONS)\b/
  # Mongoose `mg_http_get_var(&hm->query, "q", ...)` and CivetWeb
  # `mg_get_var(qs, len, "q", ...)`: the source buffer says query vs form.
  VAR_RE   = /\bmg_(?:http_get_var|get_http_var|http_var|get_var2?)\s*\(\s*([^,]*),(?:[^,"]*,)?\s*(?:(?:mg_str(?:_s)?|mg_mk_str|MG_STR)\s*\(\s*)?"([^"]+)"/
  NAMED_RE = [
    {/\bgetParam\s*\(\s*(?:[^,"]*,){1,2}\s*"([^"]+)"/, "query"},
    {/\b(?:mg_http_get_header(?:_var)?|mg_get_http_header|mg_get_header|getHeader)\s*\(\s*[^,]*,\s*(?:(?:mg_str(?:_s)?|mg_mk_str|MG_STR)\s*\(\s*)?"([^"]+)"/, "header"},
    {/\b(?:mg_get_cookie|getCookie)\s*\(\s*[^,]*,\s*"([^"]+)"/, "cookie"},
    {/\bmg_json_get\w*\s*\(\s*[^,]*,\s*"\$\.([A-Za-z_][\w-]*)/, "json"},
    {/\bcJSON_GetObjectItem(?:CaseSensitive)?\s*\(\s*[^,]*,\s*"([^"]+)"/, "json"},
  ]
  MHD_VALUE_RE     = /\bMHD_lookup_connection_value(?:_n)?\s*\(\s*[^,]*,\s*MHD_(GET_ARGUMENT|HEADER|COOKIE|POSTDATA)_KIND\s*,\s*((?:"(?:[^"\\]|\\.)*"|[^",)])+)/
  MHD_POST_PROC_RE = /\bMHD_create_post_processor\s*\(\s*[^,]*,\s*[^,]*,\s*&?\s*([A-Za-z_]\w*)/
  MHD_POST_KEY_RE  = /\bstrn?(?:case)?cmp\s*\(\s*(?:key\s*,\s*"([^"]+)"|"([^"]+)"\s*,\s*key\b)/
  MHD_KINDS        = {"GET_ARGUMENT" => "query", "HEADER" => "header", "COOKIE" => "cookie", "POSTDATA" => "form"}
  CALL_RE          = /(?<![\w.>])([A-Za-z_]\w*)\s*\(/
  # The function in a handler argument: `fn`, `&fn`, `(Cast) &fn`, and
  # Mongoose 6's `fn MG_UD_ARG(NULL)`.
  HANDLER_NAME = /\A(?:\([^()]*\)\s*)?&?\s*([A-Za-z_]\w*)/

  record FunctionSpan, start : Int32, stop : Int32, open_paren : Int32

  # Comment-stripped source with lazily populated constants, newline offsets,
  # and single-pass free-function definition index.
  class Unit
    getter source : String

    @defines : Hash(String, String)? = nil
    @newlines : Array(Int32)? = nil
    @function_index : Hash(String, FunctionSpan)? = nil
    @statement_boundaries : Array(Int32)? = nil
    @bodies : Hash(String, Tuple(String, Int32)?)? = nil

    def initialize(@source : String)
    end

    def defines : Hash(String, String)
      @defines ||= begin
        defs = {} of String => String
        CHttpSupport.each_code_match(@source, DEFINE_RE) { |m| m[1]? ? (defs[m[1]] = m[2]) : (defs[m[3]] = m[4]) }
        defs
      end
    end

    def newlines : Array(Int32)
      @newlines ||= begin
        lines = [] of Int32
        ptr = @source.to_unsafe
        size = @source.bytesize
        i = 0
        while i < size
          lines << i if ptr[i] == '\n'.ord.to_u8
          i += 1
        end
        lines
      end
    end

    def function_index : Hash(String, FunctionSpan)
      @function_index ||= CHttpSupport.index_functions(@source)
    end

    def bodies : Hash(String, Tuple(String, Int32)?)
      @bodies ||= {} of String => Tuple(String, Int32)?
    end

    # Byte offset after the preceding code-level `{`, `}`, or `;`. The same
    # handler may contain many URI comparisons, so index boundaries once
    # instead of walking backward from every comparison.
    def statement_start_before(byte_offset : Int32) : Int32
      boundaries = @statement_boundaries ||= begin
        starts = [0]
        CHttpSupport.each_code_match(@source, /[{};]/) { |match| starts << match.byte_end(0) }
        starts
      end
      index = boundaries.bsearch_index { |start| start > byte_offset } || boundaries.size
      boundaries[index - 1]? || 0
    end
  end

  def unit(content : String) : Unit
    stripped = CppCalleeExtractor.strip_comments(content)
    Unit.new(strip_disabled_blocks(stripped))
  end

  CONDITIONAL_RE  = /^[ \t]*#[ \t]*(if|ifdef|ifndef|elif|elifdef|elifndef|else|endif)\b([^\r\n]*)/m
  INTEGER_LITERAL = /\A(0x[0-9a-f]+|0b[01]+|[0-9]+)(?:u(?:ll?)?|ll?u?)?\z/i

  private def unsigned_literal(value : String) : UInt64?
    digits = value.match(INTEGER_LITERAL).try(&.[1]) || return
    case
    when digits.starts_with?("0x") || digits.starts_with?("0X") then digits.byte_slice(2).to_u64?(16)
    when digits.starts_with?("0b") || digits.starts_with?("0B") then digits.byte_slice(2).to_u64?(2)
    when digits.starts_with?('0')                               then digits.to_u64?(8)
    else                                                             digits.to_u64?
    end
  end

  # Only decide literal tests. Macro-dependent or compound expressions must
  # keep both branches. Bound the work for deeply parenthesized input.
  private def literal_condition(condition : String) : Bool?
    value = condition.strip
    negate = false
    8.times do
      if value.starts_with?('!')
        negate = !negate
        value = value.lchop.lstrip
      elsif value.starts_with?('(') && value.ends_with?(')')
        value = value.lchop.rchop.strip
      else
        case value
        when "false" then return negate
        when "true"  then return !negate
        else
          number = unsigned_literal(value) || return
          return (number != 0) != negate
        end
      end
    end
    nil
  end

  # Mask only the inactive ranges between directives. Don't materialize
  # lines or retain match objects for the entire translation unit.
  def strip_disabled_blocks(source : String) : String
    return source unless source.includes?('#') && source.includes?("if")

    bytes = nil.as(Bytes?)
    frames = [] of Tuple(Bool, Bool) # Parent active, a preceding branch is guaranteed.
    active = true
    start = 0
    each_code_match(source, CONDITIONAL_RE) do |match|
      offset = match.byte_begin(0)
      next if offset >= 2 && (source.byte_at(offset - 2) == '\\'.ord ||
              (offset >= 3 && source.byte_at(offset - 2) == '\r'.ord && source.byte_at(offset - 3) == '\\'.ord))
      unless active
        bytes = blank_range(bytes, source, start, offset)
      end
      start = match.byte_end(0)
      directive = match[1]
      condition = literal_condition(match[2]) if directive.in?("if", "elif")
      case directive
      when "if", "ifdef", "ifndef"
        frames << {active, condition == true}
        active &&= condition != false
      when "endif"
        if frame = frames.pop?
          active = frame[0]
        end
      else
        if frame = frames.last?
          active = frame[0] && !frame[1] && condition != false
          frames[-1] = {frame[0], true} if directive == "else" || condition == true
        end
      end
    end
    bytes = blank_range(bytes, source, start, source.bytesize) unless active
    bytes.try { |buffer| String.new(buffer) } || source
  end

  private def blank_range(buffer : Bytes?, source : String, start : Int32, stop : Int32) : Bytes
    bytes = buffer || source.to_slice.dup
    (start...stop).each do |i|
      bytes[i] = ' '.ord.to_u8 unless bytes[i].in?('\r'.ord, '\n'.ord)
    end
    bytes
  end

  # Yields each match of `regex` in `source` whose start offset is outside
  # string and char literals, in a single forward cursor pass (O(N) total).
  def each_code_match(source : String, regex : Regex, &block : Regex::MatchData ->) : Nil
    CppCalleeExtractor.each_code_match(source, regex, &block)
  end

  # 1-based line of a byte offset; `line_number_for` recounts from the start
  # of the file, which a dispatcher with hundreds of routes pays per route.
  def line_of(unit : Unit, byte : Int32) : Int32
    lines = unit.newlines
    (lines.bsearch_index { |offset| offset >= byte } || lines.size) + 1
  end

  # Single-pass O(N) index of free/namespace function definitions in comment-
  # stripped `source`: maps a name to its body and parameter list.
  # Skips string/char literals, preprocessor directives, and `= { ... }`
  # initializer blocks (e.g. embedded packed_fs byte arrays).
  def index_functions(source : String) : Hash(String, FunctionSpan)
    index = {} of String => FunctionSpan
    size = source.bytesize
    ptr = source.to_unsafe
    i = 0
    line_start = true
    last_keyword = ""

    while i < size
      byte = ptr[i]
      char = byte.unsafe_chr

      if char == '\n'
        line_start = true
        i += 1
        next
      elsif char == ' ' || char == '\t' || char == '\r'
        i += 1
        next
      end

      if line_start && char == '#'
        # Skip preprocessor directive (handling backslash line continuations).
        while i < size
          if ptr[i] == '\\'.ord.to_u8 && i + 1 < size
            if ptr[i + 1] == '\n'.ord.to_u8
              i += 2
              next
            elsif ptr[i + 1] == '\r'.ord.to_u8 && i + 2 < size && ptr[i + 2] == '\n'.ord.to_u8
              i += 3
              next
            end
          elsif ptr[i] == '\n'.ord.to_u8
            break
          end
          i += 1
        end
        line_start = true
        i += 1
        next
      end

      line_start = false

      if char == '"'
        i = CppCalleeExtractor.skip_string(source, i, size) + 1
        next
      elsif char == '\''
        i = CppCalleeExtractor.skip_char_literal(source, i, size) + 1
        next
      elsif char == '{'
        # Enter `namespace` / `extern` blocks so functions inside them are
        # indexed; skip class/struct/enum/union/initializer `{ ... }` blocks.
        if last_keyword == "namespace" || last_keyword == "extern"
          last_keyword = ""
          i += 1
        else
          close = CppCalleeExtractor.find_matching_delimiter(source, i, '{', '}', size)
          i = close ? close + 1 : size
        end
        next
      elsif char.ascii_letter? || char == '_'
        ident_start = i
        i += 1
        while i < size && identifier_byte?(ptr[i].unsafe_chr)
          i += 1
        end
        name = source.byte_slice(ident_start, i - ident_start)

        if name == "namespace" || name == "extern"
          last_keyword = name
          next
        elsif name == "class" || name == "struct" || name == "union" || name == "enum"
          last_keyword = name
          next
        end

        next if CppCalleeExtractor::RESERVED.includes?(name)

        # Skip member/scoped names (`a.foo`, `a->foo`, `ns::foo`).
        prev = ident_start - 1
        while prev >= 0 && ptr[prev].unsafe_chr.ascii_whitespace?
          prev -= 1
        end
        next if prev >= 0 && ptr[prev].unsafe_chr.in?('.', '>', ':')

        # Check for `name(...)`
        open_paren = i
        while open_paren < size && ptr[open_paren].unsafe_chr.ascii_whitespace?
          open_paren += 1
        end
        next unless open_paren < size && ptr[open_paren] == '('.ord.to_u8

        close_paren = CppCalleeExtractor.find_matching_delimiter(source, open_paren, '(', ')', size)
        next unless close_paren

        next_delim, delim_char = find_next_code_char_any(source, '{', ';', close_paren + 1, size)
        if next_delim && delim_char == '{' &&
           definition_tail?(source.byte_slice(close_paren + 1, next_delim - close_paren - 1))
          body_close = CppCalleeExtractor.find_matching_delimiter(source, next_delim, '{', '}', size)
          if body_close
            index[name] ||= FunctionSpan.new(next_delim + 1, body_close, open_paren)
            last_keyword = ""
            i = body_close + 1
            next
          end
        end

        i = close_paren + 1
      else
        last_keyword = "" if char == ';' || char == '='
        i += 1
      end
    end

    index
  end

  # Memoized function body lookup backed by the single-pass `function_index`.
  def body_of(unit : Unit, name : String) : Tuple(String, Int32)?
    unit.bodies.fetch(name) do
      unit.bodies[name] = if span = unit.function_index[name]?
                            {unit.source.byte_slice(span.start, span.stop - span.start), line_of(unit, span.start - 1)}
                          end
    end
  end

  # Top-level arguments of the call whose `(` is at `open_paren`, plus the
  # byte offset of its `)`.
  def call_args(source : String, open_paren : Int32) : Tuple(Array(String), Int32)?
    close = CppCalleeExtractor.find_matching_delimiter(source, open_paren, '(', ')')
    return unless close
    {TopLevelSplit.split(source.byte_slice(open_paren + 1, close - open_paren - 1), ',', TopLevelSplit::Rules::CPP), close}
  end

  STR_WRAPPER_RE = /\A(?:mg_str|mg_str_s|mg_mk_str|MG_STR|std::string)\s*\((.*)\)\z/m
  STR_N_RE       = /\Amg_str_n\s*\((.+),\s*(\d+)\s*\)\z/m
  CAST_PREFIX_RE = /\A\(\s*(?:const\s+char|char(?:\s+const)?)\s*\*\s*\)\s*/

  # A string argument: literals, `mg_str("...")`, `mg_str_s(...)`, `mg_str_n(...)`,
  # `std::string("...")`, `(const char *)"..."`, `#define`d names and adjacent
  # concatenations of those (`AREA_URL "page"`). Nil for anything computed at runtime.
  def string_value(arg : String?, unit : Unit, depth = 0) : String?
    return unless arg && depth < 8
    s = arg.strip
    if s.starts_with?('(') && (cast = s.match(CAST_PREFIX_RE))
      s = s.byte_slice(cast.byte_end(0)).strip
    end
    if s.ends_with?(')')
      if s.starts_with?('(') && CppCalleeExtractor.find_matching_delimiter(s, 0, '(', ')') == s.bytesize - 1
        return string_value(s.lchop.rchop, unit, depth + 1)
      elsif m = s.match(STR_WRAPPER_RE)
        s = m[1].strip
      elsif s.starts_with?("mg_str_n")
        m = s.match(STR_N_RE) || return
        length = m[2].to_i? || return
        value = string_value(m[1], unit, depth + 1) || return
        # The length counts C bytes. An escaped source literal can represent
        # a different number of bytes than the text available here.
        return if length > value.bytesize || value.includes?('\\')
        prefix = value.byte_slice(0, length)
        return prefix if prefix.valid_encoding?
        return
      end
    end
    if s.starts_with?("u8\"") || s.starts_with?("R\"") || s.starts_with?("u8R\"")
      return CppCalleeExtractor.string_literal_value(s)
    end
    return unless s.matches?(STRING_EXPR)
    # Fast path for a single quoted string literal: avoids regex scan + builder.
    if s.bytesize >= 2 && s.byte_at(0) == '"'.ord.to_u8 && s.byte_at(s.bytesize - 1) == '"'.ord.to_u8 &&
       !s.byte_slice(1, s.bytesize - 2).includes?('"')
      return s.byte_slice(1, s.bytesize - 2)
    end
    String.build do |io|
      s.scan(STRING_PART) do |part|
        if literal = part[1]?
          io << literal
        else
          io << (string_value(unit.defines[part[2]]?, unit, depth + 1) || return)
        end
      end
    end
  end

  NON_ROUTE_PATH_RE = /\A\/\.\.?\/?\z|\A\/\/|[\x00-\x20\x7f]|%(?![0-9A-Fa-f]{2})[+\-#0]*+(?:\d++|\*)?(?:\.(?:\d++|\*))?[diuoxXfFeEgGaAcspn]/

  # The URI pattern as a Noir URL: Mongoose `#` and CivetWeb `**` (match
  # anything) become `*`, CivetWeb's `$` end anchor is dropped. Nil for
  # non-path patterns (`**.php$`, `""`), traversal guards (`"/.."`, `"/."`),
  # whitespace/control strings, and printf format strings (`"/%s"`).
  def route_path(raw : String?) : String?
    return unless raw && raw.starts_with?('/')
    return if raw.matches?(NON_ROUTE_PATH_RE)
    raw.rchop('$').gsub("**", "*").gsub('#', '*')
  end

  # Only the two compared operands can provide the URI or its pattern.
  # Capture arrays and length arguments can themselves mention "uri".
  def comparison_path(args : Array(String), unit : Unit, uri : Regex, prefix : Bool) : String?
    return if args.size < 2
    2.times do |i|
      operand = args[i]
      next if operand.includes?('"') || !operand.matches?(uri)
      literal = string_value(args[1 - i], unit) || next
      if prefix && (length = args[2]?.try { |arg| unsigned_literal(arg.strip) })
        return if length.zero?
        # Including the NUL terminator requires an exact match. For escaped
        # source text the byte count isn't known, so keep the old wildcard.
        unless literal.includes?('\\')
          if length > literal.bytesize
            prefix = false
          elsif length < literal.bytesize
            literal = literal.byte_slice(0, length.to_i)
            return unless literal.valid_encoding?
          end
        end
      end
      url = route_path(literal) || next
      return prefix && !url.ends_with?('*') ? url + "*" : url
    end
    nil
  end

  def methods_in(text : String) : Array(String)
    return [] of String unless text.includes?("method") || text.includes?("MHD_HTTP_METHOD_")
    methods = [] of String
    each_code_match(text, METHOD_RE) { |m| methods << (m[1]? || m[2]? || m[3]).upcase }
    methods.uniq
  end

  def params_in(text : String, unit : Unit? = nil) : Array(Param)
    params = [] of Param
    if text.includes?("mg_")
      each_code_match(text, VAR_RE) { |m| params << Param.new(m[2], "", m[1].matches?(/body|post/i) ? "form" : "query") }
      if text.includes?("mg_json_get")
        each_code_match(text, NAMED_RE[3][0]) { |m| params << Param.new(m[1], "", "json") }
      end
    end
    if text.includes?("getParam")
      each_code_match(text, NAMED_RE[0][0]) { |m| params << Param.new(m[1], "", "query") }
    end
    if text.includes?("Header") || text.includes?("header")
      each_code_match(text, NAMED_RE[1][0]) { |m| params << Param.new(m[1], "", "header") }
    end
    if text.includes?("Cookie") || text.includes?("cookie")
      each_code_match(text, NAMED_RE[2][0]) { |m| params << Param.new(m[1], "", "cookie") }
    end
    if text.includes?("cJSON_GetObjectItem")
      each_code_match(text, NAMED_RE[4][0]) { |m| params << Param.new(m[1], "", "json") }
    end
    if text.includes?("MHD_lookup_connection_value")
      each_code_match(text, MHD_VALUE_RE) do |m|
        param_name = resolve_mhd_param_name(m[2], unit)
        params << Param.new(param_name, "", MHD_KINDS[m[1]]) if param_name && !param_name.empty?
      end
    end
    if unit && text.includes?("MHD_create_post_processor")
      each_code_match(text, MHD_POST_PROC_RE) do |m|
        if cb = body_of(unit, m[1])
          each_code_match(cb[0], MHD_POST_KEY_RE) do |km|
            key_name = km[1]? || km[2]?
            params << Param.new(key_name, "", "form") if key_name && !key_name.empty?
          end
        end
      end
    end
    return params if params.size <= 1
    seen = Set(Tuple(String, String)).new
    params.select { |p| seen.add?({p.name, p.param_type}) }
  end

  private def resolve_mhd_param_name(raw : String, unit : Unit?) : String?
    arg = raw.strip
    if arg.starts_with?("MHD_HTTP_HEADER_")
      return arg.lchop("MHD_HTTP_HEADER_").split('_').map(&.capitalize).join('-')
    end
    if unit
      string_value(arg, unit)
    elsif arg.bytesize >= 2 && arg.starts_with?('"') && arg.ends_with?('"')
      arg.byte_slice(1, arg.bytesize - 2)
    end
  end

  # `body` plus the bodies of the same-file functions it calls: handlers
  # routinely hand the request to a `handle_login(c, hm)` helper.
  def with_callees(unit : Unit, body : String) : String
    return body unless body.includes?('(')
    names = Set(String).new
    each_code_match(body, CALL_RE) { |m| names << m[1] }
    extra = nil.as(Array(String)?)
    names.each do |name|
      next if name.starts_with?("mg_") || name.starts_with?("MHD_") || CppCalleeExtractor::RESERVED.includes?(name)
      if callee = body_of(unit, name)
        (extra ||= [] of String) << callee[0]
      end
    end
    return body unless extra
    String.build do |io|
      io << body
      extra.each { |callee_body| io << '\n' << callee_body }
    end
  end

  # A dispatcher can share setup but call different helpers for each verb.
  # Only scope braced, positive strcmp tests joined by OR. Unknown tests
  # stay in the common scope.
  METHOD_TEST = /\A\s*\(?\s*(0\s*==\s*)?strcmp\s*\(\s*\w+\s*->\s*request_method\s*,\s*"(GET|POST|PUT|DELETE|PATCH|HEAD|OPTIONS)"\s*\)\s*(==\s*0)?\s*\)?\s*\z/

  private def method_branches(body : String)
    branches = [] of Tuple(Int32, Int32, Array(String))
    each_code_match(body, /\bif\s*\(/) do |match|
      next if branches.last?.try { |last| last[1] > match.byte_begin(0) }
      open = match.byte_end(0) - 1
      close = CppCalleeExtractor.find_matching_delimiter(body, open, '(', ')') || next
      tests = body.byte_slice(open + 1, close - open - 1).split("||")
      verbs = tests.compact_map do |test|
        comparison = test.match(METHOD_TEST) || next
        # Accept either order, but never a bare, nonzero strcmp.
        comparison[2] if comparison[1]?.nil? != comparison[3]?.nil?
      end
      next unless verbs.size == tests.size
      brace = close + 1
      while brace < body.bytesize && body.byte_at(brace).unsafe_chr.ascii_whitespace?
        brace += 1
      end
      next unless body.byte_at?(brace) == '{'.ord
      finish = CppCalleeExtractor.find_matching_delimiter(body, brace, '{', '}') || next
      branches << {brace, finish + 1, verbs}
    end
    branches
  end

  # A route served by a whole handler (`body`, nil when unresolved): the
  # methods it compares the request method against, the params it and its
  # helpers read.
  def handler_route(unit : Unit, path : String, url : String, line : Int32, body : Tuple(String, Int32)?,
                    include_callee : Bool, methods : Array(String)? = nil) : Array(Endpoint)
    methods ||= body ? methods_in(body[0]) : [] of String
    if body && methods.size > 1 && body[0].includes?("request_method")
      text = body[0]
      branches = method_branches(text)
      unless branches.empty?
        return methods.flat_map do |verb|
          scoped = String.build do |io|
            start = 0
            branches.each do |from, to, verbs|
              next if verbs.includes?(verb)
              io << text.byte_slice(start, from - start) << "{}"
              text.byte_slice(from, to - from).count('\n').times { io << '\n' }
              start = to
            end
            io << text.byte_slice(start)
          end
          endpoints(path, url, line, [verb], with_callees(unit, scoped), {scoped, body[1]}, include_callee, unit: unit)
        end
      end
    end
    scope = body ? with_callees(unit, body[0]) : ""
    endpoints(path, url, line, methods, scope, body, include_callee, unit: unit)
  end

  # The function named by a handler argument.
  def handler_body(unit : Unit, arg : String?) : Tuple(String, Int32)?
    arg.try(&.strip.match(HANDLER_NAME)).try { |m| body_of(unit, m[1]) }
  end

  ASSIGN_OP_RE = /(?<![=!<>])=(?!=)/

  # A wrapper may pass a caller-supplied JSON path to mg_json_get_*.
  # Check both argument positions against the same-file definition so
  # unrelated string arguments and response data don't become inputs.
  JSON_HELPER_READ = /\bmg_json_get\w*\s*\(\s*(\w+)(\s*->\s*body)?\s*,\s*(\w+)\s*[,)]/
  JSON_BODY_ALIAS  = /\b(\w+)\s*=\s*\w+\s*->\s*body\s*;/

  private def json_helper_keys(unit : Unit, branch : String) : Array(String)
    keys = [] of String
    each_code_match(branch, CALL_RE) do |call|
      name = call[1]
      span = unit.function_index[name]? || next
      callee = body_of(unit, name) || next
      next unless callee[0].includes?("mg_json_get")
      actual, _ = call_args(branch, call.byte_end(0) - 1) || next
      formal, _ = call_args(unit.source, span.open_paren) || next
      next unless formal.size == actual.size
      names = formal.map { |arg| arg.strip.match(/(\w+)\z/).try(&.[1]) }
      each_code_match(callee[0], JSON_HELPER_READ) do |read|
        input = names.index(read[1]) || next
        key = names.index(read[3]) || next
        if read[2]?
          next unless formal[input].includes?("mg_http_message")
        else
          arg = actual[input].strip
          unless arg.matches?(/\A\w+\s*->\s*body\z/)
            bound = false
            each_code_match(branch.byte_slice(0, call.byte_begin(0)), JSON_BODY_ALIAS) { |m| bound = true if m[1] == arg }
            next unless bound
          end
        end
        literal = string_value(actual[key], unit) || next
        literal.match(/\A\$\.([A-Za-z_][\w-]*)\z/).try { |m| keys << m[1] }
      end
    end
    keys.uniq
  end

  # A route found as a URI comparison inside a handler. The method comes
  # from the `if` condition, else from the branch it guards, else GET;
  # params come from the branch and the helpers it calls.
  def compared_route(unit : Unit, path : String, url : String, call_start : Int32, close : Int32,
                     include_callee : Bool) : Array(Endpoint)
    source = unit.source
    delim_pos, delim_char = find_next_code_char_any(source, '{', ';', close)
    cond_stop = delim_pos || source.bytesize
    cond_start = unit.statement_start_before(call_start)
    prefix = source.byte_slice(cond_start, call_start - cond_start)
    # Skip non-branch value assignments and ternary expressions such as
    # `flags = mg_strcmp(hm->uri, mg_str("/")) == 0 ? MG_FS_DIR : ...;`.
    if !prefix.matches?(/\bif\b/) && (prefix.matches?(ASSIGN_OP_RE) ||
       (delim_char == ';' && source.byte_slice(close + 1, cond_stop - close - 1).includes?('?')))
      return [] of Endpoint
    end
    branch = branch_from_delim(unit, close, delim_pos, delim_char)
    methods = methods_in(source.byte_slice(cond_start, cond_stop - cond_start))
    methods = methods_in(branch[0]) if methods.empty? && branch
    scope = branch ? with_callees(unit, branch[0]) : ""
    protocol = scope.includes?("mg_ws_upgrade") ? "ws" : "http"
    result = endpoints(path, url, line_of(unit, call_start), methods, scope, branch, include_callee, protocol, unit: unit)
    if branch && branch[0].includes?("$.") && scope.includes?("mg_json_get")
      json_helper_keys(unit, branch[0]).each do |key|
        result.each(&.push_param(Param.new(key, "", "json")))
      end
    end
    result
  end

  # Finds the first code occurrence (outside strings/chars/comments) of either
  # `c1` or `c2` in `[start_index, limit)`, in a single forward pass.
  def find_next_code_char_any(source : String, c1 : Char, c2 : Char, start_index : Int32,
                              limit : Int32 = source.bytesize) : Tuple(Int32?, Char)
    i = start_index
    ptr = source.to_unsafe
    b1 = c1.ord.to_u8
    b2 = c2.ord.to_u8

    while i < limit
      byte = ptr[i]
      if byte == '"'.ord.to_u8
        i = CppCalleeExtractor.skip_string(source, i, limit)
      elsif byte == '\''.ord.to_u8
        i = CppCalleeExtractor.skip_char_literal(source, i, limit)
      elsif byte == b1
        return {i, c1}
      elsif byte == b2
        return {i, c2}
      end
      i += 1
    end

    {nil, '\0'}
  end

  # The `{ ... }` branch guarded by the URI test, or the single statement
  # of a brace-less branch, using the already-found delimiter from `close`.
  private def branch_from_delim(unit : Unit, close : Int32, delim_pos : Int32?,
                                delim_char : Char) : Tuple(String, Int32)?
    return unless delim_pos
    source = unit.source
    if delim_char == '{'
      brace_close = CppCalleeExtractor.find_matching_delimiter(source, delim_pos, '{', '}') || return
      {source.byte_slice(delim_pos + 1, brace_close - delim_pos - 1), line_of(unit, delim_pos)}
    else
      {source.byte_slice(close + 1, delim_pos - close), line_of(unit, close)}
    end
  end

  private def identifier_byte?(char : Char) : Bool
    char.ascii_alphanumeric? || char == '_'
  end

  private def definition_tail?(tail : String) : Bool
    depth = 0
    tail.each_byte do |byte|
      case byte
      when ';'.ord.to_u8 then return false
      when '('.ord.to_u8 then depth += 1
      when ')'.ord.to_u8
        depth -= 1
        return false if depth < 0
      end
    end
    depth == 0
  end

  # One endpoint per method (GET when the handler never looks), carrying the
  # params read in `scope` and, when asked, the callees of `body`.
  def endpoints(path : String, url : String, line : Int32, methods : Array(String), scope : String,
                body : Tuple(String, Int32)?, include_callee : Bool, protocol = "http",
                unit : Unit? = nil) : Array(Endpoint)
    params = params_in(scope, unit)
    callees = include_callee && body ? CppCalleeExtractor.callees_for_body(body[0], path, body[1]) : nil
    (methods.empty? ? ["GET"] : methods).map do |method|
      endpoint = Endpoint.new(url, method, params.dup, Details.new(PathInfo.new(path, line)))
      endpoint.protocol = protocol
      CppCalleeExtractor.attach_to(endpoint, callees) if callees
      endpoint
    end
  end
end
