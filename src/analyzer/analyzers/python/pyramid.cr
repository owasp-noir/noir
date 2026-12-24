require "../../engines/python_engine"
require "../../../miniparsers/python_request_fields"

module Analyzer::Python
  class Pyramid < PythonEngine
    analyzer_for "python_pyramid"

    # Reference: https://docs.pylonsproject.org/projects/pyramid/en/latest/narr/urldispatch.html
    #
    # Pyramid wires requests in two steps:
    #
    #   1. `config.add_route("name", "/path/{id}")` — declares a named route
    #      with a path pattern. Path parameters use `{name}` syntax.
    #
    #   2. A view is attached to that route either declaratively via
    #      `@view_config(route_name="name", request_method="GET")` on a
    #      function, or imperatively via
    #      `config.add_view(view, route_name="name", request_method="POST")`.
    #
    # The analyzer runs in two passes per file: first it builds a route
    # name→path map from `add_route` calls, then it walks view bindings
    # and emits endpoints, extracting request parameters from the
    # decorated function body.
    #
    # Parameter accessors on `request`:
    #   request.matchdict["id"]                    → path (but we already
    #                                                have those from the URL)
    #   request.GET / request.params["k"]          → query
    #   request.POST["k"]                          → form
    #   request.json_body["k"] / request.json["k"] → json
    #   request.headers["X-Foo"]                   → header
    #   request.cookies["foo"]                     → cookie

    ACCESSORS = {
      "params" => "query", "GET" => "query", "POST" => "form",
      "json_body" => "json", "json" => "json", "headers" => "header", "cookies" => "cookie",
    }

    alias RouteMap = Hash(Tuple(String, String), Tuple(String, Array(String)))

    def analyze
      route_map = RouteMap.new
      each_python_source do |path, base_path|
        source = read_file_content(path)
        next unless source.includes?("add_route") || source.includes?("add_static_view")
        Noir::PythonSourceIndex.parse(source).calls.each do |call|
          next if call.receiver.empty?
          case call.name
          when "add_route"
            name = call.argument(0, "name").try(&.literal) || next
            pattern = call.argument(1, "pattern").try(&.literal) || next
            route_map[{base_path, name}] = {pattern, call.methods("request_method")}
          when "add_static_view"
            name = call.argument(0, "name").try(&.literal).try(&.presence) || next
            result << Endpoint.new(static_view_route_path(name), "GET", Details.new(PathInfo.new(path, call.row + 1)))
          end
        end
      end

      each_python_source do |path, base_path|
        source = read_file_content(path)
        next unless source.includes?("view_config") || source.includes?("add_view")
        syntax = Noir::PythonSourceIndex.parse(source)
        defaults = {} of Int32 => String
        functions = syntax.functions.to_h { |decl| {decl.name, decl} }
        syntax.calls.each do |call|
          name = call.args.find(&.keyword.==("route_name")).try(&.literal)
          case call.name
          when "view_defaults"
            if name && (row = call.definition_row)
              defaults[row] = name
            end
            next
          when "view_config"
            row = call.definition_row || next
            function = syntax.function_rows[row]? || next
            name ||= function.scope.try { |scope| defaults[scope]? }
          when "add_view"
            next if call.receiver.empty?
            function = call.argument(0, "view").try(&.reference).try { |ref| functions[ref]? }
          else
            next
          end
          next unless name
          route_path, declared = route_map[{base_path, name}]? || next
          methods = call.methods("request_method")
          methods = declared if methods.empty?
          methods = ["GET"] if methods.empty?
          emit_endpoints(path, call.row, route_path, methods, function.try(&.body).to_s, function.try(&.body_row),
            definition_base_path: base_path, source: source)
        end
      end
      result
    end

    private def static_view_route_path(name : String) : String
      normalized = name.gsub(/\/+/, "/")
      normalized = "/#{normalized}" unless normalized.starts_with?("/")
      normalized = normalized[0...-1] if normalized.ends_with?("/") && normalized != "/"
      normalized == "/" ? "/*" : "#{normalized}/*"
    end

    private def emit_endpoints(path : String, line_index : Int32, route_path : String,
                               methods : Array(String), body : String, body_row : Int32?,
                               *,
                               definition_base_path : String,
                               source : String)
      path_params = Noir::URLPath.params(route_path, Noir::URLPath::BRACE_OR_SPLAT, unique: true)
      request_params = Noir::PythonRequestFields.extract(body, "request", ACCESSORS).map { |name, type| Param.new(name, "", type) }

      handler_callees = body_row ? build_callees_from(
        body,
        body_row,
        path,
        definition_base_path: definition_base_path,
        source: source
      ) : [] of Callee

      details = Details.new(PathInfo.new(path, line_index + 1))
      methods.each do |method|
        endpoint = Endpoint.new(route_path, method, details)
        path_params.each { |p| endpoint.push_param(p) }
        request_params.each do |p|
          # form/json params only make sense for body-bearing methods; we
          # don't filter here because Pyramid's accessor names already
          # carry the method implication (request.POST → form), and the
          # detector's method list governs which endpoints exist.
          endpoint.push_param(p)
        end
        handler_callees.each { |c| endpoint.push_callee(c) }
        result << endpoint
      end
    end
  end
end
