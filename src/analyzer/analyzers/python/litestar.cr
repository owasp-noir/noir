require "../../engines/python_engine"
require "../../../miniparsers/python_request_fields"

module Analyzer::Python
  class Litestar < PythonEngine
    analyzer_for "python_litestar"

    alias Syntax = Noir::PythonSourceIndex
    DECORATORS        = %w[get post put patch delete head options route websocket websocket_listener websocket_stream]
    PARAMETER_MARKERS = {"HeaderParameter" => "header", "CookieParameter" => "cookie", "QueryParameter" => "query"}
    REQUEST_ATTRS     = {"query_params" => "query", "path_params" => "path", "headers" => "header", "cookies" => "cookie"}

    # `classify_param` runs once per typed handler parameter and rebuilt
    # one PCRE2 pattern per primitive type on every call.
    PRIMITIVE_TYPE_PATTERNS = ["str", "int", "float", "bool", "bytes", "UUID", "date", "datetime"].map do |t|
      /\b#{t}\b/
    end

    BODY_MODEL_RE    = /\A\s*([A-Z][A-Za-z0-9_]*)\s*\z/
    FORM_ENCODING_RE = /RequestEncodingType\.(?:URL_ENCODED|MULTI_PART)/
    # Bases a body model's own fields are complete under; any other base
    # may contribute fields this pass does not follow.
    MODEL_ROOT_BASES = Set{"BaseModel", "Struct", "msgspec.Struct", "pydantic.BaseModel", "object", "TypedDict"}
    # `"file\0name"` of a handler, controller or router -> its prefixes.
    @handler_prefixes = Hash(::String, Array(::String)).new
    @dependency_keys = Hash(::String, Set(::String)).new
    @app_dependency_keys = Set(::String).new
    @model_fields = Hash(Tuple(::String, ::String), Array(::String)?).new
    @model_fields_mutex = Mutex.new

    def analyze
      edges = [] of Tuple(::String, ::String, ::String)
      routers = Set(::String).new

      # Pass 1 (sequential): the project-wide router graph.
      each_python_source do |path, current_base_path|
        source = read_file_content(path)
        next unless source.includes?("litestar")

        syntax = Syntax.parse(source)
        collect_dependency_keys(path, syntax)
        collect_router_edges(path, current_base_path, source, syntax, routers, edges)
      end
      children = edges.map(&.[2]).to_set
      routers.each { |router| @handler_prefixes[router] = [""] unless children.includes?(router) }
      propagate_mount_prefixes(@handler_prefixes, edges) { |parent_prefix, router_path| "#{parent_prefix}#{router_path}" }

      # Pass 2 (parallel): per-file route extraction is independent once
      # the prefix map is frozen.
      parallel_python_sources do |path, current_base_path|
        source = read_file_content(path)
        next unless source.includes?("litestar")

        analyze_file(path, source, current_base_path)
      end

      Fiber.yield
      result
    end

    private def analyze_file(path : ::String,
                             source : ::String,
                             definition_base_path : ::String)
      lines = source.lines
      syntax = Syntax.parse(source)
      controllers = collect_controller_prefixes(syntax)
      syntax.calls.each do |call|
        handler_line = call.definition_row || next
        next unless DECORATORS.includes?(call.callee)
        handler = syntax.function_rows[handler_line]? || next
        line_index = call.row
        path_arg = call.argument(0, "path")
        route_paths = path_arg.try(&.strings) || [path_arg.try(&.literal).to_s]
        websocket_route = call.name.starts_with?("websocket")
        methods = if call.name == "route"
                    declared_methods(call)
                  else
                    [websocket_route ? "GET" : call.name.upcase]
                  end
        prefixes = litestar_prefixes(path, handler.name)
        if (scope = handler.scope) && (controller = controllers[scope]?)
          name, own = controller
          prefixes = litestar_prefixes(path, name).map { |prefix| "#{prefix}#{own}" }
        end
        handler_body = lines[handler_line..handler.end_row].join('\n')
        handler_callees = build_callees_from(handler_body, handler_line, path, definition_base_path: definition_base_path, source: source)

        prefixes.flat_map { |prefix| route_paths.map { |route_path| "#{prefix}#{route_path}" } }.uniq!.each do |full_path|
          full_path = Noir::URLPath.normalize(full_path, collapse: true)
          # `{p:path}` stays: it spans `/`, so it is not `{p}`.
          full_path = Noir::URLPath.strip_type_converters(full_path)

          path_params = Noir::URLPath.params(full_path, Noir::URLPath::BRACE_CONVERTER, unique: true)
          handler_params = extract_handler_params(lines, handler_line, full_path, handler_body, source, path, definition_base_path)

          methods.uniq.each do |method|
            params = [] of Param
            path_params.each { |p| params << p }
            handler_params.each do |p|
              next if params.any? { |existing| existing.name == p.name && existing.param_type == p.param_type }
              params << p
            end

            details = Details.new(PathInfo.new(path, line_index + 1))
            endpoint = Endpoint.new(full_path, method, params, details)
            endpoint.protocol = "ws" if websocket_route
            handler_callees.each { |c| endpoint.push_callee(c) }
            result << endpoint
          end
        end
      end
    end

    private def declared_methods(call : Syntax::Call) : Array(::String)
      arg = call.args.find(&.keyword.==("http_method")) || return ["GET"]
      methods = (arg.elements || [arg.value]).compact_map do |entry|
        if entry.starts_with?("HttpMethod.")
          entry.lchop("HttpMethod.").upcase
        else
          Noir::EntryPointSyntax.quoted(entry).try(&.upcase)
        end
      end
      methods.empty? ? ["GET"] : methods
    end

    HANDLER_REF_RE = /\A[A-Za-z_]\w*(?:\.[A-Za-z_]\w*)*\z/

    # Record every `Router(...)` / `Litestar(...)` call of `path` as a node
    # `"file\0name"` (`"file\0@offset"` when unassigned), with an edge
    # {router, router path, entry} per `route_handlers` entry. An entry is
    # resolved to where it is declared: a local name, a name imported from
    # another module, `module.name`, or an inline `Router(...)`.
    private def collect_router_edges(path : ::String, base_path : ::String, source : ::String, syntax : Syntax,
                                     routers : Set(::String), edges : Array(Tuple(::String, ::String, ::String))) : Nil
      return unless source.includes?("Router") || source.includes?("Litestar")
      symbols = nil
      syntax.calls.each do |call|
        next unless call.name.in?("Router", "Litestar")
        next if call.parent.try { |parent| syntax.calls[parent].name.in?("Router", "Litestar") }
        symbols ||= Noir::ImportGraph::Python.find_imported_symbols(base_path, path, source)
        node = "#{path}\0#{call.binding || "@#{call.start_byte}"}"
        record_router_node(path, node, call, symbols, routers, edges)
      end
    end

    private def record_router_node(path : ::String, node : ::String, call : Syntax::Call,
                                   symbols : Hash(::String, Tuple(::String, ::String)),
                                   routers : Set(::String), edges : Array(Tuple(::String, ::String, ::String))) : Nil
      routers << node
      app = call.name == "Litestar"
      router_path = app ? "" : call.argument(0, "path").try(&.literal).to_s
      handlers = call.argument(app ? 0 : 1, "route_handlers").try(&.elements) || return
      handlers.each_with_index do |entry, index|
        if entry.includes?('(')
          calls = Syntax.parse(entry).calls
          nested = calls.first? || next
          # asgi(path="/v1", is_mount=True)(subapp) wraps a child app.
          # The inner call must be the callee, not a wrapper's argument.
          if (factory = calls[1]?) && factory.name == "asgi" && factory.start_byte == nested.start_byte &&
             factory.keyword("is_mount") == "True" && nested.args.size == 1
            mount = factory.argument(0, "path").try(&.literal) || next
            target = litestar_handler_node(path, nested.args.first.value, symbols) || next
            edges << {node, "#{router_path}#{mount}", target}
            next
          end
          next unless nested.name == "Router"
          child = "#{node}/#{index}"
          record_router_node(path, child, nested, symbols, routers, edges)
        else
          child = litestar_handler_node(path, entry, symbols) || next
        end
        edges << {node, router_path, child}
      end
    end

    private def litestar_handler_node(path : ::String, entry : ::String,
                                      symbols : Hash(::String, Tuple(::String, ::String))) : ::String?
      return unless entry.matches?(HANDLER_REF_RE)
      if dot = entry.rindex('.')
        target = symbols[entry[0, dot]]? || return
        return target[1].empty? ? "#{target[0]}\0#{entry[(dot + 1)..]}" : nil
      end
      if (target = symbols[entry]?) && !target[1].empty?
        "#{target[0]}\0#{target[1]}"
      else
        "#{path}\0#{entry}"
      end
    end

    # Full prefixes a handler or controller named `name` in `path` is
    # served under, through every router that lists it.
    private def litestar_prefixes(path : ::String, name : ::String) : Array(::String)
      @handler_prefixes["#{path}\0#{name}"]? || [""]
    end

    private def collect_controller_prefixes(syntax : Syntax) : Hash(Int32, Tuple(::String, ::String))
      controllers = {} of Int32 => Tuple(::String, ::String)
      syntax.classes.each do |klass|
        next unless klass.bases.any?(&.includes?("Controller"))
        prefix = syntax.assignments.find { |item| item.scope == klass.row && item.name == "path" }.try(&.literal)
        if !prefix && klass.bases.any?(&.includes?('='))
          prefix = Syntax.parse("controller(#{klass.bases.join(", ")})").calls.first?.try(&.argument(0, "path")).try(&.literal)
        end
        controllers[klass.row] = {klass.name, prefix.to_s}
      end
      controllers
    end

    private def collect_dependency_keys(path : ::String, syntax : Syntax) : Nil
      keys = Set(::String).new
      syntax.pairs.each do |pair|
        next unless pair.value.includes?("Provide")
        keys << pair.key if Syntax.parse(pair.value).calls.first?.try(&.name) == "Provide"
      end
      syntax.calls.each do |call|
        next unless call.binding == "dependencies" || call.name.includes?("dependencies")
        call.args.find(&.keyword.==("key")).try(&.literal).try { |key| keys << key }
      end
      return if keys.empty?
      @dependency_keys[path] = keys
      @app_dependency_keys.concat(keys) if syntax.calls.any?(&.name.==("Litestar"))
    end

    private def dependency_key?(path : ::String, name : ::String) : Bool
      @app_dependency_keys.includes?(name) || !!@dependency_keys[path]?.try(&.includes?(name))
    end

    # Litestar's `data` argument is the request body: its type's fields are
    # the params. Nil when the type is not a class found in this file or
    # one it imports.
    private def litestar_data_params(type_hint : ::String, default : ::String, source : ::String, path : ::String,
                                     base_path : ::String) : Array(Param)?
      location = type_hint.matches?(FORM_ENCODING_RE) || default.matches?(FORM_ENCODING_RE) ? "form" : "json"
      hint = type_hint.includes?("Annotated[") ? type_hint.split("Annotated[", 2)[1].split(',', 2)[0] : type_hint
      model = hint.match(BODY_MODEL_RE).try(&.[1]) || return
      fields = if source.includes?("class #{model}")
                 model_field_names(path, source, model)
               elsif imported = find_imported_modules(base_path, path, source)[model]?
                 model_field_names(imported[0], read_file_content(imported[0]), model)
               end
      fields.try(&.map { |name| Param.new(name, "", location) })
    end

    # Annotated class-body attributes of `class model` in `file`. Nil, so
    # the caller keeps a plain `data` param, when the class is not found,
    # declares no field of its own, or has a base that may add fields.
    private def model_field_names(file : ::String, source : ::String, model : ::String) : Array(::String)?
      key = {file, model}
      @model_fields_mutex.synchronize { return @model_fields[key] if @model_fields.has_key?(key) }
      fields = read_model_field_names(source, model)
      @model_fields_mutex.synchronize { @model_fields[key] = fields }
      fields
    end

    private def read_model_field_names(source : ::String, model : ::String) : Array(::String)?
      syntax = Syntax.parse(source)
      klass = syntax.classes.find(&.name.==(model)) || return
      return unless klass.bases.all? { |base| MODEL_ROOT_BASES.includes?(base) }
      names = syntax.fields.compact_map do |field|
        field.name if field.scope == klass.row && !field.type.starts_with?("ClassVar")
      end
      names.empty? ? nil : names
    end

    private def extract_handler_params(lines : Array(::String), def_line_index : Int32, route_path : ::String, codeblock : ::String?,
                                       source : ::String = "", path : ::String = "", base_path : ::String = "") : Array(Param)
      params = [] of Param

      function_def = parse_function_def(lines, def_line_index)
      if function_def
        path_param_names = Noir::URLPath.names(route_path, Noir::URLPath::BRACE_CONVERTER).to_set

        function_def.params.each do |fp|
          name = fp.name.strip
          next if name.empty? || name == "self" || name == "cls" || name == "*" || name == "request"
          next if name.starts_with?("*")
          next if path_param_names.includes?(name)
          next if litestar_dependency_param?(fp) || dependency_key?(path, name)

          type_hint = fp.type.strip
          if name == "data" && (body = litestar_data_params(type_hint, fp.default, source, path, base_path))
            body.each { |param| add_unique(params, param) }
            next
          end
          markers = Syntax.parse("#{type_hint}\n#{fp.default}").calls
          if marker = markers.find(&.name.==("Parameter"))
            if location = marker.args.find { |arg| arg.keyword.in?("header", "cookie", "query") && arg.literal }
              add_unique(params, Param.new(location.literal.to_s, "", location.keyword.to_s))
              next
            end
          end
          if marker = markers.find { |call| PARAMETER_MARKERS.has_key?(call.name) }
            # The wire name is independent of the Python argument name.
            wire_name = marker.args.find(&.keyword.==("name")).try(&.literal) || name
            add_unique(params, Param.new(wire_name, "", PARAMETER_MARKERS[marker.name]))
            next
          end
          param_type = classify_param(type_hint)
          next if param_type.nil?
          marker = markers.find(&.name.in?("Header", "Cookie"))
          param_name = marker.try(&.args.first?).try(&.literal) || name
          add_unique(params, Param.new(param_name, "", param_type))
        end
      end

      if codeblock
        Noir::PythonRequestFields.extract(codeblock, "request", REQUEST_ATTRS).each do |name, type|
          add_unique(params, Param.new(name, "", type))
        end
      end

      params
    end

    # Map a Litestar parameter type annotation to a noir param type.
    # Returns nil for types that don't warrant a param (Request, State, etc.).
    private def classify_param(type_hint : ::String) : ::String?
      return "query" if type_hint.empty?

      stripped = type_hint
      stripped = stripped.split("Annotated[", 2)[-1].split(",", 2)[-1] if stripped.includes?("Annotated[")

      return if stripped.matches?(/\b(Request|State|Dependency|Provide|WebSocket|WebsocketListener)\b/)
      return "cookie" if stripped.includes?("Cookie")
      return "header" if stripped.includes?("Header")
      return "form" if stripped.includes?("UploadFile") || stripped.includes?("File(")
      return "json" if stripped.includes?("Body")
      return "query" if stripped.includes?("Parameter") || stripped.includes?("Query")

      PRIMITIVE_TYPE_PATTERNS.each do |t_re|
        return "query" if stripped.matches?(t_re)
      end

      # Pydantic/msgspec/dataclass models are treated as request body
      return "json" if stripped.match(/^[A-Z][A-Za-z0-9_]*/)

      nil
    end

    private def litestar_dependency_param?(param : FunctionParameter) : Bool
      litestar_dependency_expression?(param.default) ||
        litestar_dependency_expression?(param.type)
    end

    private def litestar_dependency_expression?(expression : ::String) : Bool
      expression.includes?("Dependency(") || expression.includes?("Provide(")
    end

    private def add_unique(params : Array(Param), param : Param)
      return if params.any? { |p| p.name == param.name && p.param_type == param.param_type }
      params << param
    end
  end
end
