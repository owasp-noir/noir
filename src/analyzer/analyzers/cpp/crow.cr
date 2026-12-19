require "../../../models/analyzer"
require "../../../miniparsers/cpp_callee_extractor"
require "../../engines/c_engine"

module Analyzer::Cpp
  class Crow < Analyzer
    analyzer_for "cpp_crow"

    CPP_EXTENSIONS = [".cpp", ".cc", ".cxx", ".h", ".hpp", ".hxx"]
    # CROW_ROUTE(app, "/path") — the app identifier and route literal.
    ROUTE_REGEX = /CROW_ROUTE\s*\(\s*[A-Za-z_][A-Za-z0-9_]*\s*,\s*"([^"]*)"\s*\)/
    # CROW_BP_ROUTE(bp, "/path") — blueprint-scoped route registration.
    # Group 1 = blueprint identifier, group 2 = route literal.
    BP_ROUTE_REGEX = /CROW_BP_ROUTE\s*\(\s*([A-Za-z_][A-Za-z0-9_]*)\s*,\s*"([^"]*)"\s*\)/
    # crow::Blueprint name("prefix", ...) — first string arg is the URL prefix.
    BLUEPRINT_DECL_REGEX = /(?:crow::)?Blueprint\s+([A-Za-z_][A-Za-z0-9_]*)\s*\(\s*"([^"]*)"/
    # parent.register_blueprint(child) — nests `child` under `parent`'s prefix.
    BP_NEST_REGEX = /([A-Za-z_][A-Za-z0-9_]*)\s*\.\s*register_blueprint\s*\(\s*([A-Za-z_][A-Za-z0-9_]*)\s*\)/
    # app.route_dynamic("/path") — runtime string route (no compile-time macro).
    ROUTE_DYNAMIC_REGEX = /\.\s*route_dynamic\s*\(\s*"([^"]*)"\s*\)/
    # CROW_WEBSOCKET_ROUTE(app, "/path") — websocket upgrade endpoint.
    WEBSOCKET_REGEX = /CROW_WEBSOCKET_ROUTE\s*\(\s*[A-Za-z_][A-Za-z0-9_]*\s*,\s*"([^"]*)"\s*\)/
    # .methods("POST"_method, "GET"_method) clause.
    METHODS_REGEX     = /\.methods\s*\(([^)]*)\)/
    METHOD_TOKEN      = /"([A-Za-z]+)"_method/
    HTTP_METHOD_TOKEN = /(?:crow::)?HTTPMethod::([A-Za-z]+)/
    CROW_METHOD_TOKEN = /CROW_HTTP_METHOD_([A-Za-z]+)/
    # Path placeholder: <int>, <string>, <uint>, <double>, <path> — and the
    # non-standard but occasionally seen <type:name> form.
    PATH_PARAM_REGEX = /<([^<>:]+)(?::([^<>]+))?>/
    # url_params.get("x") plus the list/dict variants get_list / get_dict.
    URL_PARAM_GET = /url_params\s*\.\s*get(?:_list|_dict)?(?:\s*<[^>]+>)?\s*\(\s*"([^"]+)"/
    HEADER_VALUE  = /get_header_value\s*\(\s*"([^"]+)"/
    # ctx.get_cookie("name") via the CookieParser middleware.
    COOKIE_GET  = /\bget_cookie\s*\(\s*"([^"]+)"/
    BODY_ACCESS = /\b(req|request)\s*\.\s*body\b/

    # Precompiled union for the per-file evidence gate in analyze_file, so it
    # costs a single PCRE2 match instead of up to four naive substring scans.
    EVIDENCE_RE = Regex.union("CROW_ROUTE", "CROW_BP_ROUTE", "CROW_WEBSOCKET_ROUTE", "route_dynamic")

    def analyze
      include_callee = callees_needed?

      begin
        locator = CodeLocator.instance
        files = CPP_EXTENSIONS.flat_map { |ext| locator.files_by_extension(ext) }

        parallel_analyze(files) do |path|
          next if CEngine.test_path?(base_relative_path(path))
          analyze_file(path, include_callee)
        end
      rescue e
        logger.debug "Crow analyzer failed: #{e.message}"
      end

      result
    end

    private def analyze_file(path : String, include_callee : Bool)
      source = read_file_content(path)
      return unless source.matches?(EVIDENCE_RE)

      # Blank comments so commented-out routes (e.g. inside `/* ... */`) and
      # documentation snippets are not picked up as real endpoints.
      source = Noir::CppCalleeExtractor.strip_comments(source)
      lines = source.split("\n")
      line_offsets = line_start_offsets(source)
      bp_prefixes = source.includes?("CROW_BP_ROUTE") ? blueprint_prefixes(source) : nil

      route_matches = [] of Tuple(Int32, Symbol, Regex::MatchData)
      Noir::CppCalleeExtractor.each_code_match(source, BP_ROUTE_REGEX) { |match| route_matches << {match.byte_begin(0), :blueprint, match} }
      Noir::CppCalleeExtractor.each_code_match(source, ROUTE_REGEX) { |match| route_matches << {match.byte_begin(0), :route, match} }
      Noir::CppCalleeExtractor.each_code_match(source, ROUTE_DYNAMIC_REGEX) { |match| route_matches << {match.byte_begin(0), :dynamic, match} }
      Noir::CppCalleeExtractor.each_code_match(source, WEBSOCKET_REGEX) { |match| route_matches << {match.byte_begin(0), :websocket, match} }
      route_matches.sort_by!(&.[0])

      route_matches.each do |route_offset, kind, route_match|
        index = (line_offsets.bsearch_index { |offset| offset > route_offset } || line_offsets.size) - 1
        next unless lines[index]?

        route_path = case kind
                     when :blueprint
                       # Blueprint routes are registered as `'/' + prefix + rule`,
                       # where the prefix walks up any register_blueprint chain.
                       join_blueprint_prefix(bp_prefixes.try &.[route_match[1]]?, route_match[2])
                     else
                       route_match[1]
                     end
        websocket = kind == :websocket

        normalized_path, path_params = normalize_path(route_path)
        details = Details.new(PathInfo.new(path, index + 1))
        search_start = route_offset + route_match[0].bytesize

        # The websocket handler is a chain of `.onopen/.onmessage/...` lambdas
        # rather than a single request handler, so we register the upgrade
        # endpoint without trying to mine request params from it.
        if websocket
          endpoint = Endpoint.new(normalized_path, "GET", path_params.dup, details)
          endpoint.protocol = "ws"
          result << endpoint
          next
        end

        # `.methods(...)` may sit on the same line as the route or on one of the
        # following continuation lines before the handler lambda.
        route_end = search_start
        last_route_byte = Math.max(route_end - 1, 0)
        end_line = (line_offsets.bsearch_index { |offset| offset > last_route_byte } || line_offsets.size) - 1
        window_end = line_offsets[end_line + 1]? || source.bytesize
        (1..3).each do |offset|
          next_index = end_line + offset
          break if next_index >= lines.size
          next_line = lines[next_index]
          break if route_line?(next_line)
          window_end = line_offsets[next_index + 1]? || source.bytesize
        end
        search_window = source.byte_slice(route_offset, window_end - route_offset)

        methods = [] of String
        if methods_match = search_window.match(METHODS_REGEX)
          methods = parse_methods(methods_match[1])
        end
        methods << "GET" if methods.empty?

        route_callees = include_callee ? callees_for_route(source, path, search_start) : [] of Noir::CppCalleeExtractor::Entry
        route_params = params_for_route(source, search_start)

        methods.uniq.each do |method|
          endpoint = Endpoint.new(normalized_path, method, path_params.dup, details)
          route_params.each { |param| endpoint.push_param(param) }
          Noir::CppCalleeExtractor.attach_to(endpoint, route_callees) if include_callee
          result << endpoint
        end
      end
    end

    private def route_line?(line : String) : Bool
      found = false
      {ROUTE_REGEX, BP_ROUTE_REGEX, ROUTE_DYNAMIC_REGEX, WEBSOCKET_REGEX}.each do |regex|
        Noir::CppCalleeExtractor.each_code_match(line, regex) { found = true }
        break if found
      end
      found
    end

    private def callees_for_route(source : String, path : String, search_start : Int32) : Array(Noir::CppCalleeExtractor::Entry)
      block = Noir::CppCalleeExtractor.extract_lambda_block_after(source, search_start, next_route_offset(source, search_start))
      return [] of Noir::CppCalleeExtractor::Entry unless block

      body, start_line = block
      Noir::CppCalleeExtractor.callees_for_body(body, path, start_line)
    end

    private def params_for_route(source : String, search_start : Int32) : Array(Param)
      block = Noir::CppCalleeExtractor.extract_lambda_block_after(source, search_start, next_route_offset(source, search_start))
      return [] of Param unless block

      body, _ = block
      collect_params_from_block(body)
    end

    private def next_route_offset(source : String, search_start : Int32) : Int32
      # search_start is a byte offset; use byte_index so the returned limit stays
      # in byte space (consistent with the byte-based lambda extractor).
      offsets = [
        source.byte_index("CROW_ROUTE", search_start),
        source.byte_index("CROW_BP_ROUTE", search_start),
        source.byte_index("CROW_WEBSOCKET_ROUTE", search_start),
        source.byte_index("route_dynamic", search_start),
      ].compact
      offsets.min? || source.bytesize
    end

    private def line_start_offsets(source : String) : Array(Int32)
      offsets = [0]
      ptr = source.to_unsafe
      bytesize = source.bytesize
      index = 0
      while index < bytesize
        offsets << index + 1 if ptr[index] == 10
        index += 1
      end
      offsets
    end

    # Builds the effective URL prefix for every blueprint declared in `source`,
    # resolving `register_blueprint` nesting. Crow prepends a parent blueprint's
    # prefix to its children (`blueprint.prefix_ = prefix_ + '/' + blueprint.prefix_`).
    private def blueprint_prefixes(source : String) : Hash(String, String)
      own = {} of String => String
      Noir::CppCalleeExtractor.each_code_match(source, BLUEPRINT_DECL_REGEX) { |m| own[m[1]] = m[2] }
      return own if own.empty?

      parent = {} of String => String
      Noir::CppCalleeExtractor.each_code_match(source, BP_NEST_REGEX) do |m|
        par, child = m[1], m[2]
        # Only blueprint→blueprint nesting matters; `app.register_blueprint(bp)`
        # attaches `bp` to the app root, which carries no prefix.
        parent[child] = par if own.has_key?(par) && own.has_key?(child) && par != child
      end

      effective = {} of String => String
      own.each_key { |name| effective[name] = resolve_blueprint_prefix(name, own, parent, Set(String).new) }
      effective
    end

    private def resolve_blueprint_prefix(name : String, own : Hash(String, String), parent : Hash(String, String), seen : Set(String)) : String
      base = own[name]? || ""
      return base unless seen.add?(name) # cycle guard
      if par = parent[name]?
        parent_prefix = resolve_blueprint_prefix(par, own, parent, seen)
        return parent_prefix.empty? ? base : "#{parent_prefix}/#{base}"
      end
      base
    end

    # Mirrors Crow's `'/' + prefix_ + rule` rule registration, collapsing any
    # accidental double slash (e.g. an empty-prefix blueprint).
    private def join_blueprint_prefix(prefix : String?, rule : String) : String
      return rule if prefix.nil? || prefix.empty?
      ("/" + prefix + rule).gsub(%r{/{2,}}, "/")
    end

    private def normalize_path(route_path : String) : Tuple(String, Array(Param))
      counter = 0
      normalized, names = Noir::URLPath.rewrite_names(route_path, PATH_PARAM_REGEX) do |match|
        match[2]? || "param#{counter += 1}"
      end
      {normalized, names.map { |name| Param.new(name, "", "path") }}
    end

    private def parse_methods(raw : String) : Array(String)
      methods = [] of String
      raw.scan(METHOD_TOKEN) do |m|
        methods << m[1].upcase
      end
      raw.scan(HTTP_METHOD_TOKEN) do |m|
        methods << normalize_method_name(m[1])
      end
      raw.scan(CROW_METHOD_TOKEN) do |m|
        methods << normalize_method_name(m[1])
      end
      methods.reject(&.empty?).uniq!
    end

    private def normalize_method_name(name : String) : String
      case name.upcase
      when "GET", "POST", "PUT", "DELETE", "PATCH", "HEAD", "OPTIONS"
        name.upcase
      else
        ""
      end
    end

    private def collect_params_from_block(block : String) : Array(Param)
      params = [] of Param
      block.each_line do |line|
        collect_params(line).each do |param|
          next if params.any? { |existing| existing.name == param.name && existing.param_type == param.param_type }
          params << param
        end
      end
      params
    end

    private def collect_params(line : String) : Array(Param)
      params = [] of Param
      line.scan(URL_PARAM_GET) do |m|
        params << Param.new(m[1], "", "query")
      end
      line.scan(HEADER_VALUE) do |m|
        params << Param.new(m[1], "", "header")
      end
      line.scan(COOKIE_GET) do |m|
        params << Param.new(m[1], "", "cookie")
      end
      if line.match(BODY_ACCESS)
        params << Param.new("body", "", "json")
      end
      params
    end
  end
end
