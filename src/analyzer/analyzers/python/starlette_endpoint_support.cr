require "../../engines/python_engine"
require "../../../miniparsers/python_request_fields"

module Analyzer::Python
  # Starlette's path syntax and the request reads in a Starlette endpoint
  # body, shared by every adapter whose handlers are Starlette endpoints
  # (Starlette itself, FastMCP's `custom_route`).
  module StarletteEndpointSupport
    REQUEST_TYPES = {"path_params" => "path", "query_params" => "query", "headers" => "header", "cookies" => "cookie",
                     "json()" => "json", "form()" => "form"}
    BODY_METHODS = {"json" => "json", "form" => "form"}

    private def normalize_route_url(prefix : ::String, route_path : ::String) : ::String
      full_url = Noir::URLPath.normalize(prefix + route_path, collapse: true)
      full_url = Noir::URLPath.unescape_braces(full_url)
      # `{p:path}` stays: it spans `/`, so it is not `{p}`.
      Noir::URLPath.strip_type_converters(full_url)
    end

    private def extract_path_params(route_path : ::String) : Array(Param)
      Noir::URLPath.params(route_path, Noir::URLPath::BRACE_CONVERTER, unique: true, doubled_braces: true)
    end

    private def starlette_handler_context(lines : Array(::String),
                                          def_line : Int32,
                                          request_name : ::String,
                                          path : ::String,
                                          *,
                                          definition_base_path : ::String,
                                          source : ::String) : Tuple(Array(Param), Array(Callee))
      params = [] of Param
      function = python_syntax(lines).function_rows[def_line]? || return {params, [] of Callee}
      body = Noir::PythonSourceIndex.parse(function.body)
      Noir::PythonRequestFields.extract(body, request_name, REQUEST_TYPES,
        alternate_accessor: "self.request", body_methods: BODY_METHODS).each do |name, type|
        params << Param.new(name, "", type)
      end
      callees = build_callees_from(function.body, function.body_row, path, definition_base_path: definition_base_path, source: source)
      {params, callees}
    end

    private def add_unique(params : Array(Param), param : Param)
      return if params.any? { |p| p.name == param.name && p.param_type == param.param_type }
      params << param
    end
  end
end
