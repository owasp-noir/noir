require "../../../models/analyzer"
require "../../../miniparsers/cpp_callee_extractor"
require "../../engines/c_engine"
require "../../../utils/top_level_split"
require "wait_group"

module Analyzer::Cpp
  class Drogon < Analyzer
    analyzer_for "cpp_drogon"

    CPP_EXTENSIONS = [".cpp", ".cc", ".cxx", ".h", ".hpp"]
    alias HandlerTarget = Tuple(String?, String)
    alias SourceRange = Tuple(Int32, Int32)
    # A controller class body span plus the URL prefix Drogon derives from its
    # fully-qualified name (namespaces + class), e.g. `api::v1::ApiTest` → `/api/v1/ApiTest`.
    alias ControllerScope = Tuple(Int32, Int32, String)

    HTTP_METHODS = {
      "Get"     => "GET",
      "Post"    => "POST",
      "Put"     => "PUT",
      "Delete"  => "DELETE",
      "Patch"   => "PATCH",
      "Head"    => "HEAD",
      "Options" => "OPTIONS",
    }

    # `{Get, Post}` method list: a flat brace block holding a verb anywhere,
    # so filters may precede verbs (`{"LoginFilter", Delete}`) and the block
    # may follow a type (`std::vector<internal::HttpConstraint>{Patch}`).
    METHOD_BLOCK = /\{([^{}]*\b(?:Get|Post|Put|Delete|Patch|Head|Options)\b[^{}]*)\}/

    REGEX_REGISTER_HANDLER = /app\(\)\s*\.?\s*(registerHandler(?:ViaRegex)?)\s*\(/

    # Crystal recompiles an interpolated regex literal on every evaluation
    # (a full PCRE2 JIT compile). The macro set is fixed, so precompile its
    # matchers once; the method/class matchers interpolate discovered names
    # and are memoized per name instead.
    alias MacroCall = Tuple(Array(String), Int32)
    MACRO_CALL_RE = /\b(METHOD_ADD|ADD_METHOD_TO|ADD_METHOD_VIA_REGEX|PATH_ADD|WS_PATH_ADD|WS_ADD_PATH_VIA_REGEX)\s*\(/
    @method_def_regexes = Hash(String, Regex).new
    @class_decl_regexes = Hash(String, Regex).new

    # Precompiled union for the per-file evidence gate in `analyze`, so it
    # costs a single PCRE2 match instead of up to eight naive substring
    # scans.
    EVIDENCE_RE = Regex.union("drogon", "registerHandler", "PATH_LIST_BEGIN", "PATH_ADD",
      "METHOD_LIST_BEGIN", "METHOD_ADD", "ADD_METHOD_TO", "ADD_METHOD_VIA_REGEX")

    # extract_params's per-line JSON-body-access check is used twice (once
    # positively, once negated) on the same line buffer; precompile it once
    # instead of repeating the two-way includes? OR each time.
    JSON_ACCESS_RE = Regex.union("->getJsonObject(", "->getJsonValue(")
    PARAM_ACCESSORS = {
      /->\s*getParameter\s*\(\s*"([^"]+)"/,
      /->\s*getOptionalParameter\s*<[^>]*>\s*\(\s*"([^"]+)"/,
      /->\s*getHeader\s*\(\s*"([^"]+)"/,
      /->\s*getCookie\s*\(\s*"([^"]+)"/,
    }
    BODY_ACCESS_RE = /->\s*(body|getBody)\s*\(\s*\)/

    def analyze
      include_callee = callees_needed?

      begin
        locator = CodeLocator.instance
        files = CPP_EXTENSIONS.flat_map { |ext| locator.files_by_extension(ext) }

        parallel_analyze(files) do |path|
          next unless CPP_EXTENSIONS.any? { |ext| path.ends_with?(ext) }
          next if CEngine.test_path?(base_relative_path(path))

          content = read_file_content(path)
          next unless content.matches?(EVIDENCE_RE)

          analyze_file(path, content, include_callee)
        end
      rescue e
        logger.debug "Drogon analyzer failed: #{e.message}"
      end

      @result
    end

    def analyze_file(path : String, content : String, include_callee : Bool = false)
      # Blank out comments first so commented-out routes and documentation
      # examples (e.g. `/** ADD_METHOD_TO(...) */`) are never mistaken for code.
      content = Noir::CppCalleeExtractor.strip_comments(content)
      line_index = Noir::CppCalleeExtractor::LineIndex.new(content)

      extract_register_handler_endpoints(path, content, include_callee, line_index).each do |endpoint|
        @result << endpoint
      end

      extract_macro_endpoints(path, content, include_callee, line_index).each do |endpoint|
        @result << endpoint
      end
    end

    private def extract_register_handler_endpoints(path : String, content : String, include_callee : Bool,
                                                  line_index : Noir::CppCalleeExtractor::LineIndex) : Array(Endpoint)
      endpoints = [] of Endpoint

      # For each registerHandler("/path") call, the method list `{Get, Post}`
      # is a top-level argument after the handler. Everything is bounded by
      # the call's own parentheses so a call without a method list (Drogon
      # then accepts GET) never borrows the next call's list or lambda.
      # Each call's scans stop at the next call, so an unclosed `(` costs one
      # call's worth of text rather than the rest of the file.
      matches = [] of Regex::MatchData
      Noir::CppCalleeExtractor.each_code_match(content, REGEX_REGISTER_HANDLER) { |match| matches << match }
      line_number = 1
      line_pos = 0

      matches.each_with_index do |match, match_index|
        match_start = match.byte_begin(0)
        limit = matches[match_index + 1]?.try(&.byte_begin(0)) || content.bytesize
        open_paren = match.byte_end(0) - 1
        close_paren = Noir::CppCalleeExtractor.find_matching_delimiter(content, open_paren, '(', ')', limit)
        call_end = close_paren || limit

        args = if close_paren
                 split_top_level_args(content.byte_slice(open_paren + 1, close_paren - open_paren - 1))
               else
                 [] of String
               end
        raw_route = unquote(args.first? || "") || next
        via_regex = match[1].includes?("ViaRegex")
        clean_path, path_params, query_params = normalize_drogon_path(raw_route, via_regex)
        method_list = args.skip(2).reverse_each.compact_map do |arg|
          arg.match(METHOD_BLOCK)
        end.first?
        methods = method_list ? parse_methods(method_list[1]) : ["GET"]

        line_number += content.to_slice[line_pos, match_start - line_pos].count('\n'.ord.to_u8)
        line_pos = match_start
        callees = include_callee ? callees_for_block_after(content, path, match_start, call_end, line_index) : [] of Noir::CppCalleeExtractor::Entry
        route_params = params_for_register_handler(content, match_start, call_end, args, line_index)

        methods.each do |m|
          details = Details.new(PathInfo.new(path, line_number))
          endpoint = Endpoint.new(clean_path, m, details)
          path_params.each { |p| add_endpoint_param(endpoint, p) }
          query_params.each { |p| add_endpoint_param(endpoint, p) }
          route_params.each { |p| add_endpoint_param(endpoint, p) }
          Noir::CppCalleeExtractor.attach_to(endpoint, callees) if include_callee
          endpoints << endpoint
        end
      end

      endpoints
    end

    # Handles the controller-style routing macros, all of which may span
    # several lines (Drogon's own clang-format wraps them). Each macro call is
    # located by name and its arguments parsed against balanced parentheses, so
    # multi-line invocations are extracted reliably:
    #
    #   METHOD_ADD(Ctrl::fn, "/path", Get)        — relative to the controller path
    #   ADD_METHOD_TO(Ctrl::fn, "/path", Get)     — absolute path
    #   ADD_METHOD_VIA_REGEX(Ctrl::fn, "/re", Get)— absolute regex path
    #   PATH_ADD("/path", Get)                    — HttpSimpleController, absolute path
    private def extract_macro_endpoints(path : String, content : String, include_callee : Bool,
                                        line_index : Noir::CppCalleeExtractor::LineIndex) : Array(Endpoint)
      endpoints = [] of Endpoint
      scopes = controller_scopes(content)
      calls = indexed_macro_calls(content)

      # METHOD_ADD: path is relative to the controller class path prefix.
      each_macro_call(calls, "METHOD_ADD") do |args, call_start|
        next if args.size < 2
        raw_path = unquote(args[1])
        next unless raw_path
        body = extract_method_body(content, normalize_handler_target(args[0]), line_index)
        full = join_controller_path(controller_scope_at(scopes, call_start).try(&.[2]), raw_path)
        add_macro_endpoints(endpoints, path, content, full, args[2..], body, include_callee, call_start, line_index)
      end

      # ADD_METHOD_TO: absolute path.
      each_macro_call(calls, "ADD_METHOD_TO") do |args, call_start|
        next if args.size < 2
        raw_path = unquote(args[1])
        next unless raw_path
        body = extract_method_body(content, normalize_handler_target(args[0]), line_index)
        add_macro_endpoints(endpoints, path, content, raw_path, args[2..], body, include_callee, call_start, line_index)
      end

      # ADD_METHOD_VIA_REGEX: absolute regex path.
      each_macro_call(calls, "ADD_METHOD_VIA_REGEX") do |args, call_start|
        next if args.size < 2
        raw_path = unquote(args[1])
        next unless raw_path
        body = extract_method_body(content, normalize_handler_target(args[0]), line_index)
        add_macro_endpoints(endpoints, path, content, raw_path, args[2..], body, include_callee, call_start, line_index, via_regex: true)
      end

      # Every PATH_ADD on an HttpSimpleController dispatches to its request handler.
      each_macro_call(calls, "PATH_ADD") do |args, call_start|
        next if args.empty?
        raw_path = unquote(args[0])
        next unless raw_path
        body = controller_handler_body(content, controller_scope_at(scopes, call_start), "asyncHandleHttpRequest", line_index)
        add_macro_endpoints(endpoints, path, content, raw_path, args[1..], body, include_callee, call_start, line_index)
      end

      # WS_PATH_ADD: WebSocketController, absolute path, upgrade is an HTTP GET.
      each_macro_call(calls, "WS_PATH_ADD") do |args, call_start|
        next if args.empty?
        raw_path = unquote(args[0])
        next unless raw_path
        body = controller_handler_body(content, controller_scope_at(scopes, call_start), "handleNewConnection", line_index)
        add_macro_endpoints(endpoints, path, content, raw_path, args[1..], body, include_callee, call_start, line_index, protocol: "ws")
      end

      # WS_ADD_PATH_VIA_REGEX: WebSocketController, absolute regex path.
      each_macro_call(calls, "WS_ADD_PATH_VIA_REGEX") do |args, call_start|
        next if args.empty?
        raw_path = unquote(args[0])
        next unless raw_path
        body = controller_handler_body(content, controller_scope_at(scopes, call_start), "handleNewConnection", line_index)
        add_macro_endpoints(endpoints, path, content, raw_path, args[1..], body, include_callee, call_start, line_index, via_regex: true, protocol: "ws")
      end

      endpoints
    end

    private def add_macro_endpoints(endpoints : Array(Endpoint),
                                    path : String,
                                    content : String,
                                    raw_path : String,
                                    method_args : Array(String),
                                    handler_body : Tuple(String, Int32)?,
                                    include_callee : Bool,
                                    call_start : Int32,
                                    line_index : Noir::CppCalleeExtractor::LineIndex,
                                    via_regex : Bool = false,
                                    protocol : String = "http")
      clean_path, path_params, query_params = normalize_drogon_path(raw_path, via_regex)
      methods = parse_methods(method_args.reject(&.lstrip.starts_with?('"')).join(","))
      line_number = Noir::CppCalleeExtractor.line_number_for(content, call_start, line_index)

      handler_params = [] of Param
      handler_callees = [] of Noir::CppCalleeExtractor::Entry
      if handler_body
        body, start_line = handler_body
        handler_params = extract_params(body.lines)
        handler_callees = Noir::CppCalleeExtractor.callees_for_body(body, path, start_line) if include_callee
      end

      methods.each do |m|
        details = Details.new(PathInfo.new(path, line_number))
        endpoint = Endpoint.new(clean_path, m, details)
        endpoint.protocol = protocol unless protocol == "http"
        path_params.each { |p| add_endpoint_param(endpoint, p) }
        query_params.each { |p| add_endpoint_param(endpoint, p) }
        handler_params.each { |p| add_endpoint_param(endpoint, p) }
        Noir::CppCalleeExtractor.attach_to(endpoint, handler_callees) if include_callee
        endpoints << endpoint
      end
    end

    private def indexed_macro_calls(content : String) : Hash(String, Array(MacroCall))
      calls = Hash(String, Array(MacroCall)).new
      Noir::CppCalleeExtractor.each_code_match(content, MACRO_CALL_RE) do |match|
        call_start = match.byte_begin(0)
        open_paren = match.byte_end(0) - 1
        close_paren = Noir::CppCalleeExtractor.find_matching_delimiter(content, open_paren, '(', ')') || next
        args = split_top_level_args(content.byte_slice(open_paren + 1, close_paren - open_paren - 1))
        (calls[match[1]] ||= [] of MacroCall) << {args, call_start}
      end
      calls
    end

    private def each_macro_call(calls : Hash(String, Array(MacroCall)), macro_name : String,
                                &block : Array(String), Int32 ->)
      calls[macro_name]?.try &.each do |args, call_start|
        block.call(args, call_start)
      end
    end

    private def unquote(raw : String) : String?
      Noir::CppCalleeExtractor.string_literal_value(raw)
    end

    # Drogon prefixes METHOD_ADD paths with the controller's fully-qualified
    # name (namespaces joined by `/`, then the class name). Empty patterns map
    # to the bare prefix; relative patterns are appended with a separator.
    private def join_controller_path(prefix : String?, pattern : String) : String
      if prefix.nil?
        return pattern.starts_with?("/") ? pattern : "/#{pattern}"
      end

      if pattern.empty?
        prefix
      elsif pattern.starts_with?("/")
        prefix + pattern
      else
        "#{prefix}/#{pattern}"
      end
    end

    private def controller_scope_at(scopes : Array(ControllerScope), pos : Int32) : ControllerScope?
      best : ControllerScope? = nil
      scopes.each do |scope|
        open_brace, close_brace, _ = scope
        next unless pos > open_brace && pos < close_brace
        best = scope if best.nil? || (close_brace - open_brace) < (best[1] - best[0])
      end
      best
    end

    private def controller_handler_body(content : String, scope : ControllerScope?, method_name : String,
                                        line_index : Noir::CppCalleeExtractor::LineIndex) : Tuple(String, Int32)?
      return unless scope

      open_brace, close_brace, prefix = scope
      body = extract_method_body_in_range(content, method_name, {open_brace + 1, close_brace}, line_index)
      return body if body

      owner = prefix.split('/').last
      extract_method_body_in_range(content, "#{Regex.escape(owner)}\\s*::\\s*#{method_name}", {0, content.bytesize}, line_index)
    end

    # Collects every class/struct body in the file together with the URL prefix
    # Drogon would derive for a controller of that name.
    private def controller_scopes(content : String) : Array(ControllerScope)
      scopes = [] of ControllerScope
      content.scan(/\b(?:class|struct)\s+([A-Za-z_][A-Za-z0-9_]*)\b/) do |match|
        class_start = (content.char_index_to_byte_index(match.begin(0) || 0)) || 0
        open_brace = Noir::CppCalleeExtractor.find_next_code_char(content, '{', class_start)
        next unless open_brace

        # Skip forward declarations (`class Foo;`) and `using`/typedef noise.
        semicolon = Noir::CppCalleeExtractor.find_next_code_char(content, ';', class_start)
        next if semicolon && semicolon < open_brace

        close_brace = Noir::CppCalleeExtractor.find_matching_delimiter(content, open_brace, '{', '}')
        next unless close_brace

        namespaces = enclosing_namespaces(content, class_start)
        prefix = "/" + (namespaces + [match[1]]).join("/")
        scopes << {open_brace, close_brace, prefix}
      end
      scopes
    end

    private def enclosing_namespaces(content : String, target : Int32) : Array(String)
      found = [] of Tuple(Int32, String)
      content.scan(/\bnamespace\s+([A-Za-z_][A-Za-z0-9_]*(?:\s*::\s*[A-Za-z_][A-Za-z0-9_]*)*)\s*\{/) do |match|
        ns_start = (content.char_index_to_byte_index(match.begin(0) || 0)) || 0
        open_brace = Noir::CppCalleeExtractor.find_next_code_char(content, '{', ns_start)
        next unless open_brace
        next if open_brace >= target

        close_brace = Noir::CppCalleeExtractor.find_matching_delimiter(content, open_brace, '{', '}')
        next unless close_brace
        next unless target > open_brace && target < close_brace

        found << {open_brace, match[1].gsub(/\s+/, "")}
      end

      found.sort_by!(&.[0])
      found.flat_map { |_, name| name.split("::") }
    end

    private def callees_for_block_after(content : String, path : String, search_start : Int32, limit : Int32,
                                        line_index : Noir::CppCalleeExtractor::LineIndex) : Array(Noir::CppCalleeExtractor::Entry)
      block = Noir::CppCalleeExtractor.extract_block_after(content, search_start, limit, line_index: line_index)
      return [] of Noir::CppCalleeExtractor::Entry unless block

      body, start_line = block
      Noir::CppCalleeExtractor.callees_for_body(body, path, start_line)
    end

    private def params_for_register_handler(content : String, search_start : Int32, limit : Int32, args : Array(String),
                                            line_index : Noir::CppCalleeExtractor::LineIndex) : Array(Param)
      if block = Noir::CppCalleeExtractor.extract_block_after(content, search_start, limit, line_index: line_index)
        params = extract_params(block[0].lines)
        return params unless params.empty?
      end

      handler_target = handler_target_for_register_handler(args)
      return [] of Param unless handler_target

      params_for_handler(content, handler_target, line_index)
    end

    private def params_for_handler(content : String, handler_target : HandlerTarget,
                                   line_index : Noir::CppCalleeExtractor::LineIndex) : Array(Param)
      block = extract_method_body(content, handler_target, line_index)
      return [] of Param unless block

      body, _ = block
      extract_params(body.lines)
    end

    private def handler_target_for_register_handler(args : Array(String)) : HandlerTarget?
      return if args.size < 2

      raw_handler = args[1].strip
      return if raw_handler.empty?
      return if raw_handler.includes?("[]") || raw_handler.includes?("lambda")

      normalize_handler_target(raw_handler)
    end

    # Delegates to the shared splitter; `Rules::CPP` reproduces this file's
    # previous hand-rolled loop exactly (double quotes only, backslash escapes
    # inside quotes, per-kind clamped depth, trailing empty dropped).
    private def split_top_level_args(raw : String) : Array(String)
      Noir::TopLevelSplit.split(raw, ',', Noir::TopLevelSplit::Rules::CPP)
    end

    private def extract_method_body(content : String, handler_target : HandlerTarget,
                                    line_index : Noir::CppCalleeExtractor::LineIndex) : Tuple(String, Int32)?
      owner, method_name = handler_target
      return if method_name.empty?

      if owner
        class_range = class_body_range(content, owner)
        if class_range
          body = extract_method_body_in_range(content, Regex.escape(method_name), class_range, line_index)
          return body if body
        end

        extract_method_body_in_range(content, "#{Regex.escape(owner)}\\s*::\\s*#{Regex.escape(method_name)}", {0, content.bytesize}, line_index)
      else
        extract_method_body_in_range(content, Regex.escape(method_name), {0, content.bytesize}, line_index)
      end
    end

    private def extract_method_body_in_range(content : String, method_pattern : String, range : SourceRange,
                                             line_index : Noir::CppCalleeExtractor::LineIndex) : Tuple(String, Int32)?
      range_start, range_end = range
      method_regex = @method_def_regexes[method_pattern] ||= /\b#{method_pattern}\s*\(/
      content.scan(method_regex) do |match|
        match_start = (content.char_index_to_byte_index(match.begin(0) || 0)) || 0
        next if match_start < range_start || match_start >= range_end
        next if call_context?(content, match_start)

        open_paren = Noir::CppCalleeExtractor.find_next_code_char(content, '(', match_start)
        next unless open_paren

        close_paren = Noir::CppCalleeExtractor.find_matching_delimiter(content, open_paren, '(', ')')
        next unless close_paren

        body_open = Noir::CppCalleeExtractor.find_next_code_char(content, '{', close_paren + 1)
        next unless body_open
        next if body_open > range_end
        next unless method_suffix?(content.byte_slice(close_paren + 1, body_open - close_paren - 1))

        semicolon = Noir::CppCalleeExtractor.find_next_code_char(content, ';', close_paren + 1)
        next if semicolon && semicolon < body_open

        body_close = Noir::CppCalleeExtractor.find_matching_delimiter(content, body_open, '{', '}')
        next unless body_close

        return {content.byte_slice(body_open + 1, body_close - body_open - 1), Noir::CppCalleeExtractor.line_number_for(content, body_open, line_index)}
      end

      nil
    end

    private def class_body_range(content : String, class_name : String) : SourceRange?
      class_regex = @class_decl_regexes[class_name] ||= /\b(?:class|struct)\s+#{Regex.escape(class_name)}\b/
      content.scan(class_regex) do |match|
        class_start = (content.char_index_to_byte_index(match.begin(0) || 0)) || 0
        open_brace = Noir::CppCalleeExtractor.find_next_code_char(content, '{', class_start)
        next unless open_brace

        close_brace = Noir::CppCalleeExtractor.find_matching_delimiter(content, open_brace, '{', '}')
        next unless close_brace

        return {open_brace + 1, close_brace}
      end

      nil
    end

    private def method_suffix?(suffix : String) : Bool
      normalized = suffix.gsub(/noexcept\s*\([^)]*\)/, "noexcept")
      normalized.matches?(/\A[\sA-Za-z0-9_:<>,*&\-\[\]]*\z/)
    end

    private def call_context?(content : String, index : Int32) : Bool
      previous = previous_code_char(content, index)
      previous == '(' || previous == '.' || previous == '>' || previous == ':'
    end

    private def previous_code_char(content : String, index : Int32) : Char?
      cursor = index - 1
      while cursor >= 0
        char = content.byte_at(cursor).unsafe_chr
        return char unless char.whitespace?

        cursor -= 1
      end

      nil
    end

    private def normalize_handler_target(raw : String) : HandlerTarget
      target = raw.strip.lchop('&').strip
      parts = target.split("::").map(&.strip).reject(&.empty?)
      method_name = parts.last? || target
      owner = parts.size > 1 ? parts[-2] : nil
      {owner, method_name}
    end

    private def parse_methods(raw : String) : Array(String)
      methods = [] of String
      raw.split(",").each do |token|
        # Drogon accepts the verb list either as varargs (`Get, Post`) or wrapped
        # in a brace init-list (`{Get, Post}`); strip braces so both forms parse.
        name = token.delete("{}").strip
          .gsub(/^drogon::/, "")
          .gsub(/^HttpMethod::/, "")
          .gsub(/^Http/, "")
          .gsub(/Method$/, "")
          .downcase.capitalize
        next if name.empty?
        if mapped = HTTP_METHODS[name]?
          methods << mapped unless methods.includes?(mapped)
        end
      end
      methods << "GET" if methods.empty?
      methods
    end

    # Splits a Drogon path pattern into a clean URL, its path params, and any
    # query params declared via the `?key={}` suffix. Placeholder bodies are
    # normalized to readable names:
    #   {}            → param1, param2, …   (positional)
    #   {1} / {2}     → param1, param2, …   (positional index)
    #   {int p1}      → p1                  (type + name)
    #   {3:p3}        → p3                  (index : name)
    #   {id}          → id                  (named)
    private def normalize_drogon_path(raw : String, via_regex : Bool = false) : Tuple(String, Array(Param), Array(Param))
      # Regex routes are kept verbatim: `?` is a quantifier / `(?:...)` group,
      # not the query-string separator, so neither splitting nor placeholder
      # rewriting applies.
      return {Noir::URLPath.strip_regex_anchors(raw), [] of Param, [] of Param} if via_regex

      path_part, _, query = raw.partition('?')
      query_params = extract_query_params(query)

      path_params = [] of Param
      counter = 0
      clean = path_part.gsub(/\{([^{}]*)\}/) do
        name = clean_param_name($1)
        if name.nil?
          counter += 1
          name = "param#{counter}"
        end
        path_params << Param.new(name, "", "path")
        "{#{name}}"
      end

      {clean, path_params, query_params}
    end

    private def clean_param_name(inner : String) : String?
      s = inner.strip
      return if s.empty?

      # Drogon's colon form is ambiguous: `{id:int}` is name:type (use the
      # name), while `{4:p4}` is index:name (use the name after the index).
      if s.includes?(':')
        before, _, after = s.partition(':')
        before = before.strip
        after = after.strip
        s = before.matches?(/\A\d+\z/) ? after : before
      end

      # `{int p1}` (type + name) collapses to the trailing identifier.
      s = s.split(/\s+/).last if s.includes?(' ')

      return if s.empty? || s.matches?(/\A\d+\z/)
      s
    end

    private def extract_query_params(query : String) : Array(Param)
      params = [] of Param
      return params if query.empty?

      query.split('&').each do |pair|
        key = pair.split('=', 2).first.strip
        next if key.empty?
        add_unique_param(params, Param.new(key, "", "query"))
      end
      params
    end

    private def extract_params(lines : Array(String)) : Array(Param)
      params = [] of Param

      lines.each do |line|
        next unless line.includes?("->")

        PARAM_ACCESSORS.each_with_index do |regex, index|
          Noir::CppCalleeExtractor.each_code_match(line, regex) do |match|
            param_type = index < 2 ? "query" : (index == 2 ? "header" : "cookie")
            add_unique_param(params, Param.new(match[1], "", param_type))
          end
        end

        json_access = false
        Noir::CppCalleeExtractor.each_code_match(line, JSON_ACCESS_RE) { json_access = true }
        if json_access
          add_unique_param(params, Param.new("body", "", "json"))
        end

        body_access = false
        Noir::CppCalleeExtractor.each_code_match(line, BODY_ACCESS_RE) { body_access = true }
        if body_access && !json_access
          add_unique_param(params, Param.new("body", "", "body"))
        end
      end

      params
    end

    private def add_unique_param(params : Array(Param), param : Param)
      return if param.name.empty?
      return if params.any? { |p| p.name == param.name && p.param_type == param.param_type }
      params << param
    end

    private def add_endpoint_param(endpoint : Endpoint, param : Param)
      return if param.name.empty?
      return if endpoint.params.any? { |p| p.name == param.name && p.param_type == param.param_type }
      endpoint.push_param(param)
    end
  end
end
