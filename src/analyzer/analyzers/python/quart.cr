require "../../../miniparsers/python"
require "../../../miniparsers/python_request_fields"
require "../../../miniparsers/python_route_extractor_ts"
require "../../engines/python_engine"
require "./flask_family"

module Analyzer::Python
  # Quart is an ASGI re-implementation of Flask's API. Decorator,
  # Blueprint, and request-object shapes mirror Flask 1:1, so this
  # analyzer leans on the same tree-sitter helpers as the Flask one
  # and adds two Quart-specific pieces:
  #
  #   * `@app.websocket("/ws")` — surfaced as `GET` + `protocol = "ws"`
  #     so the existing endpoint pipeline carries it through unchanged
  #   * `await request.get_json()` / `request.json` body extraction —
  #     the same patterns Flask uses; nothing extra is needed because
  #     parameter extraction reads the function body line-by-line and
  #     the `await` prefix doesn't change the access shape.
  class Quart < PythonEngine
    include FlaskFamily
    analyzer_for "python_quart"

    # `@app.websocket("/ws")` is the only attribute outside the
    # standard HTTP-method set that the tree-sitter extractor needs
    # to surface here. The synthesised method stays `GET` so the
    # downstream filter logic (which keys off HTTP methods) keeps
    # working; the analyzer rewrites `protocol` to `"ws"` later.
    WEBSOCKET_ATTRIBUTES = {"websocket" => "GET"}

    private record Route, line : Int32, path : ::String, url : ::String, methods : Array(::String), ws : Bool, handler : Int32
    @routes = Hash(::String, Array(Route)).new
    @method_view_routes = Hash(::String, Array(Tuple(Int32, ::String, ::String, ::String, Array(::String)))).new
    @function_view_routes = Hash(::String, Array(Tuple(Int32, ::String, ::String, ::String, Array(::String)))).new

    def analyze
      state = BlueprintScanState.empty
      path_api_instances = state.path_api_instances
      register_blueprint = state.register_blueprint

      base_paths.each { |base| state.app_instances[{base, "app"}] ||= "" }
      each_python_source do |path, current_base_path|
        @logger.debug "Analyzing #{path}"

        file_content = fetch_file_content(path)
        next unless file_content.includes?("quart") || quart_blueprint_module?(path, file_content)
        lines = fetch_file_lines(path)

        api_instances = Hash(::String, ::String).new
        path_api_instances[path] = api_instances
        view_assignments = Hash(::String, ::String).new

        # Tree-sitter pre-pass: one parse yields decorations + blueprints
        # (previously two full parses of the same buffer).
        ts_decorations, ts_blueprints = Noir::TreeSitterPythonRouteExtractor.extract_decorations_and_blueprints(
          file_content, ["quart"], nil, WEBSOCKET_ATTRIBUTES
        )
        ts_decorations.each do |decoration|
          is_ws = decoration.attribute_name == "websocket"
          decoration.paths.each do |url|
            route = Route.new(decoration.decorator_line, path, url, decoration.methods, is_ws, decoration.def_line)
            (@routes[decoration.router_name] ||= [] of Route) << route
          end
        end

        ts_blueprints.each do |bp|
          state.blueprint_prefixes[{current_base_path, bp.name}] ||= bp.prefix
          api_instances[bp.name] ||= bp.prefix
        end

        python_syntax(lines).calls.each do |call|
          case call.name
          when "Quart"
            name = call.binding || next
            api_instances[name] ||= ""
            state.app_instances[{current_base_path, name}] ||= ""
          when "as_view"
            call.binding.try { |name| view_assignments[name] = call.receiver }
          when "register_blueprint"
            record_family_blueprint_registration(path, current_base_path, lines, api_instances, state, call)
          when "add_url_rule"
            rule = call.argument(0, "rule") || call.argument(0, "path") || next
            route_path = rule.literal || next
            view = call.argument(2, "view_func") || call.args[1]? || next
            target = view.reference || next
            class_name = target.ends_with?(".as_view") ? target.rchop(".as_view") : view_assignments[target]?
            views = class_name ? @method_view_routes : @function_view_routes
            (views[call.receiver] ||= [] of Tuple(Int32, ::String, ::String, ::String, Array(::String))) << {call.row, path, route_path, class_name || target, call.methods}
          end
        end
      end

      resolve_family_blueprint_prefixes(state)

      # Iterate through the collected route decorations and extract endpoints
      @routes.each do |router_name, router_info_list|
        router_info_list.each do |router_info|
          line_index, path, route_path = router_info.line, router_info.path, router_info.url
          is_ws = router_info.ws
          source = fetch_file_content(path)
          lines = fetch_file_lines(path)
          prefixes = router_prefixes(path_api_instances, register_blueprint, path, router_name)

          class_def_index = router_info.handler
          function = python_syntax(lines).function_rows[class_def_index]? || next
          function_name = function.name
          codeblock_lines = lines[class_def_index..function.end_row]
          codeblock = codeblock_lines.join('\n')
          handler_callees = build_callees_from(
            codeblock,
            class_def_index,
            path,
            definition_base_path: python_base_path_for(path),
            source: source,
          )
          handler = handler_at(lines, class_def_index, path)

          if is_ws
            # `@app.websocket("/ws")` always emits a single WS endpoint;
            # methods array is forced to GET upstream so the filter
            # plumbing doesn't drop it. Skip param extraction — Quart
            # WebSocket handlers don't read `request.<field>`.
            prefixes.each do |route_prefix|
              route_url = "#{route_prefix}#{route_path}"
              route_url = "/#{route_url}" unless route_url.starts_with?("/")
              details = Details.new(PathInfo.new(path, line_index + 1))
              endpoint = Endpoint.new(route_url.gsub("//", "/"), "GET", details)
              endpoint.protocol = "ws"
              endpoint.handler = handler
              handler_callees.each { |c| endpoint.push_callee(c) }
              result << endpoint
            end
            next
          end

          default_method = HTTP_METHODS.find { |http_method| function_name.downcase == http_method.downcase } || "GET"
          prefixes.flat_map { |p| get_endpoints(default_method, route_path, router_info.methods, codeblock_lines, p) }.each do |route_endpoint|
            route_endpoint.details = Details.new(PathInfo.new(path, line_index + 1))
            route_endpoint.handler = handler
            handler_callees.each { |c| route_endpoint.push_callee(c) }
            result << route_endpoint
          end
        end
      end

      @function_view_routes.each do |router_name, route_infos|
        route_infos.each do |route_info|
          line_index, path, route_path, function_name, methods = route_info
          source = fetch_file_content(path)
          lines = fetch_file_lines(path)
          prefixes = router_prefixes(path_api_instances, register_blueprint, path, router_name)

          function_path = path
          function_source = source
          function_lines = lines
          function_def_index = function_name.includes?(".") ? nil : find_function_def(lines, function_name)
          unless function_def_index
            import_modules = find_imported_modules(python_base_path_for(path), path, source)
            resolved = resolve_external_handler(function_name, path, import_modules)
            next unless resolved

            function_path, resolved_name = resolved
            next unless File.exists?(function_path)

            function_source = fetch_file_content(function_path)
            function_lines = fetch_file_lines(function_path)
            function_def_index = find_function_def(function_lines, resolved_name)
            next unless function_def_index
          end

          function = python_syntax(function_lines).function_rows[function_def_index]? || next
          codeblock_lines = function_lines[function_def_index..function.end_row]
          codeblock = codeblock_lines.join('\n')
          route_methods = methods.empty? ? ["GET"] : methods

          handler_callees = build_callees_from(
            codeblock,
            function_def_index,
            function_path,
            definition_base_path: python_base_path_for(function_path),
            source: function_source,
          )

          prefixes.flat_map { |p| get_endpoints(route_methods.first, route_path, route_methods, codeblock_lines, p) }.each do |route_endpoint|
            route_endpoint.details = Details.new(PathInfo.new(path, line_index + 1))
            handler_callees.each { |c| route_endpoint.push_callee(c) }
            result << route_endpoint
          end
        end
      end

      @method_view_routes.each do |router_name, route_infos|
        route_infos.each do |route_info|
          line_index, path, route_path, class_name, methods = route_info
          source = fetch_file_content(path)
          lines = fetch_file_lines(path)
          prefixes = router_prefixes(path_api_instances, register_blueprint, path, router_name)

          class_def_index = find_python_class_def(lines, class_name)
          next if class_def_index < 0

          members = python_syntax(lines).methods_by_scope[class_def_index]? || next
          route_methods = methods.dup
          if route_methods.empty?
            route_methods.concat(extract_class_declared_methods(lines, class_def_index, 0))
            members.each { |decl| route_methods << decl.name.upcase if HTTP_METHODS.includes?(decl.name) }
          end
          route_methods << "GET" if route_methods.empty?
          route_methods.uniq.each do |http_method|
            function = members.find(&.name.==(http_method.downcase)) || members.find(&.name.==("dispatch_request")) || next
            method_def_index = function.row
            codeblock_lines = lines[function.row..function.end_row]
            codeblock = codeblock_lines.join('\n')
            handler_callees = build_callees_from(
              codeblock,
              method_def_index,
              path,
              definition_base_path: python_base_path_for(path),
              source: source,
            )

            prefixes.flat_map { |p| get_endpoints(http_method, route_path, [http_method], codeblock_lines, p) }.each do |route_endpoint|
              route_endpoint.details = Details.new(PathInfo.new(path, line_index + 1))
              handler_callees.each { |c| route_endpoint.push_callee(c) }
              result << route_endpoint
            end
          end
        end
      end

      Fiber.yield
      result
    end

    # A route module that never names quart itself: the large-app layout's
    # `main/views.py` does `from . import main` and decorates `@main.route`,
    # the Blueprint living in `main/__init__.py`. Claim it when it routes
    # and imports from a module that does mention quart.
    private def quart_blueprint_module?(path : ::String, source : ::String) : Bool
      return false unless source.matches?(Flask::ROUTE_DECORATOR_RE)
      imported_symbols(path).each_value.any? { |(file, _)| fetch_file_content(file).includes?("quart") }
    end

    REQUEST_ATTRIBUTES = REQUEST_PARAM_FIELDS.transform_values(&.[1]).merge({"get_json()" => "json"})

    private def extract_request_params(codeblock_lines : Array(::String)) : Array(Param)
      body = codeblock_lines.join('\n')
      return [] of Param unless body.includes?("request")
      syntax = Noir::PythonSourceIndex.parse(body)
      fields = Noir::PythonRequestFields.extract(syntax, "request", REQUEST_ATTRIBUTES)
      syntax.assignments.each do |assignment|
        rhs = assignment.receiver
        next unless rhs.starts_with?("json.loads(") && rhs.includes?("request.data")
        syntax.reads.each { |read| fields << {read.key, "json"} if read.receiver == assignment.name }
      end
      fields.uniq.map { |name, type| Param.new(name, "", type) }
    end
  end
end
