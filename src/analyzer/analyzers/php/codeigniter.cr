require "../../../miniparsers/php_calls"
require "../../engines/php_engine"
require "../../../miniparsers/codeigniter_route_pattern"
require "./codeigniter_callbacks"
require "./codeigniter_values"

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

    # PHP interpolation of more than a plain variable. Its brackets belong to
    # the expression, not to the route pattern.
    # A resolved name is already `{name}` here.
    INTERPOLATION_RE = /\{[{$]|\$\{|(?:\{[A-Za-z_]\w*\}|\$[A-Za-z_]\w*)(?:\[|\??->)/

    # group()/environment() bodies nested deeper than this are not followed:
    # each level is one recursion, and a hostile depth would overflow the
    # stack and kill the process.
    MAX_GROUP_DEPTH = 32

    # Set when a group body was skipped for nesting past MAX_GROUP_DEPTH.
    private class DepthLimit
      property? hit = false
    end

    # A `$routes->name(...)` call: where it starts and its arguments.
    record RouteCall, name : String, start : Int32, args : Array(Range(Int32, Int32))

    # What a group applies to the routes in it. `namespace` is nil when the
    # group's options could not be read. Under a prefix that is itself a regex
    # (`regex`) routes keep their path as written.
    private record RouteScope, prefix : String, namespace : String?, depth : Int32, regex : Bool = false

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
        content = read_file_content(path)
        source = PhpSource.new(path, content)
        limit = DepthLimit.new
        limit.hit = source.truncated?
        calls = route_calls(source)
        callbacks = RouteCallbacks.new(source, calls)
        calls = calls.reject { |call| callbacks.followed?(call.start) }
        endpoints.concat(analyze_route_calls(calls, RouteScope.new("", "App\\Controllers", 0), RouteValues.new(source, callbacks), include_callee, limit))
        if limit.hit?
          Noir::SkippedFiles.record(tech, path, "route groups nested deeper than #{MAX_GROUP_DEPTH} levels were not followed")
        end
        endpoints.concat(analyze_ci3_routes(php_code(content), path))
      rescue e
        logger.debug "Error analyzing routes file #{path}: #{e}"
        Noir::SkippedFiles.record(tech, path, e.message.presence || e.class.name)
      end
      endpoints
    end

    # Every router call of the file, in source order.
    private def route_calls(source : PhpSource) : Array(RouteCall)
      source.parser.calls.compact_map do |call|
        next unless call.operator == "->" && call.receiver == "$routes"
        name = call.name.downcase
        next unless ROUTE_VERBS.includes?(name) || name.in?("group", "environment", "resource", "presenter", "match", "add")
        args = call.args.map(&.value)
        if call.args.any?(&.name)
          # PHP 8 permits named arguments in any order.
          order = case name
                  when "group"                 then %w[name options callback]
                  when "environment"           then %w[env callback]
                  when "resource", "presenter" then %w[name options]
                  when "match"                 then %w[match from to options]
                  else                              %w[from to options]
                  end
          args = call.args.map_with_index { |arg, i| {order.index(arg.name) || i, arg.value} }.sort_by!(&.first).map(&.last)
        end
        RouteCall.new(name, call.start, args)
      end
    end

    # The endpoints of `calls`, the ones written in `scope`. The kinds are
    # read in a fixed order, which decides the row a duplicate route keeps.
    private def analyze_route_calls(calls : Array(RouteCall), scope : RouteScope, values : RouteValues,
                                    include_callee : Bool, limit : DepthLimit) : Array(Endpoint)
      endpoints = [] of Endpoint

      # 1. $routes->group('prefix', [opts]?, function($routes) { ... })
      calls = split_callbacks(calls, "group", values, limit) do |call, options, inner|
        next limit.hit = true if scope.depth >= MAX_GROUP_DEPTH
        prefix = route_string(call.args[0], values)
        inner_prefix = prefix ? build_full_path(scope.prefix, rooted(prefix)) : scope.prefix
        inner_scope = RouteScope.new(inner_prefix, group_namespace(options, scope, values.routes), scope.depth + 1, scope.regex || Noir::CodeIgniterRoutePattern.regex?(prefix || ""))
        routes = analyze_route_calls(inner, inner_scope, values, include_callee, limit)
        # Under a prefix that does not evaluate, a route keeps the path it
        # adds but is marked: the URL it is served at is not known.
        routes.map!(&.mark_resolution("prefix")) unless prefix
        endpoints.concat(routes)
      end

      # 2. $routes->environment('env', function($routes) { ... }) keeps the prefix
      calls = split_callbacks(calls, "environment", values, limit) do |_, _, inner|
        next limit.hit = true if scope.depth >= MAX_GROUP_DEPTH
        endpoints.concat(analyze_route_calls(inner, scope.copy_with(depth: scope.depth + 1), values, include_callee, limit))
      end

      # 3. $routes->get/post/put/patch/delete/options/head('path', ...)
      calls.each do |call|
        next unless ROUTE_VERBS.includes?(call.name)
        endpoints.concat(route_endpoints(call, 0, [call.name.upcase], scope, values, include_callee))
      end

      # 4. $routes->match(['get','post'], 'path', ...)
      calls.each do |call|
        next unless call.name == "match" && call.args.size > 1
        methods = values.routes.text(call.args[0])
        next unless methods.starts_with?('[') && methods.ends_with?(']')
        endpoints.concat(route_endpoints(call, 1, extract_methods_from_array(methods), scope, values, include_callee))
      end

      # 5. $routes->add('path', ...) — any HTTP verb
      calls.each do |call|
        next unless call.name == "add"
        endpoints.concat(route_endpoints(call, 0, ANY_ROUTE_HTTP_METHODS, scope, values, include_callee))
      end

      # 6. $routes->resource('photos', [...]) — RESTful API resource, and
      # $routes->presenter('photos', [...]) — controller-style HTML resource.
      # Both honour `only` / `except` in their options array.
      calls.each do |call|
        next unless call.name.in?("resource", "presenter") && (path = route_path(call, 0, scope, values))
        next unless read = resource_options(call, values)
        options, known = read
        details = route_details(values.routes.path, values.routes.code, call.start)
        routes = call.name == "resource" ? create_resource_endpoints(path, details, options, scope.regex) : create_presenter_endpoints(path, details, options, scope.regex)
        # Which actions the options leave registered is not known.
        routes.map!(&.mark_resolution("registration")) unless known
        endpoints.concat(mark_detached(routes, call, values))
      end

      endpoints
    end

    ROUTE_VERBS = {"get", "post", "put", "patch", "delete", "options", "head"}

    # Yields each `name` call whose callback is known with the options before
    # the callback and the calls inside it, and returns the calls outside all
    # of them. A callback's routes never belong to the scope around it,
    # whatever its other arguments are.
    private def split_callbacks(calls : Array(RouteCall), name : String, values : RouteValues, limit : DepthLimit,
                                & : RouteCall, Range(Int32, Int32)?, Array(RouteCall) ->) : Array(RouteCall)
      outside = [] of RouteCall
      index = 0
      while call = calls[index]?
        index += 1
        callback = call.name == name ? values.callbacks.of(call) : nil
        unless callback
          outside << call
          next
        end
        options = callback.position > 1 ? call.args[1] : nil
        if callback.stored?
          followed = values.callbacks.follow(callback) { |inner| yield call, options, inner }
          limit.hit = true unless followed
          next
        end
        inner = [] of RouteCall
        while (nested = calls[index]?) && nested.start < callback.unit.stop
          inner << nested
          index += 1
        end
        yield call, options, inner
      end
      outside
    end

    # The options of a resource or presenter call as written, through a
    # variable too, and whether they say which actions are registered. When
    # they do not, a literal path keeps the actions its text leaves and any
    # other gives nil.
    private def resource_options(call : RouteCall, values : RouteValues) : Tuple(String, Bool)?
      return {"", true} unless range = call.args[1]?
      source = values.routes
      if name = source.text(range).match(/\A\$(\w+)\z/)
        range = source.variable(name[1], range.begin).try(&.expr) || range
      end
      return {source.text(range), true} if source.array_entries(range).try(&.all? { |entry| readable_option?(entry, source) })
      return unless lone_literal?(call.args[0], source)
      {source.text(call.args[1].begin...call.args.last.end)[OPTIONS_TEXT_RE], false}
    end

    OPTIONS_TEXT_RE = /\A#{CALL_ARGS_TAIL}/m
    # A string that is the same in PHP as it is written.
    PLAIN_LITERAL_RE = /\A\s*(['"])([^'"\\$]+)\1\s*\z/

    # Whether an entry of the options is known not to be an action filter, or
    # is one written as a string or a list of strings.
    private def readable_option?(entry : Noir::PhpBlockParser::ArrayEntry, source : PhpSource) : Bool
      key = entry.key || return !source.text(entry.value).starts_with?("...")
      return false unless name = source.text(key).match(PLAIN_LITERAL_RE)
      return true unless name[2].in?("only", "except")
      return true if source.text(entry.value).matches?(PLAIN_LITERAL_RE)
      !!source.array_entries(entry.value).try(&.all? { |action| action.key.nil? && source.text(action.value).matches?(PLAIN_LITERAL_RE) })
    end

    # Marks the routes of a call in a function that a group may run: the
    # prefix it adds is not known.
    private def mark_detached(endpoints : Array(Endpoint), call : RouteCall, values : RouteValues) : Array(Endpoint)
      return endpoints unless values.callbacks.detached?(call.start)
      endpoints.map!(&.mark_resolution("prefix"))
    end

    # The namespace of a group's handlers: its `namespace` option, else the
    # one around it. Unknown when the options are not an array literal.
    private def group_namespace(options : Range(Int32, Int32)?, scope : RouteScope, source : PhpSource) : String?
      return scope.namespace unless options
      extract_group_namespace(source.text(options)) || scope.namespace if source.array_entries(options)
    end

    # The full pattern of the route whose path is argument `index`, or nil when
    # it does not evaluate: no fragment of it is a route.
    private def route_path(call : RouteCall, index : Int32, scope : RouteScope, values : RouteValues) : String?
      path = call.args[index]?.try { |arg| route_string(arg, values) }.presence
      build_full_path(scope.prefix, rooted(path)) if path
    end

    # One endpoint per method for a call whose path is argument `index` and
    # whose handler is the next one.
    private def route_endpoints(call : RouteCall, index : Int32, methods : Array(String), scope : RouteScope,
                                values : RouteValues, include_callee : Bool) : Array(Endpoint)
      return [] of Endpoint unless pattern = route_path(call, index, scope, values)
      source = values.routes
      details = route_details(source.path, source.code, call.start)
      handler = extract_ci4_handler(call.args[index + 1]?.try { |arg| source.text(arg) }) if include_callee
      endpoints = pattern_endpoints(pattern, methods, details, as_written: scope.regex)
      endpoints.each do |endpoint|
        scope.namespace.try { |namespace| attach_route_target_callees(endpoint, handler, source.path, namespace) } if include_callee
      end
      mark_detached(endpoints, call, values)
    end

    private def route_details(file_path : String, offsets : Noir::CharOffsets, start : Int32) : Details
      Details.new(PathInfo.new(file_path, offsets.line(start)))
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

        details = route_details(file_path, offsets, offsets.begin(match))
        endpoints.concat(pattern_endpoints(rooted(route_path.gsub("\\\\", "\\")), methods, details, ci3: true))
      end

      endpoints
    end

    # CI4 default RESTful API resource routes
    private def create_resource_endpoints(resource_path : String, details : Details, args : String, as_written : Bool) : Array(Endpoint)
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
      resource_route_endpoints(resource_routes, details, args, as_written)
    end

    # CI4 presenter (HTML form) resource routes
    private def create_presenter_endpoints(resource_path : String, details : Details, args : String, as_written : Bool) : Array(Endpoint)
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
      resource_route_endpoints(presenter_routes, details, args, as_written)
    end

    private def resource_route_endpoints(routes : Array(Tuple(String, String, String)), details : Details, args : String, as_written : Bool) : Array(Endpoint)
      routes.flat_map do |pattern, method, action|
        next [] of Endpoint unless resource_action_allowed?(args, action)
        pattern_endpoints(pattern, [method], details, as_written: as_written)
      end
    end

    private def rooted(path : String) : String
      path.starts_with?("/") ? path : "/#{path}"
    end

    # A pattern that is not decoded is reported as written, with only its
    # placeholders converted, and marked as a regex.
    private def pattern_endpoints(pattern : String, methods : Array(String), details : Details,
                                  as_written : Bool = false, ci3 : Bool = false) : Array(Endpoint)
      interpolated = pattern.matches?(INTERPOLATION_RE)
      routes = Noir::CodeIgniterRoutePattern.decode(pattern, named_groups: ci3) unless interpolated || as_written
      methods.flat_map do |method|
        if routes
          routes.map { |route| Endpoint.new(route.url, method, route.params.map { |name| Param.new(name, "", "path") }, details.dup) }
        else
          url = normalize_route(pattern)
          params = extract_ci_path_params(url)
          # `{4}` in a regex is a quantifier.
          params.reject!(&.name[0].ascii_number?) unless interpolated
          endpoint = Endpoint.new(url, method, params, details.dup)
          endpoint.kind = "regex" unless interpolated
          [endpoint]
        end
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
      rooted(normalized)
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
