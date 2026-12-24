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
        endpoints = analyze_routes_content(content, path, include_callee)
      rescue e
        logger.debug "Error analyzing routes file #{path}: #{e}"
        Noir::SkippedFiles.record(tech, path, e.message.presence || e.class.name)
      end
      endpoints
    end

    private record Scope, stop : Int32, prefix : String, namespace : String?

    private def analyze_routes_content(content : String, file_path : String, include_callee : Bool) : Array(Endpoint)
      endpoints = [] of Endpoint
      parser = Noir::PhpBlockParser.new(content)
      offsets = Noir::CharOffsets.new(content)
      scopes = [Scope.new(content.size, "", "")]
      skip_to = 0
      parser.calls.each do |call|
        next if call.start < skip_to
        next unless call.receiver.starts_with?('$') || call.receiver == "Router"
        while scopes.size > 1 && scopes.last.stop <= call.start
          scopes.pop
        end
        prefix, namespace = scopes.last.prefix, scopes.last.namespace
        kind = call.name.downcase
        if kind == "fallbacks"
          endpoints.concat(fallback_endpoints(prefix, file_path, namespace, include_callee)) if namespace
          next
        end
        name = parser.literal(call.argument(0, "route", "path", "name", "plugin", "controller", "prefix")) || next
        details = Details.new(PathInfo.new(file_path, offsets.line(call.start)))
        if kind.in?("scope", "prefix", "plugin", "resources")
          options = call.argument(1, "options", "params")
          options = nil if parser.closure(options)
          override = parser.fields(options)["path"]?
          segment = override || cake_delimit(name, '-')
          case kind
          when "resources"
            resource_path = build_full_path(prefix, segment)
            args = options.try { |span| parser.text(span) } || ""
            endpoints.concat(create_resource_endpoints(resource_path, file_path, details, include_callee, name, args))
            id = singularize_resource_segment(cake_delimit(name, '_'))
            segment = "#{segment}/{#{id}_id}"
          when "scope"
            segment = name
          when "prefix"
            part = normalize_controller_segment(name)
            namespace = namespace.try { |ns| ns.empty? ? part : "#{ns}/#{part}" }
          when "plugin"
            namespace = nil
          end
          callback = call.args.compact_map { |arg| parser.closure(arg.value) }.last? || next
          if scopes.size > ROUTE_GROUP_MAX_DEPTH
            record_route_group_depth_skip(file_path)
            skip_to = callback.stop
          else
            scopes << Scope.new(callback.stop, build_full_path(prefix, segment), namespace)
            skip_to = callback.body.begin
          end
          next
        end
        next unless kind == "connect" || ANY_ROUTE_HTTP_METHODS.includes?(kind.upcase)
        route = build_full_path(prefix, name)
        target_arg = call.argument(1, "defaults", "target")
        target = extract_controller_action_target(target_arg.try { |span| parser.text(span) })
        methods = kind == "connect" ? connect_methods(parser, call) : [kind.upcase]
        methods.each do |method|
          endpoint = Endpoint.new(route, method, extract_route_params(route), details.dup)
          attach_route_target_callees(endpoint, target, file_path) if include_callee
          endpoints << endpoint
        end
        skip_to = call.stop
      end
      endpoints
    end

    private def connect_methods(parser : Noir::PhpBlockParser, call : Noir::PhpBlockParser::Call) : Array(String)
      if link = parser.chain(call).find(&.name.==("setMethods"))
        verbs = parser.strings(link.argument(0, "methods"))
        return verbs.map(&.upcase) unless verbs.empty?
      end
      call.args.each do |arg|
        parser.entries(arg.value).each do |entry|
          next unless parser.literal(entry.key) == "_method"
          verbs = parser.strings(entry.value)
          return verbs.map(&.upcase) unless verbs.empty?
        end
      end
      ["GET"]
    end

    # CakePHP `Inflector::dasherize` (delimiter '-') / `underscore` ('_'):
    # `BlogPosts` -> `blog-posts` / `blog_posts`.
    private def cake_delimit(name : String, delimiter : Char) : String
      name.tr(delimiter == '-' ? "_" : "-", delimiter.to_s)
        .gsub(/(?<=\w)([A-Z])/) { |upper| "#{delimiter}#{upper}" }
        .downcase
    end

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
