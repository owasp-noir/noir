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
  DEFINE_RE = /#[ \t]*define[ \t]+([A-Za-z_]\w*)[ \t]+([^\n]*"[^\n]*|[A-Za-z_]\w*[ \t]*)(?=\r?\n|\z)|\b(?:const\s+char|char\s+const)\s*(?:\*\s*(?:const\s+)?)?([A-Za-z_]\w*)\s*(?:\[\s*\d*\s*\])?\s*=\s*([^;\n]*"[^;\n]*)\s*;/
  # Possessive throughout: a long identifier must not be re-split into
  # shorter adjacent "identifiers" when the match fails.
  STRING_EXPR = /\A(?:\s*+(?:"(?:[^"\\]|\\.)*+"|[A-Za-z_]\w*+))++\s*+\z/
  STRING_PART = /"((?:[^"\\]|\\.)*)"|([A-Za-z_]\w*)/
  # `strcmp(ri->request_method, "POST")`, `mg_match(hm->method, mg_str("POST"), NULL)`,
  # `strcmp("GET", method)`, `strcmp(method, MHD_HTTP_METHOD_POST)`, `method == "POST"`.
  # Negated compares count too: `if (0 != strcmp(method, "GET")) return MHD_NO;` is
  # how a handler says it only serves GET.
  METHOD_RE = /method\s*(?:,|[!=]=)\s*(?:(?:mg_str(?:_s|_n)?|mg_mk_str|MG_STR|std::string)\s*\(\s*)?"(GET|POST|PUT|DELETE|PATCH|HEAD|OPTIONS)"|"(GET|POST|PUT|DELETE|PATCH|HEAD|OPTIONS)"\s*(?:,|[!=]=)\s*[&\w>.\-]*method\b|MHD_HTTP_METHOD_(GET|POST|PUT|DELETE|PATCH|HEAD|OPTIONS)\b/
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
  MHD_VALUE_RE     = /\bMHD_lookup_connection_value(?:_n)?\s*\(\s*[^,]*,\s*MHD_(GET_ARGUMENT|HEADER|COOKIE|POSTDATA)_KIND\s*,\s*([^,)]+)/
  MHD_POST_PROC_RE = /\bMHD_create_post_processor\s*\(\s*[^,]*,\s*[^,]*,\s*&?\s*([A-Za-z_]\w*)/
  MHD_POST_KEY_RE  = /\bstrn?(?:case)?cmp\s*\(\s*(?:key\s*,\s*"([^"]+)"|"([^"]+)"\s*,\s*key\b)/
  MHD_KINDS        = {"GET_ARGUMENT" => "query", "HEADER" => "header", "COOKIE" => "cookie", "POSTDATA" => "form"}
  CALL_RE          = /(?<![\w.>])([A-Za-z_]\w*)\s*\(/
  # The function in a handler argument: `fn`, `&fn`, `(Cast) &fn`, and
  # Mongoose 6's `fn MG_UD_ARG(NULL)`.
  HANDLER_NAME = /\A(?:\([^()]*\)\s*)?&?\s*([A-Za-z_]\w*)/

  # Comment-stripped source with lazily populated constants, newline offsets,
  # and single-pass free-function definition index.
  class Unit
    getter source : String

    @defines : Hash(String, String)? = nil
    @newlines : Array(Int32)? = nil
    @function_index : Hash(String, Tuple(Int32, Int32, Int32))? = nil
    @bodies : Hash(String, Tuple(String, Int32)?)? = nil

    def initialize(@source : String)
    end

    def defines : Hash(String, String)
      @defines ||= begin
        defs = {} of String => String
        @source.scan(DEFINE_RE) { |m| m[1]? ? (defs[m[1]] = m[2]) : (defs[m[3]] = m[4]) }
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

    def function_index : Hash(String, Tuple(Int32, Int32, Int32))
      @function_index ||= CHttpSupport.index_functions(@source)
    end

    def bodies : Hash(String, Tuple(String, Int32)?)
      @bodies ||= {} of String => Tuple(String, Int32)?
    end
  end

  def unit(content : String) : Unit
    stripped = CppCalleeExtractor.strip_comments(content)
    stripped = strip_disabled_blocks(stripped) if has_disabled_if?(stripped)
    Unit.new(stripped)
  end

  private def has_disabled_if?(source : String) : Bool
    size = source.bytesize
    ptr = source.to_unsafe
    offset = 0
    while pos = source.byte_index('#', offset)
      offset = pos + 1
      # Must be first non-whitespace on its line.
      j = pos - 1
      while j >= 0 && (ptr[j] == ' '.ord.to_u8 || ptr[j] == '\t'.ord.to_u8)
        j -= 1
      end
      next unless j < 0 || ptr[j] == '\n'.ord.to_u8

      k = pos + 1
      while k < size && (ptr[k] == ' '.ord.to_u8 || ptr[k] == '\t'.ord.to_u8)
        k += 1
      end
      next unless k + 2 < size && ptr[k] == 'i'.ord.to_u8 && ptr[k + 1] == 'f'.ord.to_u8 &&
                  (ptr[k + 2] == ' '.ord.to_u8 || ptr[k + 2] == '\t'.ord.to_u8 || ptr[k + 2] == '('.ord.to_u8)

      line_end = source.byte_index('\n', k + 2) || size
      cond = source.byte_slice(k + 2, line_end - k - 2).strip
      return true if cond == "0" || cond == "(0)" || cond == "false" || cond == "(false)"
    end
    false
  end

  # Blanks `#if 0 ... #endif` (and `#if (0)`, `#if false`) preprocessor blocks
  # with spaces while preserving every newline so byte offsets and line numbers
  # stay identical. Handles nested `#if`/`#ifdef`/`#ifndef` and re-enables on
  # matching `#else` / non-zero `#elif`.
  def strip_disabled_blocks(source : String) : String
    bytes = nil.as(Bytes?)
    size = source.bytesize
    ptr = source.to_unsafe
    i = 0
    disabled_depth = 0

    while i < size
      line_start = i
      line_end = i
      while line_end < size && ptr[line_end] != '\n'.ord.to_u8
        line_end += 1
      end

      # Check if this line starts with a preprocessor directive (`#...`).
      j = line_start
      while j < line_end && (ptr[j] == ' '.ord.to_u8 || ptr[j] == '\t'.ord.to_u8)
        j += 1
      end

      if j < line_end && ptr[j] == '#'.ord.to_u8
        k = j + 1
        while k < line_end && (ptr[k] == ' '.ord.to_u8 || ptr[k] == '\t'.ord.to_u8)
          k += 1
        end
        dir_start = k
        while k < line_end && ptr[k].unsafe_chr.ascii_letter?
          k += 1
        end
        directive = source.byte_slice(dir_start, k - dir_start)

        if disabled_depth == 0
          if directive == "if"
            cond = source.byte_slice(k, line_end - k).strip
            if cond == "0" || cond == "(0)" || cond == "false" || cond == "(false)"
              disabled_depth = 1
            end
          end
        else
          case directive
          when "if", "ifdef", "ifndef"
            disabled_depth += 1
          when "endif"
            disabled_depth -= 1
          when "else"
            disabled_depth = 0 if disabled_depth == 1
          when "elif"
            if disabled_depth == 1
              cond = source.byte_slice(k, line_end - k).strip
              disabled_depth = 0 unless cond == "0" || cond == "(0)" || cond == "false" || cond == "(false)"
            end
          end
        end
      elsif disabled_depth > 0
        buf = (bytes ||= source.to_slice.dup)
        p = line_start
        while p < line_end
          buf[p] = ' '.ord.to_u8 unless buf[p] == '\r'.ord.to_u8
          p += 1
        end
      end

      i = line_end + 1
    end

    bytes ? String.new(bytes) : source
  end

  # Yields each match of `regex` in `source` whose start offset is outside
  # string and char literals, in a single forward cursor pass (O(N) total).
  def each_code_match(source : String, regex : Regex, & : Regex::MatchData ->) : Nil
    size = source.bytesize
    ptr = source.to_unsafe
    cursor = 0
    in_string = false
    in_char = false

    source.scan(regex) do |match|
      target = match.byte_begin(0)
      while cursor < target
        byte = ptr[cursor]
        if in_string
          if byte == '\\'.ord.to_u8
            cursor += 2
            next
          elsif byte == '"'.ord.to_u8
            in_string = false
          end
        elsif in_char
          if byte == '\\'.ord.to_u8
            cursor += 2
            next
          elsif byte == '\''.ord.to_u8
            in_char = false
          end
        else
          if byte == '"'.ord.to_u8
            in_string = true
          elsif byte == '\''.ord.to_u8 && !digit_separator_at?(source, cursor, size)
            in_char = true
          end
        end
        cursor += 1
      end
      next if in_string || in_char
      yield match
    end
  end

  # 1-based line of a byte offset; `line_number_for` recounts from the start
  # of the file, which a dispatcher with hundreds of routes pays per route.
  def line_of(unit : Unit, byte : Int32) : Int32
    lines = unit.newlines
    (lines.bsearch_index { |offset| offset >= byte } || lines.size) + 1
  end

  # Single-pass O(N) index of free/namespace function definitions in comment-
  # stripped `source`: maps `name => {body_start, body_end, open_brace}`.
  # Skips string/char literals, preprocessor directives, and `= { ... }`
  # initializer blocks (e.g. embedded packed_fs byte arrays).
  def index_functions(source : String) : Hash(String, Tuple(Int32, Int32, Int32))
    index = {} of String => Tuple(Int32, Int32, Int32)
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
        i = skip_string_literal(source, i, size) + 1
        next
      elsif char == '\''
        i = skip_char_literal(source, i, size) + 1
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
            index[name] ||= {next_delim + 1, body_close, next_delim}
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
                            {unit.source.byte_slice(span[0], span[1] - span[0]), line_of(unit, span[2])}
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
  STR_N_RE       = /\Amg_str_n\s*\(([^,]+),[^)]+\)\z/m
  CAST_PREFIX_RE = /\A\(\s*(?:const\s+)?char\s*\*\s*\)\s*/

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
      if m = s.match(STR_WRAPPER_RE)
        s = m[1].strip
      elsif m = s.match(STR_N_RE)
        s = m[1].strip
      end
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

  NON_ROUTE_PATH_RE = /\A\/(?:\.\.?\/?|\.)\z|\A\/\/|[\x00-\x20\x7f]|%(?:[+\-#0 *]|\d+|\.\d+|\.\*)*[diuoxXfFeEgGaAcspn]/

  # The URI pattern as a Noir URL: Mongoose `#` and CivetWeb `**` (match
  # anything) become `*`, CivetWeb's `$` end anchor is dropped. Nil for
  # non-path patterns (`**.php$`, `""`), traversal guards (`"/.."`, `"/."`),
  # whitespace/control strings, and printf format strings (`"/%s"`).
  def route_path(raw : String?) : String?
    return unless raw && raw.starts_with?('/')
    return if raw.matches?(NON_ROUTE_PATH_RE)
    raw.rchop('$').gsub("**", "*").gsub('#', '*')
  end

  def methods_in(text : String) : Array(String)
    return [] of String unless text.includes?("method") || text.includes?("MHD_HTTP_METHOD_")
    methods = [] of String
    text.scan(METHOD_RE) { |m| methods << (m[1]? || m[2]? || m[3]).upcase }
    methods.uniq
  end

  def params_in(text : String, unit : Unit? = nil) : Array(Param)
    params = [] of Param
    if text.includes?("mg_")
      text.scan(VAR_RE) { |m| params << Param.new(m[2], "", m[1].matches?(/body|post/i) ? "form" : "query") }
      if text.includes?("mg_json_get")
        text.scan(NAMED_RE[3][0]) { |m| params << Param.new(m[1], "", "json") }
      end
    end
    if text.includes?("getParam")
      text.scan(NAMED_RE[0][0]) { |m| params << Param.new(m[1], "", "query") }
    end
    if text.includes?("Header") || text.includes?("header")
      text.scan(NAMED_RE[1][0]) { |m| params << Param.new(m[1], "", "header") }
    end
    if text.includes?("Cookie") || text.includes?("cookie")
      text.scan(NAMED_RE[2][0]) { |m| params << Param.new(m[1], "", "cookie") }
    end
    if text.includes?("cJSON_GetObjectItem")
      text.scan(NAMED_RE[4][0]) { |m| params << Param.new(m[1], "", "json") }
    end
    if text.includes?("MHD_lookup_connection_value")
      text.scan(MHD_VALUE_RE) do |m|
        param_name = resolve_mhd_param_name(m[2], unit)
        params << Param.new(param_name, "", MHD_KINDS[m[1]]) if param_name && !param_name.empty?
      end
    end
    if unit && text.includes?("MHD_create_post_processor")
      text.scan(MHD_POST_PROC_RE) do |m|
        if cb = body_of(unit, m[1])
          cb[0].scan(MHD_POST_KEY_RE) do |km|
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
    body.scan(CALL_RE) { |m| names << m[1] }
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

  # A route served by a whole handler (`body`, nil when unresolved): the
  # methods it compares the request method against, the params it and its
  # helpers read.
  def handler_route(unit : Unit, path : String, url : String, line : Int32, body : Tuple(String, Int32)?,
                    include_callee : Bool, methods : Array(String)? = nil) : Array(Endpoint)
    methods ||= body ? methods_in(body[0]) : [] of String
    scope = body ? with_callees(unit, body[0]) : ""
    endpoints(path, url, line, methods, scope, body, include_callee, unit: unit)
  end

  # The function named by a handler argument.
  def handler_body(unit : Unit, arg : String?) : Tuple(String, Int32)?
    arg.try(&.strip.match(HANDLER_NAME)).try { |m| body_of(unit, m[1]) }
  end

  ASSIGN_OP_RE = /(?<![=!<>])=(?!=)/

  # A route found as a URI comparison inside a handler. The method comes
  # from the `if` condition, else from the branch it guards, else GET;
  # params come from the branch and the helpers it calls.
  def compared_route(unit : Unit, path : String, url : String, call_start : Int32, close : Int32,
                     include_callee : Bool) : Array(Endpoint)
    source = unit.source
    delim_pos, delim_char = find_next_code_char_any(source, '{', ';', close)
    cond_stop = delim_pos || source.bytesize
    cond_start = statement_start_before(source, call_start)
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
    endpoints(path, url, line_of(unit, call_start), methods, scope, branch, include_callee, protocol, unit: unit)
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
        i = skip_string_literal(source, i, limit)
      elsif byte == '\''.ord.to_u8
        i = skip_char_literal(source, i, limit)
      elsif byte == b1
        return {i, c1}
      elsif byte == b2
        return {i, c2}
      end
      i += 1
    end

    {nil, '\0'}
  end

  # Byte offset right after the previous statement boundary (`{`, `}`, `;`)
  # outside string literals before `call_start`.
  private def statement_start_before(source : String, call_start : Int32) : Int32
    start = call_start - 1
    in_string = false
    ptr = source.to_unsafe
    while start >= 0
      char = ptr[start].unsafe_chr
      if char == '"' && !escaped_quote?(source, start)
        in_string = !in_string
      elsif !in_string && char.in?('{', '}', ';')
        break
      end
      start -= 1
    end
    start + 1
  end

  private def escaped_quote?(source : String, quote_idx : Int32) : Bool
    backslashes = 0
    j = quote_idx - 1
    ptr = source.to_unsafe
    while j >= 0 && ptr[j] == '\\'.ord.to_u8
      backslashes += 1
      j -= 1
    end
    backslashes.odd?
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

  private def skip_string_literal(source : String, index : Int32, limit : Int32) : Int32
    ptr = source.to_unsafe
    i = index + 1
    while i < limit
      byte = ptr[i]
      if byte == '\\'.ord.to_u8
        i += 2
        next
      elsif byte == '"'.ord.to_u8
        return i
      end
      i += 1
    end
    limit - 1
  end

  private def digit_separator_at?(source : String, index : Int32, limit : Int32) : Bool
    ptr = source.to_unsafe
    return false unless index > 0 && index + 1 < limit &&
                        ptr[index - 1].unsafe_chr.ascii_alphanumeric? &&
                        ptr[index + 1].unsafe_chr.ascii_alphanumeric?
    s = index - 1
    while s > 0
      c = ptr[s - 1].unsafe_chr
      break unless c.ascii_alphanumeric? || c == '_' || c == '\'' || c == '.'
      s -= 1
    end
    ptr[s].unsafe_chr.ascii_number?
  end

  private def skip_char_literal(source : String, index : Int32, limit : Int32) : Int32
    return index if digit_separator_at?(source, index, limit)

    ptr = source.to_unsafe
    i = index + 1
    while i < limit
      byte = ptr[i]
      if byte == '\\'.ord.to_u8
        i += 2
        next
      elsif byte == '\''.ord.to_u8
        return i
      end
      i += 1
    end
    limit - 1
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
