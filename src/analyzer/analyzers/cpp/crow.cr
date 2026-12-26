require "../../../models/analyzer"
require "../../../miniparsers/cpp_callee_extractor"
require "../../../miniparsers/cpp_call_parser"
require "../../engines/c_engine"

module Analyzer::Cpp
  class Crow < Analyzer
    analyzer_for "cpp_crow"
    alias RouteMatch = Tuple(Int32, Int32, Symbol, String?, String?)

    CPP_EXTENSIONS = [".cpp", ".cc", ".cxx", ".h", ".hpp", ".hxx"]
    # Route calls are parsed with balanced delimiters so multiline calls and
    # adjacent/raw string literals work as C++ allows them to.
    ROUTE_CALL_RE = /\b(CROW_BP_ROUTE|CROW_ROUTE|CROW_WEBSOCKET_ROUTE)\s*\(|\.\s*(route_dynamic)\s*\(/
    # crow::Blueprint name("prefix", ...) — first string arg is the URL prefix.
    BLUEPRINT_DECL_REGEX = /(?:crow::)?Blueprint\s+([A-Za-z_][A-Za-z0-9_]*)\s*\(\s*"([^"]*)"/
    # parent.register_blueprint(child) — nests `child` under `parent`'s prefix.
    BP_NEST_REGEX = /([A-Za-z_][A-Za-z0-9_]*)\s*\.\s*register_blueprint\s*\(\s*([A-Za-z_][A-Za-z0-9_]*)\s*\)/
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
      line_index = Noir::CppCalleeExtractor::LineIndex.new(source)
      line_offsets = line_index.line_starts
      bp_prefixes = source.includes?("CROW_BP_ROUTE") ? blueprint_prefixes(source) : nil

      route_matches = [] of RouteMatch
      Noir::CppCalleeExtractor.each_code_match(source, ROUTE_CALL_RE) do |match|
        open_paren = match.byte_end(0) - 1
        call = Noir::CppCallParser.parse(source, open_paren) || next
        close_paren = call.finish
        args = call.arguments
        route_call = match[1]? || match[2]? || next
        kind, route_arg, blueprint_name = case route_call
                                          when "CROW_BP_ROUTE"
                                            {:blueprint, 1, args[0]?.try(&.strip)}
                                          when "CROW_ROUTE"
                                            {:route, 1, nil}
                                          when "CROW_WEBSOCKET_ROUTE"
                                            {:websocket, 1, nil}
                                          else
                                            {:dynamic, 0, nil}
                                          end
        raw_path = Noir::CppCalleeExtractor.string_literal_value(args[route_arg]?)
        route_matches << {match.byte_begin(0), close_paren + 1, kind, raw_path, blueprint_name}
      end
      route_matches.sort_by!(&.[0])

      route_matches.each_with_index do |route_info, route_index|
        route_offset, route_end, kind, raw_path, blueprint_name = route_info
        next unless raw_path
        index = (line_offsets.bsearch_index { |offset| offset > route_offset } || line_offsets.size) - 1
        next unless lines[index]?

        route_path = case kind
                     when :blueprint
                       # Blueprint routes are registered as `'/' + prefix + rule`,
                       # where the prefix walks up any register_blueprint chain.
                       prefix = blueprint_name.try { |name| bp_prefixes.try &.[name]? }
                       join_blueprint_prefix(prefix, raw_path)
                     else
                       raw_path
                     end
        websocket = kind == :websocket

        normalized_path, path_params = normalize_path(route_path)
        details = Details.new(PathInfo.new(path, index + 1))
        search_start = route_end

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
        methods_match = nil.as(Regex::MatchData?)
        Noir::CppCalleeExtractor.each_code_match(search_window, METHODS_REGEX) { |match| methods_match = match }
        if methods_match
          methods = parse_methods(methods_match[1])
        end
        methods << "GET" if methods.empty?

        route_limit = route_matches[route_index + 1]?.try(&.[0]) || source.bytesize
        handler_block = Noir::CppCalleeExtractor.extract_lambda_block_after(source, search_start, route_limit, line_index: line_index)
        route_params = handler_block ? collect_params_from_block(handler_block[0]) : [] of Param
        route_callees = if include_callee && handler_block
                          Noir::CppCalleeExtractor.callees_for_body(handler_block[0], path, handler_block[1])
                        else
                          [] of Noir::CppCalleeExtractor::Entry
                        end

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
      Noir::CppCalleeExtractor.each_code_match(line, ROUTE_CALL_RE) { found = true }
      found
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

    # Only follow a single local parse of the request body. A different
    # JSON object in the handler (e.g. a response) cannot supply inputs.
    CROW_JSON_LOAD = /\b(?:auto|crow::json::rvalue)\s+(\w+)\s*=\s*crow::json::load\s*\(\s*(?:req|request)\s*\.\s*body\s*\)\s*;/
    CROW_JSON_KEY  = /(?<![.>\w])([A-Za-z_]\w*)\s*\[\s*"([^"\\]+)"\s*\](?!\s*=(?!=))/
    LOCAL_WRITE    = /(?<![.>\w])([A-Za-z_]\w*)\s*=(?!=)/

    JSON_USE = Regex.union(CROW_JSON_KEY, LOCAL_WRITE, /[{}]/)

    private def parsed_body_keys(block : String) : Array(String)
      binding = Noir::CppCalleeExtractor.code_match(block, CROW_JSON_LOAD) || return [] of String
      name = binding[1]
      tail = block.byte_slice(binding.byte_end(0))
      depth = 0
      keys = [] of String
      Noir::CppCalleeExtractor.each_code_match(tail, JSON_USE) do |use|
        case use[0]
        when "{"
          depth += 1
        when "}"
          break if depth == 0
          depth -= 1
        else
          break if use[3]? == name
          keys << use[2] if use[1]? == name
        end
      end
      keys.uniq
    end

    private def collect_params_from_block(block : String) : Array(Param)
      params = [] of Param
      Noir::CppCallParser.statements(block).each do |statement|
        line = statement.text
        collect_params(line).each do |param|
          next if params.any? { |existing| existing.name == param.name && existing.param_type == param.param_type }
          params << param
        end
      end
      if block.includes?("load") && !(keys = parsed_body_keys(block)).empty?
        params.reject! { |param| param.param_type == "json" && param.name == "body" }
        keys.each { |key| params << Param.new(key, "", "json") }
      end
      params
    end

    private def collect_params(line : String) : Array(Param)
      params = [] of Param
      Noir::CppCalleeExtractor.each_code_match(line, URL_PARAM_GET) do |m|
        params << Param.new(m[1], "", "query")
      end
      Noir::CppCalleeExtractor.each_code_match(line, HEADER_VALUE) do |m|
        params << Param.new(m[1], "", "header")
      end
      Noir::CppCalleeExtractor.each_code_match(line, COOKIE_GET) do |m|
        params << Param.new(m[1], "", "cookie")
      end
      body_access = false
      Noir::CppCalleeExtractor.each_code_match(line, BODY_ACCESS) { body_access = true }
      if body_access
        params << Param.new("body", "", "json")
      end
      params
    end
  end
end
