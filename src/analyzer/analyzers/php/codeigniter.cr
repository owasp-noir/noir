require "../../engines/php_engine"

module Analyzer::Php
  class CodeIgniter < PhpEngine
    analyzer_for "php_codeigniter"

    @method_def_regexes = Hash(String, Regex).new

    # CI4 placeholders → param names. CI3 uses the same shapes.
    PLACEHOLDER_MAP = {
      "any"      => "any",
      "segment"  => "segment",
      "num"      => "num",
      "alpha"    => "alpha",
      "alphanum" => "alphanum",
      "hash"     => "hash",
    }

    # group()/environment() bodies nested deeper than this are not followed:
    # each level is one recursion, and a hostile depth would overflow the
    # stack and kill the process.
    MAX_GROUP_DEPTH = 32

    # Set when a group body was skipped for nesting past MAX_GROUP_DEPTH.
    private class DepthLimit
      property? hit = false
    end

    RESOURCE_CALL_RE = /\$routes->(resource|presenter)\s*\(\s*['"]([^'"]+)['"](#{CALL_ARGS_TAIL})/mi

    # CI route declarations only live in these two conventional filenames.
    # The inherited PHP engine otherwise submits every source file to this
    # adapter, even though `analyze_file` immediately rejects all but these
    # paths.
    protected def scan_target_files : Array(String)
      candidates = get_files_by_basename("Routes.php") + get_files_by_basename("routes.php")
      candidates.reject! do |path|
        !path.includes?("Config/Routes.php") && !path.ends_with?("application/config/routes.php")
      end
      candidates.uniq!
      candidates.sort!
    end

    def analyze_file(path : String) : Array(Endpoint)
      endpoints = [] of Endpoint

      return endpoints unless path.ends_with?(".php")

      # CI4: app/Config/Routes.php  |  CI3: application/config/routes.php
      if path.includes?("Config/Routes.php") || path.includes?("application/config/routes.php")
        endpoints.concat(analyze_routes_file(path))
      end

      endpoints
    end

    private def analyze_routes_file(path : String) : Array(Endpoint)
      endpoints = [] of Endpoint
      include_callee = callees_needed?
      begin
        content = php_code(read_file_content(path))
        limit = DepthLimit.new
        endpoints.concat(analyze_routes_content(content, "", path, include_callee, "App\\Controllers", 0, limit, 1))
        if limit.hit?
          Noir::SkippedFiles.record(tech, path, "route groups nested deeper than #{MAX_GROUP_DEPTH} levels were not followed")
        end
        endpoints.concat(analyze_ci3_routes(content, path))
      rescue e
        logger.debug "Error analyzing routes file #{path}: #{e}"
        Noir::SkippedFiles.record(tech, path, e.message.presence || e.class.name)
      end
      endpoints
    end

    private def analyze_routes_content(content : String,
                                       prefix : String,
                                       file_path : String,
                                       include_callee : Bool,
                                       controller_namespace : String,
                                       depth : Int32,
                                       limit : DepthLimit,
                                       base_line : Int32,
                                       php_mode : Bool = false) : Array(Endpoint)
      endpoints = [] of Endpoint

      working_content = content

      # 1. Group routes: $routes->group('prefix', [opts]?, function($routes) { ... })
      # Match only the header up to the opening `{`, then balance braces with the
      # engine's matcher. The old fixed-depth regex silently failed on 4+ levels
      # of brace nesting, so inner routes lost the group prefix entirely.
      group_header = /\$routes->group\s*\(\s*['"]([^'"]+)['"]\s*(?:,\s*(\[(?:[^\[\]]|\[[^\[\]]*\])*\]))?\s*,\s*(?:static\s+)?function\s*\([^)]*\)\s*(?:use\s*\([^)]*\)\s*)?(?::\s*[^{=]+)?\{/mi
      loop do
        offsets = Noir::CharOffsets.new(working_content)
        lexer = Noir::PhpLexer.new(working_content, php_mode: php_mode)
        match = next_php_code_match(offsets, lexer, group_header, 0)
        break unless match
        start = offsets.begin(match)
        brace_pos = offsets.end(match) - 1 # index of the opening '{'
        close = lexer.matching_delimiter(brace_pos)
        unless close
          # Unbalanced/truncated source: drop just the header to avoid looping.
          working_content = blank_span(working_content, start, offsets.end(match))
          next
        end
        group_prefix = normalize_route(match[1])
        group_options = match[2]?
        group_content = offsets.slice(brace_pos + 1, close)
        group_namespace = extract_group_namespace(group_options) || controller_namespace
        new_prefix = build_full_path(prefix, group_prefix)
        if depth < MAX_GROUP_DEPTH
          group_line = base_line + newline_count_before(working_content, brace_pos)
          endpoints.concat(analyze_routes_content(group_content, new_prefix, file_path, include_callee, group_namespace, depth + 1, limit, group_line, true))
        else
          limit.hit = true
        end
        # Strip the entire group call (through its closing brace) so step 3+
        # never re-scans it. Its line breaks stay, so later lines still count.
        working_content = blank_span(working_content, start, close + 1)
      end

      # 2. Environment routes: $routes->environment('env', function($routes) { ... }) — preserve prefix
      env_header = /\$routes->environment\s*\(\s*['"][^'"]+['"]\s*,\s*(?:static\s+)?function\s*\([^)]*\)\s*(?:use\s*\([^)]*\)\s*)?(?::\s*[^{=]+)?\{/mi
      loop do
        offsets = Noir::CharOffsets.new(working_content)
        lexer = Noir::PhpLexer.new(working_content, php_mode: php_mode)
        match = next_php_code_match(offsets, lexer, env_header, 0)
        break unless match
        start = offsets.begin(match)
        brace_pos = offsets.end(match) - 1
        close = lexer.matching_delimiter(brace_pos)
        unless close
          working_content = blank_span(working_content, start, offsets.end(match))
          next
        end
        env_content = offsets.slice(brace_pos + 1, close)
        if depth < MAX_GROUP_DEPTH
          env_line = base_line + newline_count_before(working_content, brace_pos)
          endpoints.concat(analyze_routes_content(env_content, prefix, file_path, include_callee, controller_namespace, depth + 1, limit, env_line, true))
        else
          limit.hit = true
        end
        working_content = blank_span(working_content, start, close + 1)
      end

      offsets = Noir::CharOffsets.new(working_content)
      lexer = Noir::PhpLexer.new(working_content, php_mode: php_mode)

      # 3. HTTP verb routes: $routes->get/post/put/patch/delete/options/head('path', ...)
      verb_pattern = /\$routes->(get|post|put|patch|delete|options|head)\s*\(\s*['"]([^'"]+)['"](?:\s*,\s*(.*?))?\s*\)/mi
      pos = 0
      while match = next_php_code_match(offsets, lexer, verb_pattern, pos)
        method = match[1].upcase
        route_path = match[2]
        handler = extract_ci4_handler(match[3]?)
        full_path = build_full_path(prefix, normalize_route(route_path))
        params = extract_ci_path_params(full_path)
        endpoint = Endpoint.new(full_path, method, params, route_details(file_path, offsets, match, base_line))
        attach_route_target_callees(endpoint, handler, file_path, controller_namespace) if include_callee
        endpoints << endpoint
        pos = offsets.end(match)
      end

      # 4. $routes->match(['get','post'], 'path', ...)
      match_pattern = /\$routes->match\s*\(\s*\[([^\]]+)\]\s*,\s*['"]([^'"]+)['"](?:\s*,\s*(.*?))?\s*\)/mi
      pos = 0
      while match = next_php_code_match(offsets, lexer, match_pattern, pos)
        methods = extract_methods_from_array(match[1])
        route_path = match[2]
        handler = extract_ci4_handler(match[3]?)
        full_path = build_full_path(prefix, normalize_route(route_path))
        params = extract_ci_path_params(full_path)
        details = route_details(file_path, offsets, match, base_line)
        methods.each do |http_method|
          endpoint = Endpoint.new(full_path, http_method, params, details.dup)
          attach_route_target_callees(endpoint, handler, file_path, controller_namespace) if include_callee
          endpoints << endpoint
        end
        pos = offsets.end(match)
      end

      # 5. $routes->add('path', ...) — any HTTP verb
      add_pattern = /\$routes->add\s*\(\s*['"]([^'"]+)['"](?:\s*,\s*(.*?))?\s*\)/mi
      pos = 0
      while match = next_php_code_match(offsets, lexer, add_pattern, pos)
        route_path = match[1]
        handler = extract_ci4_handler(match[2]?)
        full_path = build_full_path(prefix, normalize_route(route_path))
        params = extract_ci_path_params(full_path)
        details = route_details(file_path, offsets, match, base_line)
        ANY_ROUTE_HTTP_METHODS.each do |http_method|
          endpoint = Endpoint.new(full_path, http_method, params, details.dup)
          attach_route_target_callees(endpoint, handler, file_path, controller_namespace) if include_callee
          endpoints << endpoint
        end
        pos = offsets.end(match)
      end

      # 6. $routes->resource('photos', [...]) — RESTful API resource, and
      # $routes->presenter('photos', [...]) — controller-style HTML resource.
      # Both honour `only` / `except` in their options array.
      pos = 0
      while match = next_php_code_match(offsets, lexer, RESOURCE_CALL_RE, pos)
        args = match[3]
        full_resource_path = build_full_path(prefix, normalize_route(match[2]))
        details = route_details(file_path, offsets, match, base_line)
        resource_endpoints = if match[1].downcase == "resource"
                               create_resource_endpoints(full_resource_path, details, args)
                             else
                               create_presenter_endpoints(full_resource_path, details, args)
                             end
        endpoints.concat(resource_endpoints)
        pos = offsets.end(match)
      end

      endpoints
    end

    # `content` with `[from, to)` blanked down to its line breaks, so line
    # numbers past the span are unchanged.
    private def blank_span(content : String, from : Int32, to : Int32) : String
      content[0...from] + "\n" * content[from...to].count('\n') + content[to..]
    end

    private def route_details(file_path : String, offsets : Noir::CharOffsets, match : Regex::MatchData, base_line : Int32) : Details
      Details.new(PathInfo.new(file_path, base_line + offsets.line(offsets.begin(match)) - 1))
    end

    private def attach_route_target_callees(endpoint : Endpoint,
                                            handler : String?,
                                            routes_file_path : String,
                                            controller_namespace : String)
      method_body = extract_handler_method_body(routes_file_path, handler, controller_namespace)
      return unless method_body

      body, controller_path, start_line = method_body
      callees = Noir::PhpCalleeExtractor.callees_for_body(body, controller_path, start_line)
      attach_php_callees(endpoint, callees)
    end

    private def extract_handler_method_body(routes_file_path : String,
                                            handler : String?,
                                            controller_namespace : String) : Tuple(String, String, Int32)?
      target = parse_ci4_handler(handler)
      return unless target

      controller_name, action_name = target
      controller_path = resolve_ci4_controller_path(routes_file_path, controller_name, controller_namespace)
      return unless controller_path && File.exists?(controller_path)

      content = read_file_content(controller_path)
      # Memoized: an interpolated regex literal recompiles (PCRE2 JIT) on
      # every evaluation, and action names repeat across controllers.
      method_regex = @method_def_regexes[action_name] ||= /(?:public|protected|private)\s+function\s+#{action_name}\s*\(/
      method_match = content.match(method_regex)
      return unless method_match

      method_body = extract_php_method_body_after(content, method_match.begin(0))
      return unless method_body

      body, start_line = method_body
      {body, controller_path, start_line}
    rescue e
      logger.debug "Error resolving CodeIgniter handler #{handler}: #{e}"
      nil
    end

    private def extract_group_namespace(options : String?) : String?
      return unless options

      if namespace_match = options.match(/['"]namespace['"]\s*=>\s*['"]([^'"]+)['"]/)
        namespace_match[1]
      end
    end

    private def extract_ci4_handler(argument : String?) : String?
      return unless argument

      handler = argument.strip
      if string_match = handler.match(/\A['"]([^'"]+)['"]/)
        return string_match[1]
      end

      if array_match = handler.match(/\A\[\s*([^,\]]+)\s*,\s*['"]([^'"]+)['"]/)
        controller_expr = array_match[1].strip
        action_name = array_match[2]
        if class_match = controller_expr.match(/\A((?:\\?[A-Za-z_]\w*\\)*\\?[A-Za-z_]\w*)::class\z/)
          "#{class_match[1]}::#{action_name}"
        end
      end
    end

    private def parse_ci4_handler(handler : String?) : Tuple(String, String)?
      return unless handler

      target = handler.split("/", 2)[0].strip
      parts = target.split("::", 2)
      return unless parts.size == 2

      controller_name = parts[0].strip
      action_name = parts[1].strip
      return if controller_name.empty?
      return unless action_name.match(/\A[A-Za-z_]\w*\z/)

      {controller_name, action_name}
    end

    private def resolve_ci4_controller_path(routes_file_path : String,
                                            controller_name : String,
                                            controller_namespace : String) : String?
      marker = "/app/Config/Routes.php"
      marker_index = routes_file_path.index(marker)
      return unless marker_index

      controller_root = File.join(routes_file_path[0...marker_index], "app", "Controllers")
      full_controller = controller_name.includes?("\\") ? controller_name : "#{controller_namespace}\\#{controller_name}"
      relative = full_controller.gsub("\\", "/")
      relative = relative.sub(/\A\/+/, "")
      relative = relative.sub(/\AApp\/Controllers\/?/, "")
      return if relative.empty? || relative.includes?("..")

      File.join(controller_root, "#{relative}.php")
    end

    # CodeIgniter 3 style: $route['products/(:num)'] = 'catalog/lookup/$1';
    # Optional method qualifier via array: $route['products']['post'] = '...'
    private def analyze_ci3_routes(content : String, file_path : String) : Array(Endpoint)
      endpoints = [] of Endpoint
      offsets = Noir::CharOffsets.new(content)
      lexer = Noir::PhpLexer.new(content)
      pattern = /\$route\s*\[\s*['"]([^'"]+)['"]\s*\](?:\s*\[\s*['"]([^'"]+)['"]\s*\])?\s*=\s*['"]([^'"]+)['"]/mi
      pos = 0

      while match = next_php_code_match(offsets, lexer, pattern, pos)
        pos = offsets.end(match)
        route_path = match[1]
        method_qualifier = match[2]?

        # Skip CI3 reserved config keys
        if route_path == "default_controller" || route_path == "404_override" ||
           route_path == "translate_uri_dashes"
          next
        end

        # CLI routes and other second keys do not accept HTTP requests.
        # Bare $route['x'] = '...' matches any HTTP verb.
        methods = if method_qualifier
                    method = method_qualifier.upcase
                    unless ANY_ROUTE_HTTP_METHODS.includes?(method)
                      next
                    end
                    [method]
                  else
                    ANY_ROUTE_HTTP_METHODS
                  end

        normalized = normalize_route(route_path)
        params = extract_ci_path_params(normalized)
        details = route_details(file_path, offsets, match, 1)
        methods.each do |http_method|
          endpoints << Endpoint.new(normalized, http_method, params, details.dup)
        end
      end

      endpoints
    end

    # CI4 default RESTful API resource routes
    private def create_resource_endpoints(resource_path : String, details : Details, args : String) : Array(Endpoint)
      base = resource_path.starts_with?("/") ? resource_path : "/#{resource_path}"

      resource_routes = [
        {base, "GET", "index"},
        {"#{base}/new", "GET", "new"},
        {base, "POST", "create"},
        {"#{base}/{id}", "GET", "show"},
        {"#{base}/{id}/edit", "GET", "edit"},
        {"#{base}/{id}", "PUT", "update"},
        {"#{base}/{id}", "PATCH", "update"},
        {"#{base}/{id}", "DELETE", "delete"},
      ]
      resource_route_endpoints(resource_routes, details, args)
    end

    # CI4 presenter (HTML form) resource routes
    private def create_presenter_endpoints(resource_path : String, details : Details, args : String) : Array(Endpoint)
      base = resource_path.starts_with?("/") ? resource_path : "/#{resource_path}"

      presenter_routes = [
        {base, "GET", "index"},
        {"#{base}/show/{id}", "GET", "show"},
        {"#{base}/new", "GET", "new"},
        {"#{base}/create", "POST", "create"},
        {"#{base}/edit/{id}", "GET", "edit"},
        {"#{base}/update/{id}", "POST", "update"},
        {"#{base}/remove/{id}", "GET", "remove"},
        {"#{base}/delete/{id}", "POST", "delete"},
      ]
      resource_route_endpoints(presenter_routes, details, args)
    end

    private def resource_route_endpoints(routes : Array(Tuple(String, String, String)), details : Details, args : String) : Array(Endpoint)
      routes.compact_map do |path, method, action|
        next unless resource_action_allowed?(args, action)
        Endpoint.new(path, method, extract_ci_path_params(path), details.dup)
      end
    end

    # Convert CI placeholders to braces:
    #   /users/(:num)     -> /users/{num}
    #   /files/(:any)     -> /files/{any}
    #   /post/(:segment)  -> /post/{segment}
    private def normalize_route(route_path : String) : String
      normalized = route_path.gsub(/\(:(\w+)\)/) do |_match|
        token = $1
        name = PLACEHOLDER_MAP.fetch(token, token)
        "{#{name}}"
      end
      normalized.starts_with?("/") ? normalized : "/#{normalized}"
    end

    # Extract path params, deduplicating by appending positional suffixes when
    # the same placeholder name appears multiple times (e.g. /a/{any}/b/{any}).
    private def extract_ci_path_params(route_path : String) : Array(Param)
      params = [] of Param
      counts = Hash(String, Int32).new(0)
      Noir::URLPath.each_name(route_path, Noir::URLPath::BRACE_WORD) do |name|
        counts[name] += 1
        param_name = counts[name] > 1 ? "#{name}#{counts[name]}" : name
        params << Param.new(param_name, "", "path")
      end
      params
    end

    private def extract_methods_from_array(methods_str : String) : Array(String)
      methods = [] of String
      methods_str.scan(/['"]([^'"]+)['"]/) do |match|
        method = match[1].upcase
        methods << method if ANY_ROUTE_HTTP_METHODS.includes?(method) && !methods.includes?(method)
      end
      methods
    end
  end
end
