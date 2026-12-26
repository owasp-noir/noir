require "../../engines/erlang_engine"
require "../../../utils/top_level_split"
require "set"

module Analyzer::Erlang
  # Cowboy keeps its routes in a dispatch table rather than in per-handler
  # annotations:
  #
  #     Dispatch = cowboy_router:compile([
  #         {'_', [
  #             {"/",             hello_handler, []},
  #             {"/users/:id",    user_handler,  []},
  #             {"/static/[...]", cowboy_static, {priv_dir, app, "static"}}
  #         ]}
  #     ]),
  #
  # The verb is deliberately absent from the table — Cowboy leaves method
  # negotiation to the handler (`allowed_methods/2` for REST handlers, or
  # a match on `cowboy_req:method/1`). Resolving it therefore means
  # following the handler atom to its module, which is what
  # `handler_info` does; routes whose handler can't be resolved fall back
  # to "ANY".
  class Cowboy < ErlangEngine
    analyzer_for "erlang_cowboy"

    # Cowboy dispatch entries are `{PathMatch, Handler, InitialState}` or
    # `{PathMatch, Constraints, Handler, InitialState}`, and PathMatch is
    # always an absolute path — as a string, a binary, or an OTP 27 sigil.
    # Requiring the leading `/` right in the gate keeps every other Erlang
    # tuple out.
    ROUTE_TUPLE_START   = /\{\s*(?:"\/|<<\s*"\/|~[bBsS]?"\/|'_'\s*,)/
    TRAIL_CALL_START    = /\btrails:trail\s*\(/
    PATH_LITERAL        = /\A\s*(?:"((?:[^"\\]|\\.)*)"|<<\s*"((?:[^"\\]|\\.)*)"\s*>>|~[bBsS]?"((?:[^"\\]|\\.)*)")\s*\z/
    HANDLER_ATOM        = /\A[a-z][A-Za-z0-9_@]*\z/
    QUOTED_HANDLER_ATOM = /\A[a-z][A-Za-z0-9_@-]*\z/
    MODULE_DECL_REGEX   = /-\s*module\s*\(\s*(?:'([a-z][A-Za-z0-9_@-]*)'|([a-z][A-Za-z0-9_@]*))\s*\)\s*\./

    # Common Erlang atoms that frequently occupy slot 2 of non-route 3-tuples
    # (e.g. `{"/etc/hosts", ok, Data}`, `{<<"/api">>, error, Reason}`) and are
    # unlikely to be handlers unless they resolve to a module.
    NON_HANDLER_ATOMS = Set{
      "ok", "error", "true", "false", "undefined", "nil", "none", "null",
      "any", "all", "eof", "timeout", "infinity", "normal", "shutdown",
      "get", "post", "put", "patch", "delete", "head", "options", "trace", "connect",
      "http", "https", "ws", "wss", "tcp", "udp", "ssl", "tls",
      "binary", "list", "string", "integer", "int", "float", "atom", "boolean", "bool",
      "map", "tuple", "proplist", "iodata", "iolist",
      "plain", "json", "html", "text", "xml", "file", "dir", "priv_file", "priv_dir",
      "redirect", "permanent", "temporary",
    }

    # A dispatch tuple that spans more lines than this is not a shape we
    # can read; bounding the scan also bounds the cost so a pathological
    # unclosed `{` can't scan to EOF.
    MAX_TUPLE_LINES      = 20
    COMPILE_CALL_START   = /\bcowboy_router:compile\s*\(/
    ROUTE_TABLE_FILENAME = /(?:\A|_)(?:routes?|router|dispatch(?:er)?)\.erl\z/

    HTTP_VERBS = Set{"GET", "POST", "PUT", "PATCH", "DELETE", "HEAD", "OPTIONS", "TRACE", "CONNECT"}

    # `cowboy_static` is Cowboy's built-in file handler. It never reaches
    # user code, so there is no `allowed_methods/2` to follow — but it
    # only ever serves GET and HEAD.
    STATIC_HANDLER = "cowboy_static"

    ALLOWED_METHODS_REGEX      = /allowed_methods\s*\([^)]*\)\s*->\s*\{\s*\[([^\]]*)\]/
    METHOD_BINARY_REGEX        = /(?:<<\s*"([A-Za-z]+)"\s*>>|~[bB]?"([A-Za-z]+)")/
    REQ_METHOD_REGEX           = /cowboy_req:method\s*\(/
    METHOD_CASE_BRANCH_REGEX   = /(?:\bof|;)\s*(?:<<\s*"([A-Z]+)"\s*>>|~[bB]?"([A-Z]+)")\s*->/
    METHOD_FUNCTION_HEAD_REGEX = /^[ \t]*[a-z][A-Za-z0-9_@]*\s*\(\s*(?:'([A-Z]+)'|<<\s*"([A-Z]+)"\s*>>|~[bB]?"([A-Z]+)")\s*,/m
    COWBOY_REST_REGEX          = /(?:-(?:behaviour|behavior)\s*\(\s*cowboy_rest\s*\)|\{\s*cowboy_rest\s*,)/

    BINDING_REGEX        = /cowboy_req:binding\s*\(\s*(?:'((?:[^'\\]|\\.)*)'|([a-z][A-Za-z0-9_@]*))/
    BINDINGS_MAP_MATCH   = /#\{([^}]*)\}\s*=\s*cowboy_req:bindings\s*\(/
    MAP_ATOM_KEY_REGEX   = /(?:'((?:[^'\\]|\\.)*)'|\b([a-z][A-Za-z0-9_@]*))\s*:=/
    MATCH_QS_START       = /cowboy_req:match_qs\s*\(\s*\[/
    MATCH_COOKIE_START   = /cowboy_req:match_cookies\s*\(\s*\[/
    PARSE_QS_ASSIGN      = /([A-Z_][A-Za-z0-9_]*)\s*=\s*cowboy_req:parse_qs\s*\(/
    PARSE_COOKIES_ASSIGN = /([A-Z_][A-Za-z0-9_]*)\s*=\s*cowboy_req:parse_cookies\s*\(/
    PROPLIST_LOOKUP_RE   = /(?:proplists:get_value\s*\(\s*(?:<<\s*"([^"]+)"\s*>>|~[bB]?"([^"]+)")\s*,\s*([A-Z_][A-Za-z0-9_]*)|lists:keyfind\s*\(\s*(?:<<\s*"([^"]+)"\s*>>|~[bB]?"([^"]+)")\s*,\s*1\s*,\s*([A-Z_][A-Za-z0-9_]*))/
    HEADER_REGEX         = /cowboy_req:(?:header|parse_header)\s*\(\s*(?:<<\s*"([^"]+)"\s*>>|~[bB]?"([^"]+)")/
    FORM_RESULT          = /\{\s*ok\s*,\s*([A-Z_]\w*|\[\s*\{\s*<<\s*"[^"]+"\s*>>\s*,\s*\w+\s*\}\s*\])\s*,\s*\w+\s*\}\s*=\s*cowboy_req:read_urlencoded_body\s*\(/
    URLENCODED_REGEX     = /cowboy_req:read_urlencoded_body\s*\(/
    READ_BODY_REGEX      = /cowboy_req:read_(?:body|part(?:_body)?)\s*\(/
    # A match_qs field is either a bare atom (`id`) or a constraint tuple
    # whose first element is the field name (`{token, nonempty}`,
    # `{page, int, 1}`). Only that leading atom is the parameter — the
    # rest is the constraint and its default.
    QS_FIELD_REGEX = /\A\{?\s*(?:'((?:[^'\\]|\\.)*)'|([a-z][A-Za-z0-9_@]*))/

    # Verbs that can carry a request body. Handler params are collected
    # per module rather than per clause, so a module that both serves GET
    # and reads a body on POST would otherwise hang a body param off its
    # GET route.
    BODY_VERBS = Set{"POST", "PUT", "PATCH", "ANY"}

    record HandlerInfo, methods : Array(String), params : Array(Param)
    private record RawRouteEntry, line : Int32, span : String, is_trail : Bool, is_compiled : Bool
    private record FileRoutes, path : String, current_module : String?, cleaned : String, entries : Array(RawRouteEntry)

    @handler_cache = {} of String => HandlerInfo?
    @cleaned_cache = {} of String => String

    def analyze
      erlang_files = scan_target_files.select { |path| scan_accepts?(path) }
      return @result if erlang_files.empty?

      module_index = build_module_index(erlang_files)

      # Extract raw route entries in parallel while preserving input order,
      # then resolve handler metadata and emit endpoints on this fiber.
      file_results = ordered_scan_files(erlang_files) do |path|
        content = read_file_content(path)
        # Cheap reject before the comment strip: a file with neither a
        # `{"/…` / `{<<"/…` tuple nor a `trails:trail(` call can't hold routes.
        has_tuple = content.includes?('{') && content.matches?(ROUTE_TUPLE_START)
        has_trail = content.includes?("trails:trail") && content.matches?(TRAIL_CALL_START)
        next unless has_tuple || has_trail

        extract_file_routes(path, content, has_tuple, has_trail)
      end

      file_results.each do |file_routes|
        @cleaned_cache[file_routes.path] = file_routes.cleaned
      end

      file_results.each do |file_routes|
        file_routes.entries.each do |raw|
          emit_route(file_routes.path, raw.line, raw.span, raw.is_trail, raw.is_compiled, file_routes.current_module, module_index)
        end
      end

      @result
    end

    def analyze_file(path : String) : Array(Endpoint)
      [] of Endpoint
    end

    # Erlang requires the module name to match the file name, so the
    # basename is a reliable index key. Stores all candidate paths per
    # `{base, module}` so umbrella repos and multi-example trees resolve
    # each handler to its nearest sibling module.
    private def build_module_index(files : Array(String)) : Hash(Tuple(String, String), Array(String))
      index = {} of Tuple(String, String) => Array(String)
      files.each do |path|
        next unless path.ends_with?(".erl")
        key = {configured_base_for(path), File.basename(path, ".erl")}
        (index[key] ||= [] of String) << path
      end
      index
    end

    private def resolve_handler_path(route_path : String,
                                     handler : String,
                                     module_index : Hash(Tuple(String, String), Array(String))) : String?
      candidates = module_index[{configured_base_for(route_path), handler}]?
      return unless candidates
      return candidates[0] if candidates.size == 1

      route_dir = File.dirname(route_path)
      best = candidates[0]
      best_score = common_dir_prefix_len(route_dir, File.dirname(best))
      candidates[1..].each do |candidate|
        score = common_dir_prefix_len(route_dir, File.dirname(candidate))
        if score > best_score
          best = candidate
          best_score = score
        end
      end
      best
    end

    private def common_dir_prefix_len(a : String, b : String) : Int32
      a_bytes = a.to_slice
      b_bytes = b.to_slice
      limit = Math.min(a_bytes.size, b_bytes.size)
      i = 0
      common_dirs = 0
      while i < limit && a_bytes[i] == b_bytes[i]
        common_dirs += 1 if a_bytes[i] == '/'.ord
        i += 1
      end
      if i == a_bytes.size && (i == b_bytes.size || b_bytes[i] == '/'.ord)
        common_dirs += 1
      elsif i == b_bytes.size && a_bytes[i] == '/'.ord
        common_dirs += 1
      end
      common_dirs
    end

    private def extract_file_routes(path : String, content : String, has_tuple : Bool, has_trail : Bool) : FileRoutes
      cleaned = Helper.mask_ifdef_test(Helper.strip_erlang_comments(content))
      current_module = if m = cleaned.match(MODULE_DECL_REGEX)
                         m[1]? || m[2]?
                       elsif path.ends_with?(".erl")
                         File.basename(path, ".erl")
                       end
      entries = [] of RawRouteEntry
      route_table_file = File.basename(path).matches?(ROUTE_TABLE_FILENAME)
      compile_ranges = [] of Tuple(Int32, Int32)
      if has_tuple && cleaned.includes?("cowboy_router:compile")
        compile_offset = 0
        while m = COMPILE_CALL_START.match(cleaned, compile_offset)
          open_idx = m.byte_end(0) - 1
          if span = balanced_span(cleaned, open_idx, '(', ')')
            compile_ranges << {open_idx, open_idx + span.bytesize - 1}
          end
          compile_offset = m.end(0)
        end
      end

      compile_range_idx = 0
      line_no = 0
      line_byte_offset = 0

      cleaned.each_line(chomp: false) do |line|
        line_no += 1
        if has_tuple && line.includes?('{')
          offset = 0
          while m = ROUTE_TUPLE_START.match(line, offset)
            byte_start = line_byte_offset + m.byte_begin(0)
            if tuple = balanced_span(cleaned, byte_start, '{', '}', MAX_TUPLE_LINES)
              while compile_range_idx < compile_ranges.size && byte_start > compile_ranges[compile_range_idx][1]
                compile_range_idx += 1
              end
              compiled = route_table_file
              if !compiled && (range = compile_ranges[compile_range_idx]?)
                compiled = byte_start > range[0] && byte_start < range[1]
              end
              entries << RawRouteEntry.new(line_no, tuple, false, compiled)
            end
            offset = m.begin(0) + 1
          end
        end

        if has_trail && line.includes?("trails:trail")
          offset = 0
          while m = TRAIL_CALL_START.match(line, offset)
            byte_start = line_byte_offset + m.byte_end(0) - 1
            if call = balanced_span(cleaned, byte_start, '(', ')', MAX_TUPLE_LINES)
              entries << RawRouteEntry.new(line_no, call, true, false)
            end
            offset = m.end(0)
          end
        end

        line_byte_offset += line.bytesize
      end

      FileRoutes.new(path, current_module, cleaned, entries)
    end

    # Returns the text of the balanced `open_char`..`close_char` span
    # beginning at byte offset `open_idx`, delimiters included, or nil if
    # it never closes within `max_newlines` lines. Quoted strings, atoms,
    # and Erlang `$c` character literals are skipped so a delimiter inside
    # `"{"` or `${` doesn't unbalance the count.
    private def balanced_span(text : String,
                              open_idx : Int32,
                              open_char : Char,
                              close_char : Char,
                              max_newlines : Int32 = Int32::MAX) : String?
      bytes = text.to_slice
      size = bytes.size
      open_byte = open_char.ord.to_u8
      close_byte = close_char.ord.to_u8
      return if open_idx < 0 || open_idx >= size || bytes[open_idx] != open_byte

      depth = 0
      newlines = 0
      i = open_idx
      while i < size
        b = bytes[i]

        if b == '$'.ord && i + 1 < size
          nxt = bytes[i + 1]
          i += 2
          i += 1 if nxt == '\\'.ord && i < size
          next
        end

        if b == '"'.ord || b == '\''.ord
          quote = b
          i += 1
          while i < size
            ch = bytes[i]
            if ch == '\\'.ord && i + 1 < size
              i += 2
              next
            end
            if ch == '\n'.ord
              newlines += 1
              return if newlines > max_newlines
              if quote == '\''.ord
                i += 1
                break
              end
            end
            i += 1
            break if ch == quote
          end
          next
        end

        if b == '\n'.ord
          newlines += 1
          return if newlines > max_newlines
        elsif b == open_byte
          depth += 1
        elsif b == close_byte
          depth -= 1
          return text.byte_slice(open_idx, i - open_idx + 1) if depth == 0
        end

        i += 1
      end

      nil
    end

    private def emit_route(path : String,
                           line : Int32,
                           span : String,
                           is_trail : Bool,
                           is_compiled : Bool,
                           current_module : String?,
                           module_index : Hash(Tuple(String, String), Array(String)))
      # `{Path, handler, State} || {Path, State} <- Routes` builds the
      # table by list comprehension. The tuple is shaped exactly like a
      # literal route, but its path comes from the generator, so anything
      # read out of the template would be fiction.
      return if span.includes?("||")

      elements = split_top_level(span[1...-1])
      if is_trail
        # `trails:trail(PathMatch, Handler [, Opts [, Metadata]])`
        return unless elements.size >= 2 && elements.size <= 4
      else
        # Cowboy dispatch entries are exactly 3- or 4-element tuples. A
        # shorter one is some other tuple that happens to lead with a path.
        return unless elements.size == 3 || elements.size == 4
      end

      is_catchall = !is_trail && elements[0].strip == "'_'"
      path_match = is_catchall ? "/[...]" : extract_path_literal(elements[0])
      return unless path_match

      # `{PathMatch, Constraints, Handler, State}` always puts the handler
      # in slot 2, even when constraints are supplied through a macro.
      handler_raw = !is_trail && elements.size == 4 ? elements[2] : elements[1]
      handler = normalize_handler(handler_raw, current_module)
      return unless handler

      info = handler_info(handler, path, module_index)
      return if info.nil? && NON_HANDLER_ATOMS.includes?(handler)
      return if info.nil? && !is_compiled && !is_trail
      # A catch-all `{'_', Handler, State}` tuple is only emitted when the
      # handler resolves to a real module in the codebase (or `cowboy_static`),
      # preventing false positives on unrelated wildcard 3-tuples.
      return if is_catchall && info.nil? && handler != STATIC_HANDLER

      url, path_params = Helper.parse_cowboy_path(path_match)

      methods = info ? info.methods : [] of String
      if methods.empty?
        methods = handler == STATIC_HANDLER ? ["GET", "HEAD"] : ["ANY"]
      end

      methods.each do |method|
        params = path_params.dup
        if info
          seen = params.map(&.name).to_set
          info.params.each do |param|
            next if param.param_type == "path" && seen.includes?(param.name)
            next if param.param_type.in?("body", "form") && !BODY_VERBS.includes?(method)
            params << param
          end
        end

        details = Details.new(PathInfo.new(path, line))
        @result << Endpoint.new(url, method, params, details)
      end
    end

    private def extract_path_literal(element : String) : String?
      m = element.match(PATH_LITERAL)
      return unless m
      m[1]? || m[2]? || m[3]?
    end

    # The handler slot is a module atom (`user_handler`), a quoted atom,
    # `?MODULE`, or a `{Module, Function}` pair. Anything else means this
    # tuple was never a route.
    private def normalize_handler(raw : String, current_module : String? = nil) : String?
      candidate = raw.strip
      if candidate.starts_with?('{')
        inner = split_top_level(candidate[1...-1])
        return if inner.empty?
        candidate = inner[0].strip
      end
      return current_module if candidate == "?MODULE"
      quoted = candidate.starts_with?('\'') && candidate.ends_with?('\'')
      if quoted
        candidate = candidate[1...-1]
        return unless candidate.matches?(QUOTED_HANDLER_ATOM)
      else
        return unless candidate.matches?(HANDLER_ATOM)
      end
      candidate
    end

    private def handler_info(handler : String,
                             route_path : String,
                             module_index : Hash(Tuple(String, String), Array(String))) : HandlerInfo?
      return if handler == STATIC_HANDLER

      handler_path = resolve_handler_path(route_path, handler, module_index)
      return unless handler_path

      return @handler_cache[handler_path] if @handler_cache.has_key?(handler_path)

      info = parse_handler(handler_path)
      @handler_cache[handler_path] = info
      info
    end

    private def parse_handler(path : String) : HandlerInfo
      content = @cleaned_cache[path]? || Helper.mask_ifdef_test(Helper.strip_erlang_comments(read_file_content(path)))

      HandlerInfo.new(handler_methods(content), handler_params(content))
    end

    private def handler_methods(content : String) : Array(String)
      methods = [] of String
      seen = Set(String).new

      # A REST handler declares its verbs outright (possibly across multiple clauses).
      content.scan(ALLOWED_METHODS_REGEX) do |m|
        m[1].scan(METHOD_BINARY_REGEX) do |binary|
          raw_verb = binary[1]? || binary[2]?
          next unless raw_verb
          verb = raw_verb.upcase
          methods << verb if HTTP_VERBS.includes?(verb) && seen.add?(verb)
        end
      end
      return methods unless methods.empty?

      # A plain handler branches on `cowboy_req:method/1` instead. Cowboy
      # always returns uppercase HTTP verb binaries (`<<"GET">>`), so require
      # function and case clause heads rather than every uppercase binary in
      # a JSON response. Some handlers pass the method into a helper function
      # instead of branching in a `case` expression.
      if content.matches?(REQ_METHOD_REGEX)
        content.scan(METHOD_FUNCTION_HEAD_REGEX) do |clause|
          verb = clause[1]? || clause[2]? || clause[3]?
          methods << verb if verb && HTTP_VERBS.includes?(verb) && seen.add?(verb)
        end
        content.scan(METHOD_CASE_BRANCH_REGEX) do |binary|
          verb = binary[1]? || binary[2]?
          methods << verb if verb && HTTP_VERBS.includes?(verb) && seen.add?(verb)
        end
        return methods unless methods.empty?
      end

      # Cowboy REST defaults `allowed_methods/2` to GET/HEAD/OPTIONS when
      # omitted. `content_types_accepted/2` alone does not enable write verbs;
      # applications must declare them in `allowed_methods/2`.
      if content.matches?(COWBOY_REST_REGEX)
        methods.concat(["GET", "HEAD", "OPTIONS"])
      end

      methods
    end

    private def handler_params(content : String) : Array(Param)
      return [] of Param unless content.includes?("cowboy_req:")

      params = [] of Param
      seen = Set(Tuple(String, String)).new

      content.scan(BINDING_REGEX) do |m|
        if name = m[1]? || m[2]?
          params << Param.new(name, "", "path") if seen.add?({name, "path"})
        end
      end

      content.scan(BINDINGS_MAP_MATCH) do |m|
        m[1].scan(MAP_ATOM_KEY_REGEX) do |k|
          if name = k[1]? || k[2]?
            params << Param.new(name, "", "path") if seen.add?({name, "path"})
          end
        end
      end

      each_field_list(content, MATCH_QS_START) do |field|
        params << Param.new(field, "", "query") if seen.add?({field, "query"})
      end

      each_field_list(content, MATCH_COOKIE_START) do |field|
        params << Param.new(field, "", "cookie") if seen.add?({field, "cookie"})
      end

      qs_vars = Set(String).new
      content.scan(PARSE_QS_ASSIGN) { |m| qs_vars.add(m[1]) }
      cookie_vars = Set(String).new
      content.scan(PARSE_COOKIES_ASSIGN) { |m| cookie_vars.add(m[1]) }

      # read_urlencoded_body returns {ok, Pairs, Req}. Cowboy handlers
      # either match a single pair directly or look up a key in Pairs.
      form_vars = Set(String).new
      content.scan(FORM_RESULT) do |m|
        if name = m[1].match(/"([^"]+)"/).try(&.[1])
          params << Param.new(name, "", "form") if seen.add?({name, "form"})
        elsif m[1] != "_"
          form_vars << m[1]
        end
      end

      if !qs_vars.empty? || !cookie_vars.empty? || !form_vars.empty?
        content.scan(PROPLIST_LOOKUP_RE) do |m|
          key = m[1]? || m[2]? || m[4]? || m[5]?
          var = m[3]? || m[6]?
          next unless key && var
          if qs_vars.includes?(var)
            params << Param.new(key, "", "query") if seen.add?({key, "query"})
          elsif form_vars.includes?(var)
            params << Param.new(key, "", "form") if seen.add?({key, "form"})
          elsif cookie_vars.includes?(var)
            params << Param.new(key, "", "cookie") if seen.add?({key, "cookie"})
          end
        end
      end

      content.scan(HEADER_REGEX) do |m|
        name = m[1]? || m[2]?
        params << Param.new(name, "", "header") if name && seen.add?({name, "header"})
      end

      if content.matches?(URLENCODED_REGEX)
        params << Param.new("body", "Form", "body") unless params.any? { |param| param.param_type == "form" }
      elsif content.matches?(READ_BODY_REGEX)
        params << Param.new("body", "", "body") if seen.add?({"body", "body"})
      end

      params
    end

    # Yields each field name from every `[...]` list introduced by
    # `start_regex`. The list is read by balanced scan rather than by a
    # `[^\]]*` capture, which would stop at the first inner `]` — and
    # constraint entries such as `{fields, [], undefined}` embed one.
    private def each_field_list(content : String, start_regex : Regex, &)
      offset = 0
      while m = start_regex.match(content, offset)
        bracket = m.byte_end(0) - 1
        if list = balanced_span(content, bracket, '[', ']')
          split_top_level(list[1...-1]).each do |entry|
            if field = entry.match(QS_FIELD_REGEX)
              if name = field[1]? || field[2]?
                yield name
              end
            end
          end
        end
        offset = m.end(0)
      end
    end

    # `Rules::JAVA` except that a closer at depth 0 is NOT clamped: the
    # bare `depth -= 1` of the body this replaces drives depth negative on
    # a fragment that closes a bracket the caller's regex already sliced
    # away (`")x, y"`), which suppresses every later split. Preserved
    # verbatim because it is observable on exactly the unbalanced input
    # `each_qs_field` hands over.
    #
    # The original pushed interior parts unstripped and dropped the tail
    # only when `tail.strip.empty?`, then ran `parts.map(&.strip)` over
    # everything. That is `strip: true` + `Empties::DropTrailing`: the
    # emptiness test is on the stripped tail either way.
    #
    # File-local because cowboy is the only splitter combining
    # `clamp: false` with stripping.
    SPLIT_TOP_LEVEL_RULES = Noir::TopLevelSplit::Rules.new(
      nest: Noir::TopLevelSplit::Nest::Paren | Noir::TopLevelSplit::Nest::Bracket |
            Noir::TopLevelSplit::Nest::Brace,
      quotes: "\"'",
      escape: Noir::TopLevelSplit::Escape::InQuotes,
      strip: true,
      empties: Noir::TopLevelSplit::Empties::DropTrailing,
      per_kind: false,
      clamp: false,
    )

    # Splits an Erlang tuple/list body on its top-level commas, ignoring
    # commas nested in strings, quoted atoms, tuples, lists or binaries.
    private def split_top_level(body : String) : Array(String)
      Noir::TopLevelSplit.split(body, ',', SPLIT_TOP_LEVEL_RULES)
    end
  end
end
