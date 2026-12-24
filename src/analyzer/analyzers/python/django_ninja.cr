require "../../engines/python_engine"
require "../../../miniparsers/python_registration_extractor"
require "./python_helper"

module Analyzer::Python
  # Django Ninja is a FastAPI-inspired REST framework that plugs into
  # Django's URL system. Operations are declared with decorators on a
  # `NinjaAPI()` (or `Router()`) instance — `@api.get("/items")` — and
  # the whole API is mounted through Django's URLconf:
  #
  #   # api.py
  #   from ninja import NinjaAPI, Router
  #   api = NinjaAPI()
  #
  #   @api.get("/add")
  #   def add(request, a: int, b: int): ...
  #
  #   router = Router()
  #   @router.get("/{event_id}")
  #   def event(request, event_id: int): ...
  #   api.add_router("/events/", router)
  #
  #   # urls.py
  #   urlpatterns = [path("api/", api.urls)]
  #
  # The full URL is `mount_prefix + router_prefix + operation_path`, so
  # the analyzer works in phases: collect `NinjaAPI`/`Router` instances
  # and their operations, resolve each API's mount prefix from the
  # URLconf, resolve router prefixes from `add_router(...)`, then emit
  # one endpoint per (instance, prefix) reachable from an API root.
  class DjangoNinja < PythonEngine
    analyzer_for "python_django_ninja"

    # django-ninja path parameters use Django's converter syntax, where
    # the converter (when present) comes BEFORE the name: `{item_id}` or
    # `{int:item_id}`. This is the reverse of FastAPI's `{item_id:int}`,
    # so the capture takes the token AFTER an optional `converter:`.

    # Verbs exposed as `@api.<verb>(...)` decorators. `api_operation`
    # (an explicit method list) is handled separately.
    HTTP_DECORATOR_METHODS  = %w[get post put patch delete head options]
    NINJA_SOURCE_MARKERS_RE = Regex.union("NinjaAPI", "Router")

    # Scalar annotations that, absent an explicit marker (`Query(...)`,
    # `Body(...)`, ...), map a handler parameter to a query parameter.
    SCALAR_TYPES = %w[str int float bool bytes date datetime time UUID uuid EmailStr Decimal]

    KIND_API    = 0
    KIND_ROUTER = 1

    @import_cache = Hash(::String, Hash(::String, Tuple(::String, Int32))).new

    def analyze
      instances = Hash(::String, NinjaInstance).new

      python_files = python_source_files

      # Phase 1 — collect NinjaAPI/Router instances, their operations and
      # `add_router(...)` edges.
      python_files.each do |path|
        begin
          source = read_file_content(path)
        rescue
          next
        end
        next unless content_matches?(source, NINJA_SOURCE_MARKERS_RE)
        collect_instances(path, source, instances)
      end

      return result if instances.empty?

      # Phase 2 — resolve each API's mount prefix from the Django URLconf.
      resolve_mount_prefixes(python_files, instances)

      # Phase 3 — resolve `add_router(...)` targets to concrete instances.
      resolve_router_edges(instances)

      # Phase 4 — walk the include graph from every API root and emit.
      emit_endpoints(instances)

      Fiber.yield
      result
    end

    private def instance_key(path : ::String, var : ::String) : ::String
      "#{path}\u{0}#{var}"
    end

    private def import_modules_for(base : ::String, path : ::String, source : ::String? = nil) : Hash(::String, Tuple(::String, Int32))
      @import_cache[path] ||= find_imported_modules(base, path, source)
    end

    private def collect_instances(path : ::String, source : ::String, instances : Hash(::String, NinjaInstance)) : Nil
      lines = source.split("\n")
      syntax = Noir::PythonSourceIndex.parse(source)
      base = python_base_path_for(path)
      local_vars = Noir::PythonRegistrationExtractor.instances(syntax, %w[NinjaAPI Router], "ninja")
      return if local_vars.empty?
      import_modules = import_modules_for(base, path, source)
      local_vars.each do |instance|
        key = instance_key(path, instance.name)
        kind = instance.constructor == "NinjaAPI" ? KIND_API : KIND_ROUTER
        instances[key] ||= NinjaInstance.new(kind, path, instance.name, base)
      end

      syntax.calls.each do |call|
        instance = instances[instance_key(path, call.receiver)]? || next
        if call.name == "add_router"
          prefix = call.argument(0, "prefix").try(&.literal) || next
          router = call.argument(1, "router") || next
          target = router.literal || router.reference || next
          instance.edges << RouterEdge.new(prefix, target, !router.literal.nil?, path, base)
          next
        end
        def_line = call.definition_row || next
        function = syntax.function_rows[def_line]? || next
        if call.name == "api_operation"
          verbs = call.argument(0, "methods") || next
          methods = verbs.strings.try(&.map(&.upcase).uniq!) || [verbs.literal.try(&.upcase)].compact
          op_path = call.argument(1, "path").try(&.literal)
        elsif HTTP_DECORATOR_METHODS.includes?(call.name)
          methods = [call.name.upcase]
          op_path = call.argument(0, "path").try(&.literal)
        else
          next
        end
        next unless op_path
        methods = ["GET"] if methods.empty?
        params = extract_handler_params(lines, def_line, op_path, source, base, import_modules)
        callees = build_callees_from(function.body, function.body_row, path, definition_base_path: base, source: source)
        instance.operations << Operation.new(methods, op_path, call.row + 1, params, callees, path)
      end
    end

    private def extract_handler_params(lines : Array(::String),
                                       def_line : Int32,
                                       op_path : ::String,
                                       source : ::String,
                                       base : ::String,
                                       import_modules : Hash(::String, Tuple(::String, Int32))) : Array(Param)
      params = [] of Param
      path_param_names = Noir::URLPath.names(op_path, Noir::URLPath::BRACE_CONVERTER_FIRST).uniq!

      function_definition = parse_function_def(lines, def_line)
      return params unless function_definition

      function_definition.params.each_with_index do |param, position|
        # The first positional argument is always the Django request.
        next if position == 0
        next if param.name.in?(%w[self cls request])
        next if param.name == "*" || param.name.empty?
        # Path params are added later from the fully-resolved URL.
        next if path_param_names.includes?(param.name)

        # `filters: Query[Filters]` / `filters: Filters = Query(...)` take a
        # whole schema from that location, so report the schema's fields.
        if marker_schema = ninja_marker_schema(param)
          location, schema_type = marker_schema
          if schema_params = resolve_schema_params(schema_type, source, base, import_modules, location)
            # Path fields are already read off the URL.
            params.concat(schema_params) unless location == "path"
            next
          end
        end

        if param_type = infer_ninja_param_type(param)
          default_value = return_literal_value(param.default)
          params << Param.new(ninja_wire_name(param), default_value, param_type)
          next
        end

        # No explicit marker and not a known scalar — most likely a
        # `ninja.Schema` body. Expand its fields; fall back to a query
        # param when the class can't be resolved.
        if schema_params = resolve_schema_params(strip_type_wrappers(param.type), source, base, import_modules, "json")
          params.concat(schema_params) unless schema_params.empty?
          next unless schema_params.empty?
        end

        params << Param.new(param.name, return_literal_value(param.default), "query")
      end

      dedupe_params(params)
    end

    # django-ninja builds its parameter name as `Header(alias=...) or
    # <identifier>` (`ninja/signature/details.py`), so an alias replaces the
    # identifier outright — `renamed: str = Header(None, alias="X-Custom")`
    # is only ever populated from an `X-Custom` header, never from
    # `renamed`. Unlike FastAPI there is no underscore-to-hyphen rule here:
    # the lookup goes through Django's `HttpHeaders`, which resolves
    # `x_token` and `x-token` to the same header, so the identifier stays as
    # written when no alias is given.
    NINJA_PARAM_CLASS_RE = /\b(?:Header|Query|Cookie|Path|Body|Form|File)\s*\(/

    # A `ninja.Schema` is a Pydantic model, so a body field renames the same
    # way a FastAPI one does.
    NINJA_FIELD_CALL_RE = /\bField\s*\(/

    private def ninja_wire_name(param : FunctionParameter) : ::String
      {param.default, param.type}.each do |declaration|
        next unless declaration.matches?(NINJA_PARAM_CLASS_RE)
        if explicit = Helper.declared_alias(declaration)
          return explicit
        end
      end
      param.name
    end

    private def infer_ninja_param_type(param : FunctionParameter) : ::String?
      data = "#{param.default} #{param.type}"
      return "cookie" if data.includes?("Cookie(")
      return "header" if data.includes?("Header(")
      return "form" if data.includes?("Form(") || data.includes?("File(") || data.includes?("UploadedFile")
      return "form" if data.includes?("Body(")
      return "query" if data.includes?("Query(")
      return "path" if data.includes?("Path(")

      type = strip_type_wrappers(param.type)
      return "query" if type.empty?
      return "query" if SCALAR_TYPES.includes?(type)
      return "query" if type.starts_with?("List[") || type.starts_with?("list[")
      nil
    end

    NINJA_MARKER_LOCATIONS = {
      "Query" => "query", "Form" => "form", "File" => "form", "Body" => "json",
      "Header" => "header", "Cookie" => "cookie", "Path" => "path",
    }

    private def ninja_marker_schema(param : FunctionParameter) : Tuple(::String, ::String)?
      if m = param.type.strip.match(/^(\w+)\[\s*([A-Za-z_][\w.]*)\s*\]$/)
        location = NINJA_MARKER_LOCATIONS[m[1]]?
        return {location, m[2].split(".").last} if location
      end
      if m = param.default.strip.match(/^(\w+)\s*\(/)
        location = NINJA_MARKER_LOCATIONS[m[1]]?
        type = strip_type_wrappers(param.type)
        return {location, type} if location && !type.empty? && !SCALAR_TYPES.includes?(type)
      end
      nil
    end

    private def strip_type_wrappers(type : ::String) : ::String
      core = type.strip
      if core.includes?("Annotated[")
        core = core.split("Annotated[", 2)[-1].split(",", 2)[0]
      end
      if core.includes?("Optional[")
        core = core.split("Optional[", 2)[-1]
      end
      if core.includes?("Union[")
        core = core.split("Union[", 2)[-1].split(",", 2)[0]
      end
      core.gsub(/[\[\]]/, "").strip
    end

    private def resolve_schema_params(type : ::String,
                                      source : ::String,
                                      base : ::String,
                                      import_modules : Hash(::String, Tuple(::String, Int32)),
                                      location : ::String) : Array(Param)?
      return unless type.matches?(/^[A-Za-z_][A-Za-z0-9_]*$/)

      if import_modules.has_key?(type)
        module_path = import_modules[type].first
        return if module_path.empty?
        begin
          schema_source = read_file_content(module_path)
        rescue
          return
        end
        return find_schema_params(schema_source, type, location)
      end

      find_schema_params(source, type, location)
    end

    private def find_schema_params(source : ::String, class_name : ::String, location : ::String) : Array(Param)?
      class_codeblock = parse_code_block(source, /\s*class\s+#{Regex.escape(class_name)}\s*[\(:]/)
      return if class_codeblock.nil?

      params = [] of Param
      class_codeblock.split("\n").each_with_index do |line, index|
        next if index == 0 # class header
        stripped = line.strip
        next if stripped.empty? || stripped.starts_with?("#")
        # Stop expanding at a method/inner-class boundary; keep scanning
        # past decorators (django-ninja schemas rarely carry them).
        next if stripped.starts_with?("@")
        break if stripped.starts_with?("def ") || stripped.starts_with?("async def ") || stripped.starts_with?("class ")

        field_match = stripped.match(/^([A-Za-z_][A-Za-z0-9_]*)\s*:\s*(.+)$/)
        next unless field_match

        field_name = field_match[1]
        remainder = field_match[2]
        default = ""
        if assignment = remainder.split("=", 2)
          default = assignment[1].strip if assignment.size == 2
        end

        wire_name = default.matches?(NINJA_FIELD_CALL_RE) ? (Helper.declared_alias(default) || field_name) : field_name
        params << Param.new(wire_name, return_literal_value(default), location)
      end

      params.empty? ? nil : params
    end

    private def resolve_mount_prefixes(python_files : Array(::String), instances : Hash(::String, NinjaInstance)) : Nil
      python_files.each do |path|
        begin
          source = read_file_content(path)
        rescue
          next
        end
        next unless source.includes?(".urls")

        base = python_base_path_for(path)
        Noir::PythonRegistrationExtractor.django_mappings(source, source).each do |mapping|
          call = mapping.call
          prefix = call.argument(0, "route").try(&.literal) || call.argument(0, "regex").try(&.literal) || next
          view = call.argument(1, "view") || next
          target = view.literal || view.reference || next
          next unless target.ends_with?(".urls")
          var = target.rchop(".urls")
          key = view.literal ? resolve_dotted_target(var, instances) : resolve_urls_target(var, path, base, source, instances)
          instances[key].mount_prefixes << normalize_mount_prefix(prefix) if key
        end
      end
    end

    private def resolve_urls_target(var : ::String,
                                    path : ::String,
                                    base : ::String,
                                    source : ::String,
                                    instances : Hash(::String, NinjaInstance)) : ::String?
      local = instance_key(path, var)
      return local if instances.has_key?(local)

      import_modules = import_modules_for(base, path, source)
      if import_modules.has_key?(var)
        module_path = import_modules[var].first
        unless module_path.empty?
          key = instance_key(module_path, var)
          return key if instances.has_key?(key)
          # Aliased import (`from x import api as core_api`) — fall back
          # to any API instance declared in the imported module.
          if fallback = instances.find { |_, inst| inst.path == module_path && inst.kind == KIND_API }
            return fallback[0]
          end
        end
      end
      nil
    end

    private def resolve_dotted_target(dotted : ::String, instances : Hash(::String, NinjaInstance)) : ::String?
      parts = dotted.split(".")
      return if parts.size < 2
      var = parts[-1]
      module_suffix = "#{parts[0..-2].join("/")}.py"

      match = instances.find do |_, inst|
        inst.var == var && (inst.path.ends_with?("/#{module_suffix}") || inst.path == module_suffix)
      end
      match.try(&.[0])
    end

    private def resolve_router_edges(instances : Hash(::String, NinjaInstance)) : Nil
      instances.each_value do |inst|
        inst.edges.each do |edge|
          edge.child_key = resolve_router_target(edge, instances)
        end
      end
    end

    private def resolve_router_target(edge : RouterEdge, instances : Hash(::String, NinjaInstance)) : ::String?
      if edge.dotted?
        return resolve_dotted_target(edge.target, instances)
      end

      # `add_router("/e", pkg.router)` — an attribute reference on an
      # imported module (`from app import events; events.router`). Resolve
      # the module to a file and look up the attribute there.
      if edge.target.includes?(".")
        return resolve_attr_router_target(edge, instances)
      end

      local = instance_key(edge.source_file, edge.target)
      return local if instances.has_key?(local)

      import_modules = import_modules_for(edge.base, edge.source_file)
      if import_modules.has_key?(edge.target)
        module_path = import_modules[edge.target].first
        unless module_path.empty?
          key = instance_key(module_path, edge.target)
          return key if instances.has_key?(key)
          if fallback = instances.find { |_, inst| inst.path == module_path && inst.kind == KIND_ROUTER }
            return fallback[0]
          end
        end
      end
      nil
    end

    private def resolve_attr_router_target(edge : RouterEdge, instances : Hash(::String, NinjaInstance)) : ::String?
      module_name, _, attr = edge.target.partition(".")
      # Only single-level `module.attr` is resolvable here; deeper chains
      # (`a.b.router`) fall through to the dotted-string resolver's shape.
      return if module_name.empty? || attr.empty? || attr.includes?(".")

      import_modules = import_modules_for(edge.base, edge.source_file)
      return unless import_modules.has_key?(module_name)
      module_path = import_modules[module_name].first
      return if module_path.empty?

      key = instance_key(module_path, attr)
      return key if instances.has_key?(key)

      if fallback = instances.find { |_, inst| inst.path == module_path && inst.kind == KIND_ROUTER }
        return fallback[0]
      end
      nil
    end

    private def emit_endpoints(instances : Hash(::String, NinjaInstance)) : Nil
      visited = Set(::String).new
      reached = Set(::String).new
      queue = Deque(Tuple(::String, ::String)).new

      instances.each do |key, inst|
        next unless inst.kind == KIND_API
        prefixes = inst.mount_prefixes.empty? ? [""] : inst.mount_prefixes.to_a
        prefixes.each { |prefix| queue << {key, prefix} }
      end

      until queue.empty?
        key, prefix = queue.shift
        visit_id = "#{key}\u{0}#{prefix}"
        next unless visited.add?(visit_id)

        inst = instances[key]?
        next unless inst
        reached << key

        emit_instance(inst, prefix)

        inst.edges.each do |edge|
          child = edge.child_key
          next unless child
          child_prefix = combine_router_prefixes(prefix, Noir::URLPath.normalize(edge.prefix.strip, empty: ""))
          queue << {child, child_prefix}
        end
      end

      # Routers never mounted under any API — emit their operations at
      # their bare paths so the endpoints aren't lost entirely.
      instances.each do |orphan_key, orphan_inst|
        next unless orphan_inst.kind == KIND_ROUTER
        next if reached.includes?(orphan_key)
        next if orphan_inst.operations.empty?
        emit_instance(orphan_inst, "")
      end
    end

    private def emit_instance(inst : NinjaInstance, prefix : ::String) : Nil
      inst.operations.each do |op|
        full_path = Noir::URLPath.normalize(combine_router_prefixes(prefix, op.path), Noir::URLPath::BRACE_CONVERTER_FIRST, collapse: true)
        path_param_names = Noir::URLPath.names(full_path, Noir::URLPath::BRACE_CONVERTER_FIRST).uniq!
        params = reconcile_params(op.params, path_param_names)

        op.methods.each do |method|
          details = Details.new(PathInfo.new(op.def_path, op.line))
          endpoint = Endpoint.new(full_path, method, params.map { |p| Param.new(p.name, p.value, p.param_type) }, details)
          op.callees.each { |callee| endpoint.push_callee(callee) }
          result << endpoint
        end
      end
    end

    # Reclassify any parameter whose name matches a resolved path
    # parameter (a prefix may add path params the operation decorator
    # didn't declare) and add path params with no matching handler arg.
    private def reconcile_params(op_params : Array(Param), path_param_names : Array(::String)) : Array(Param)
      params = op_params.map do |param|
        if path_param_names.includes?(param.name) && param.param_type != "path"
          Param.new(param.name, param.value, "path")
        else
          param
        end
      end

      path_param_names.each do |name|
        params << Param.new(name, "", "path") unless params.any? { |p| p.name == name }
      end

      dedupe_params(params)
    end

    # A mount can be declared with `re_path(r"^api/$", api.urls)`, whose
    # captured prefix carries Django regex anchors. Strip a leading `^`
    # and trailing `$` (mirroring django.cr's normalize_django_route) so
    # the mount doesn't leak regex syntax into the URL.
    private def normalize_mount_prefix(prefix : ::String) : ::String
      Noir::URLPath.normalize(prefix.gsub(/^\^/, "").gsub(/\$$/, "").strip, empty: "")
    end

    private def dedupe_params(params : Array(Param)) : Array(Param)
      deduped = [] of Param
      params.each do |param|
        next if deduped.any? { |existing| existing.name == param.name && existing.param_type == param.param_type }
        deduped << param
      end
      deduped
    end

    # A NinjaAPI / Router instance and everything discovered about it.
    class NinjaInstance
      property kind : Int32
      property path : ::String
      property var : ::String
      property base : ::String
      property operations : Array(Operation)
      property edges : Array(RouterEdge)
      property mount_prefixes : Set(::String)

      def initialize(@kind : Int32, @path : ::String, @var : ::String, @base : ::String)
        @operations = [] of Operation
        @edges = [] of RouterEdge
        @mount_prefixes = Set(::String).new
      end
    end

    # A single decorated operation (may serve several HTTP methods).
    class Operation
      property methods : Array(::String)
      property path : ::String
      property line : Int32
      property params : Array(Param)
      property callees : Array(Callee)
      property def_path : ::String

      def initialize(@methods : Array(::String),
                     @path : ::String,
                     @line : Int32,
                     @params : Array(Param),
                     @callees : Array(Callee),
                     @def_path : ::String)
      end
    end

    # An `<api>.add_router(prefix, target)` edge, resolved lazily.
    # `dotted` marks a `"news.api.router"` string target (versus a
    # router variable reference).
    class RouterEdge
      property prefix : ::String
      property target : ::String
      property? dotted : Bool
      property source_file : ::String
      property base : ::String
      property child_key : ::String?

      def initialize(@prefix : ::String,
                     @target : ::String,
                     @dotted : Bool,
                     @source_file : ::String,
                     @base : ::String)
        @child_key = nil
      end
    end
  end
end
