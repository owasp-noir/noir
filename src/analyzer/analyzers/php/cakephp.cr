require "../../engines/php_engine"

module Analyzer::Php
  class CakePHP < PhpEngine
    analyzer_for "php_cakephp"

    @method_def_regexes = Hash(String, Regex).new

    # CakePHP route declarations come from `config/routes.php`; the inherited
    # PHP engine would otherwise dispatch every PHP file to this adapter.
    protected def scan_target_files : Array(String)
      get_files_by_basename("routes.php")
        .select { |path| path.includes?("config/routes.php") && path.ends_with?(".php") }
        .sort!
    end

    def analyze_file(path : String) : Array(Endpoint)
      endpoints = [] of Endpoint

      # Analyze CakePHP routes file. Require a real `.php` extension so a Bake
      # code-generation template (`.../config/routes.php.twig`) — whose body is
      # full of unrendered `{{ plugin }}` placeholders — isn't mistaken for a
      # routes file by the `config/routes.php` substring match.
      if path.includes?("config/routes.php") && path.ends_with?(".php")
        endpoints.concat(analyze_routes_file(path))
      end

      endpoints
    end

    # Hyperf also uses `config/routes.php` and `Router::get(...)`. Skip its
    # router import or fully qualified calls, but not a CakePHP file that
    # merely mentions Hyperf in a string.
    HYPERF_MARKER_RE = /^\s*(?:use\s+\\?Hyperf\\HttpServer\\Router\\Router\b|\\?Hyperf\\HttpServer\\Router\\Router::)/m

    private def analyze_routes_file(path : String) : Array(Endpoint)
      endpoints = [] of Endpoint
      include_callee = callees_needed?
      begin
        content = php_code(read_file_content(path))
        return endpoints if content.matches?(HYPERF_MARKER_RE)
        endpoints = analyze_routes_content(content, "", path, include_callee)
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
                                       base_line : Int32 = 1,
                                       depth : Int32 = 0,
                                       controller_ns : String? = "",
                                       php_mode : Bool = false) : Array(Endpoint)
      endpoints = [] of Endpoint
      offsets = Noir::CharOffsets.new(content)
      lexer = Noir::PhpLexer.new(content, php_mode: php_mode)
      # Line of a route matched at byte offset `byte`.
      line_at = ->(byte : Int32) { base_line + offsets.line(offsets.char(byte)) - 1 }

      # `scope()`/`prefix()`/`plugin()` each open a nested RouteBuilder whose
      # routes inherit a URL prefix. Extract their bodies first so the verb
      # scans below don't emit nested routes a second time without the prefix.
      scopes = extract_scopes(content, offsets, lexer)

      # 1. Connect routes. Capture the whole statement (up to the terminating
      # `;`) so the chained method restriction is visible. Modern CakePHP pins
      # verbs with `->setMethods(['POST'])`, not the legacy
      # `'_method' => 'POST'` option, so the previous options-only scan
      # recorded every connect route as GET — turning real POST/PUT/DELETE
      # endpoints into GET false positives (and dropping the verbs they
      # actually answer).
      pos = 0
      while route_match = next_php_code_match(offsets, lexer, CONNECT_REGEX, pos)
        if inside_scope_body?(offsets.byte(offsets.begin(route_match)), scopes)
          pos = offsets.end(route_match)
          next
        end

        route_path = route_match[2]
        statement = route_match[3]
        options_str = first_bracket_group(statement)

        full_path = build_full_path(prefix, route_path)
        target = extract_controller_action_target(options_str)
        methods = extract_connect_methods(statement)
        details = Details.new(PathInfo.new(file_path, line_at.call(offsets.byte(offsets.begin(route_match)))))

        methods.each do |method|
          params = extract_route_params(full_path)
          endpoint = Endpoint.new(full_path, method, params, details.dup)
          attach_route_target_callees(endpoint, target, file_path) if include_callee
          endpoints << endpoint
        end
        pos = offsets.end(route_match)
      end

      # 2. HTTP verb shortcuts: $routes->get/post/..., Router::get/...
      VERB_REGEXES.each do |method, pattern|
        pos = 0
        while route_match = next_php_code_match(offsets, lexer, pattern, pos)
          if inside_scope_body?(offsets.byte(offsets.begin(route_match)), scopes)
            pos = offsets.end(route_match)
            next
          end

          route_path = route_match[2]
          full_path = build_full_path(prefix, route_path)
          params = extract_route_params(full_path)
          target = extract_controller_action_target(route_match[3]?)
          details = Details.new(PathInfo.new(file_path, line_at.call(offsets.byte(offsets.begin(route_match)))))
          endpoint = Endpoint.new(full_path, method, params, details)
          attach_route_target_callees(endpoint, target, file_path) if include_callee
          endpoints << endpoint
          pos = offsets.end(route_match)
        end
      end

      # 3. Resource routes
      pos = 0
      while route_match = next_php_code_match(offsets, lexer, RESOURCE_REGEX, pos)
        if inside_scope_body?(offsets.byte(offsets.begin(route_match)), scopes)
          pos = offsets.end(route_match)
          next
        end

        resource_name = route_match[2]
        args = route_match[3]
        full_resource_path = build_full_path(prefix, resource_url_name(resource_name, args))
        details = Details.new(PathInfo.new(file_path, line_at.call(offsets.byte(offsets.begin(route_match)))))
        endpoints.concat(create_resource_endpoints(full_resource_path, file_path, details, include_callee, resource_name, args))
        pos = offsets.end(route_match)
      end

      # 4. `fallbacks()` on this builder.
      pos = 0
      while route_match = next_php_code_match(offsets, lexer, FALLBACKS_REGEX, pos)
        unless inside_scope_body?(offsets.byte(offsets.begin(route_match)), scopes)
          endpoints.concat(fallback_endpoints(prefix, file_path, controller_ns, include_callee)) if controller_ns
          break
        end
        pos = offsets.end(route_match)
      end

      # 5. Recurse into each scope/prefix/plugin body with its prefix applied.
      if depth >= ROUTE_GROUP_MAX_DEPTH
        record_route_group_depth_skip(file_path) unless scopes.empty?
      else
        scopes.each do |scope|
          new_prefix = build_full_path(prefix, scope.prefix)
          # A `prefix()` routes to the controllers of its sub-namespace; a
          # plugin's live in the plugin, which `fallbacks()` does not resolve.
          scope_ns = case scope.kind
                     when "prefix"
                       segment = normalize_controller_segment(scope.name)
                       controller_ns.try { |ns| ns.empty? ? segment : "#{ns}/#{segment}" }
                     when "plugin"
                       nil
                     else
                       controller_ns
                     end
          endpoints.concat(analyze_routes_content(scope.body, new_prefix, file_path, include_callee, line_at.call(scope.body_start), depth + 1, scope_ns, true))
        end
      end

      endpoints
    end

    private record Scope, kind : String, name : String, prefix : String, body : String, body_start : Int32, body_end : Int32

    # Route receivers in a CakePHP routes file: the injected builder under any
    # variable name (`$routes`, `$builder`, `$routeBuilder`, ...) or the static
    # `Router` facade used by older apps and plugin route files (croogo).
    CONNECT_REGEX    = /(\$\w+|Router)(?:->|::)connect\s*\(\s*['"]([^'"]+)['"](.*?);/mi
    RESOURCE_REGEX   = /(\$\w+|Router)(?:->|::)resources\s*\(\s*['"]([^'"]+)['"](#{CALL_ARGS_TAIL})/mi
    SCOPE_OPEN_REGEX = /(?:\$\w+|Router)(?:->|::)(scope|prefix|plugin|resources)\s*\(/mi
    VERB_REGEXES     = {
      "GET"     => /(\$\w+|Router)(?:->|::)get\s*\(\s*['"]([^'"]+)['"](?:\s*,\s*\[(.*?)\])?/mi,
      "POST"    => /(\$\w+|Router)(?:->|::)post\s*\(\s*['"]([^'"]+)['"](?:\s*,\s*\[(.*?)\])?/mi,
      "PUT"     => /(\$\w+|Router)(?:->|::)put\s*\(\s*['"]([^'"]+)['"](?:\s*,\s*\[(.*?)\])?/mi,
      "PATCH"   => /(\$\w+|Router)(?:->|::)patch\s*\(\s*['"]([^'"]+)['"](?:\s*,\s*\[(.*?)\])?/mi,
      "DELETE"  => /(\$\w+|Router)(?:->|::)delete\s*\(\s*['"]([^'"]+)['"](?:\s*,\s*\[(.*?)\])?/mi,
      "OPTIONS" => /(\$\w+|Router)(?:->|::)options\s*\(\s*['"]([^'"]+)['"](?:\s*,\s*\[(.*?)\])?/mi,
      "HEAD"    => /(\$\w+|Router)(?:->|::)head\s*\(\s*['"]([^'"]+)['"](?:\s*,\s*\[(.*?)\])?/mi,
    }

    # Find top-level scope/prefix/plugin closures and their bodies. Advancing
    # past each matched body means nested scopes are not captured here — they
    # surface when `analyze_routes_content` recurses into the body — so a route
    # is never emitted twice.
    private def extract_scopes(content : String, offsets : Noir::CharOffsets, lexer : Noir::PhpLexer) : Array(Scope)
      scopes = [] of Scope
      pos = 0

      while open_match = next_php_code_match(offsets, lexer, SCOPE_OPEN_REGEX, pos)
        method = open_match[1].downcase
        info = parse_scope_call(content, offsets.end(open_match), method)
        if info
          name, prefix, body, body_start, body_end = info
          # Stored as BYTE offsets: the per-route scans compare them with
          # `byte_begin`, which (unlike `begin`) is O(1) on non-ASCII files.
          scopes << Scope.new(method, name, prefix, body, content.char_index_to_byte_index(body_start) || content.bytesize,
            content.char_index_to_byte_index(body_end) || content.bytesize)
          pos = body_end + 1
        else
          pos = offsets.end(open_match)
        end
      end

      scopes
    end

    private def parse_scope_call(content : String, pos : Int32, method : String) : Tuple(String, String, String, Int32, Int32)?
      return unless pos < content.size

      context = content[pos..]
      closure = context.match(/(?:static\s+)?function\s*\([^)]*\)\s*(?:use\s*\([^)]*\)\s*)?(?::\s*[^{=]+)?\{/mi)
      return unless closure

      prelude = context[0...closure.begin(0)]
      # Only `resources()` may omit the closure; a `;` before it means the
      # closure found belongs to a later statement.
      return if method == "resources" && prelude.includes?(';')
      brace_pos = pos + closure.end(0) - 1
      body_end = find_matching_php_close_brace(content, brace_pos)
      return unless body_end

      name = prelude.match(/['"]([^'"]*)['"]/).try(&.[1]) || ""
      {name, scope_prefix_from_prelude(prelude, method), content[(brace_pos + 1)...body_end], brace_pos + 1, body_end}
    end

    PATH_OPTION_RE = /['"]path['"]\s*=>\s*['"]([^'"]*)['"]/i

    # Resolve the URL prefix a scope/prefix/plugin/resources contributes.
    # `scope` takes the path itself as its first string argument. `prefix` and
    # `plugin` take a name, mounted at an explicit `'path' => '/x'` option or
    # else at the dasherized name (`Admin` -> `/admin`). A `resources()`
    # callback nests under the member path, `/recipes/{recipe_id}`
    # (`RouteBuilder::resources`).
    private def scope_prefix_from_prelude(prelude : String, method : String) : String
      first = prelude.match(/['"]([^'"]*)['"]/)
      name = first ? first[1] : ""
      case method
      when "scope"
        name
      when "resources"
        id = singularize_resource_segment(cake_delimit(name, '_'))
        "/#{resource_url_name(name, prelude)}/{#{id}_id}"
      else
        if path = prelude.match(PATH_OPTION_RE)
          path[1]
        else
          name.empty? ? "" : "/#{cake_delimit(name, '-')}"
        end
      end
    end

    # URL segment of `resources('BlogPosts')`: the `'path'` option, else the
    # dasherized name (`blog-posts`, the default `'inflect' => 'dasherize'`).
    private def resource_url_name(name : String, args : String) : String
      if path = args.match(PATH_OPTION_RE)
        path[1]
      else
        cake_delimit(name, '-')
      end
    end

    # CakePHP `Inflector::dasherize` (delimiter '-') / `underscore` ('_'):
    # `BlogPosts` -> `blog-posts` / `blog_posts`.
    private def cake_delimit(name : String, delimiter : Char) : String
      name.tr(delimiter == '-' ? "_" : "-", delimiter.to_s)
        .gsub(/(?<=\w)([A-Z])/) { |upper| "#{delimiter}#{upper}" }
        .downcase
    end

    FALLBACKS_REGEX  = /(?:\$\w+|Router)(?:->|::)fallbacks\s*\(/
    PUBLIC_METHOD_RE = /(?:^|[\s;{}])((?:(?:public|protected|private|static|final|abstract)\s+)*)function\s+(\w+)\s*\(/
    # `Controller` callbacks a subclass overrides; public, but never actions.
    NON_ACTION_METHODS = Set{"initialize", "beforeFilter", "beforeRender", "afterFilter", "beforeRedirect", "implementedEvents", "viewClasses"}

    # `fallbacks()` connects `/{controller}` and `/{controller}/{action}/*`
    # (dasherized), so each public action of every controller directly in
    # `src/Controller/<controller_ns>/` is served under `prefix`.
    private def fallback_endpoints(prefix : String, file_path : String, controller_ns : String, include_callee : Bool) : Array(Endpoint)
      endpoints = [] of Endpoint
      marker_index = file_path.index("/config/routes.php") || return endpoints
      dir = File.join(file_path[0...marker_index], "src", "Controller")
      dir = File.join(dir, controller_ns) unless controller_ns.empty?

      php_source_files.each do |path|
        next unless File.dirname(path) == dir && path.ends_with?("Controller.php") && scan_accepts?(path)
        controller = File.basename(path, ".php").rchop("Controller")
        next if controller.empty? || controller == "App" || controller == "Error"
        content = php_code(read_file_content(path))
        next if content.matches?(/\babstract\s+class\b/)
        offsets = Noir::CharOffsets.new(content)
        controller_url = build_full_path(prefix, cake_delimit(controller, '-'))
        content.scan(PUBLIC_METHOD_RE) do |m|
          next if m[1].matches?(/\b(?:protected|private|static|abstract)\b/)
          action = m[2]
          next if action.starts_with?('_') || NON_ACTION_METHODS.includes?(action)
          name_pos = offsets.begin(m, 2)
          url = action == "index" ? controller_url : build_full_path(controller_url, cake_delimit(action, '-'))
          endpoint = Endpoint.new(url, "GET", [] of Param, Details.new(PathInfo.new(path, offsets.line(name_pos))))
          # The body helper reads from a visibility keyword onward.
          if include_callee && m[1].includes?("public") && (method_body = extract_php_method_body_after(content, offsets.begin(m, 1)))
            body, start_line = method_body
            attach_php_callees(endpoint, Noir::PhpCalleeExtractor.callees_for_body(body, path, start_line))
          end
          endpoints << endpoint
        end
      end
      endpoints
    end

    private def inside_scope_body?(pos : Int32, scopes : Array(Scope)) : Bool
      scopes.any? { |scope| pos >= scope.body_start && pos < scope.body_end }
    end

    # Determine the HTTP verbs a `connect()` route answers. Prefer the
    # chained `->setMethods([...])` (modern CakePHP), fall back to the
    # legacy `'_method' => '...'` option, and default to GET when neither
    # is present (an unrestricted `connect()` is most commonly reached via
    # GET in these apps).
    private def extract_connect_methods(statement : String) : Array(String)
      if set_methods = statement.match(/->\s*setMethods\s*\(\s*\[([^\]]*)\]/i)
        methods = extract_methods_from_array(set_methods[1])
        return methods unless methods.empty?
      end

      # `_method` sits in the defaults (2nd argument) or the options (3rd),
      # as one verb or a list.
      if legacy = statement.match(/['"]_method['"]\s*=>\s*(?:['"]([^'"]+)['"]|(?:\[|array\s*\()([^\])]*))/i)
        methods = legacy[1]? ? [legacy[1].upcase] : extract_methods_from_array(legacy[2])
        return methods unless methods.empty?
      end

      ["GET"]
    end

    private def extract_methods_from_array(array_body : String) : Array(String)
      methods = [] of String
      array_body.scan(/['"]([^'"]+)['"]/).each do |match|
        methods << match[1].upcase
      end
      methods
    end

    # First `[...]` group in a connect statement — the route options array
    # carrying `controller`/`action`. `setPass`/`setMethods` arrays follow it.
    private def first_bracket_group(statement : String) : String?
      match = statement.match(/\[(.*?)\]/m)
      match ? match[1] : nil
    end

    # CakePHP supports both `{id}` and `:id` route params; the latter is not
    # covered by the engine helper.
    private def extract_route_params(route_path : String) : Array(Param)
      params = extract_brace_path_params(route_path)
      route_path.scan(/:(\w+)/).each do |match|
        params << Param.new(match[1], "", "path")
      end
      params
    end

    private def create_resource_endpoints(resource_path : String,
                                          file_path : String,
                                          details : Details,
                                          include_callee : Bool,
                                          controller_name : String,
                                          args : String) : Array(Endpoint)
      endpoints = [] of Endpoint

      # RouteBuilder's resource map: {path, verb, controller action, map key}.
      # `only` names the map keys (`create`/`update`), not the actions.
      resource_routes = [
        {resource_path, "GET", "index", "index"},
        {resource_path, "POST", "add", "create"},
        {"#{resource_path}/{id}", "GET", "view", "view"},
        {"#{resource_path}/{id}", "PUT", "edit", "update"},
        {"#{resource_path}/{id}", "PATCH", "edit", "update"},
        {"#{resource_path}/{id}", "DELETE", "delete", "delete"},
      ]

      resource_routes.each do |route_info|
        path, method, action, key = route_info
        next unless resource_action_allowed?(args, key)
        params = extract_route_params(path)
        endpoint = Endpoint.new(path, method, params, details.dup)
        attach_route_target_callees(endpoint, {controller_name, action}, file_path) if include_callee
        endpoints << endpoint
      end

      endpoints
    end

    private def attach_route_target_callees(endpoint : Endpoint,
                                            target : Tuple(String, String)?,
                                            routes_file_path : String)
      return unless target

      method_body = extract_controller_action_body(routes_file_path, target[0], target[1])
      return unless method_body

      body, controller_path, start_line = method_body
      callees = Noir::PhpCalleeExtractor.callees_for_body(body, controller_path, start_line)
      attach_php_callees(endpoint, callees)
    end

    private def extract_controller_action_body(routes_file_path : String,
                                               controller_name : String,
                                               action_name : String) : Tuple(String, String, Int32)?
      controller_path = resolve_cakephp_controller_path(routes_file_path, controller_name)
      return unless controller_path && File.exists?(controller_path)

      content = read_file_content(controller_path)
      # Memoized: an interpolated regex literal recompiles (PCRE2 JIT) on
      # every evaluation, and action names repeat across controllers.
      method_regex = @method_def_regexes[action_name] ||= /(?:public|protected|private)\s+(?:static\s+)?function\s+#{action_name}\s*\(/
      method_match = content.match(method_regex)
      return unless method_match

      method_body = extract_php_method_body_after(content, method_match.begin(0))
      return unless method_body

      body, start_line = method_body
      {body, controller_path, start_line}
    rescue e
      logger.debug "Error resolving CakePHP handler #{controller_name}::#{action_name}: #{e}"
      nil
    end

    private def extract_controller_action_target(options_str : String?) : Tuple(String, String)?
      return unless options_str

      controller_match = options_str.match(/['"]controller['"]\s*=>\s*['"]([^'"]+)['"]/)
      action_match = options_str.match(/['"]action['"]\s*=>\s*['"]([^'"]+)['"]/)
      return unless controller_match && action_match

      controller_name = controller_match[1].strip
      action_name = action_match[1].strip
      return if controller_name.empty? || action_name.empty?
      return unless action_name.match(/\A[A-Za-z_]\w*\z/)

      {controller_name, action_name}
    end

    private def resolve_cakephp_controller_path(routes_file_path : String, controller_name : String) : String?
      marker = "/config/routes.php"
      marker_index = routes_file_path.index(marker)
      return unless marker_index

      relative = cakephp_controller_relative_path(controller_name)
      return unless relative

      File.join(routes_file_path[0...marker_index], "src", "Controller", "#{relative}.php")
    end

    private def cakephp_controller_relative_path(controller_name : String) : String?
      normalized = controller_name.gsub("\\", "/").strip
      segments = normalized.split("/").reject(&.empty?)
      return if segments.empty?
      return if segments.any? { |segment| segment == "." || segment == ".." }

      last_index = segments.size - 1
      last_segment = normalize_controller_segment(segments[last_index])
      return if last_segment.empty?

      segments[last_index] = last_segment.ends_with?("Controller") ? last_segment : "#{last_segment}Controller"
      File.join(segments)
    end

    private def normalize_controller_segment(segment : String) : String
      base = segment.strip
      suffix = "Controller"
      base = base[0...(base.size - suffix.size)] if base.ends_with?(suffix)
      return base if base.match(/[A-Z]/) && !base.includes?("_") && !base.includes?("-")

      String.build do |io|
        base.split(/[_-]/).each do |part|
          next if part.empty?

          io << part[0].upcase
          io << part[1..] if part.size > 1
        end
      end
    end
  end
end
