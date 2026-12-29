require "../../../miniparsers/python_request_fields"

module Analyzer::Python
  # Both frameworks expose Starlette's Request. FastAPI obtains path
  # parameters from the route and reports only named body fields.
  module ASGIRequestInputs
    ASGI_TYPES = {"query_params" => "query", "headers" => "header", "cookies" => "cookie",
                  "json()" => "json", "form()" => "form"}
    STARLETTE_TYPES = ASGI_TYPES.merge({"path_params" => "path"})
    BODY_METHODS    = {"json" => "json", "form" => "form"}

    @asgi_keys : Tuple(Noir::PythonSourceIndex, Hash(::String, ::String))?

    private def asgi_request_inputs(source : Noir::PythonSourceIndex, function : Noir::PythonSourceIndex::Declaration,
                                    name : ::String, *, starlette : Bool, path_keys : Array(::String)? = nil) : Array(Param)
      # Only unconditional top-level handlers have a contiguous event slice.
      events = source.function_events(function.row)
      index = events ? source : Noir::PythonSourceIndex.parse(function.body)
      if index.key_reads && (!events || events.any?(&.kind.key_read?))
        cached = @asgi_keys
        unless cached && cached[0].same?(source)
          @asgi_keys = cached = {source, source.request_key_strings}
        end
        constants = cached[1]
      end
      constructors = Set(::String).new if index.constructions && source.module_binds?("dict")
      Noir::PythonRequestFields.extract(index, name, starlette ? STARLETTE_TYPES : ASGI_TYPES,
        events: events, root_scope: events ? function.row : nil, constants: constants, constructors: constructors, path_keys: path_keys,
        alternate_accessor: starlette ? "self.request" : name, body_methods: starlette ? BODY_METHODS : nil
      ).map { |key, type| Param.new(key, "", type) }
    end
  end
end
