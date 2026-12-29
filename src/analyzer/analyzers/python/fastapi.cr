require "../../../miniparsers/python_callable_signature"
require "../../../miniparsers/python_route_expansion"
require "../../../miniparsers/python_registration_extractor"
require "../../engines/python_engine"
require "../../../utils/top_level_split"
require "../../../miniparsers/python_route_extractor_ts"
require "./python_helper"
require "./asgi_request_inputs"
require "./fastapi_pagination"
require "./fastapi_dependency_factories"
require "../../../miniparsers/python_dependency_list"
require "../../../miniparsers/python_logging_dependency"
require "../../../miniparsers/python_declarations"
require "../../../miniparsers/python_factory_call"

module Analyzer::Python
  class FastAPI < PythonEngine
    include ASGIRequestInputs

    analyzer_for "python_fastapi"

    # Library subclasses of `fastapi.APIRouter`, constructed like it.
    LIBRARY_ROUTER_CLASSES = %w[APIRouter VersionedAPIRouter InferringRouter]
    VAR_NAME_FULL_RE       = /^#{PYTHON_VAR_NAME_REGEX}$/
    HANDLER_CALL_RE        = /^(#{PYTHON_VAR_NAME_REGEX}(?:\.#{PYTHON_VAR_NAME_REGEX})?)\s*\(/
    HANDLER_REF_RE         = /^#{PYTHON_VAR_NAME_REGEX}(?:\.#{PYTHON_VAR_NAME_REGEX})?$/

    alias Registration = Noir::PythonSourceIndex::Call
    private alias HandlerSite = Noir::PythonRouteExpansion::HandlerSite
    private alias RegistrationGroup = Tuple(Router, Array(Registration), HandlerSite?)
    ROUTE_DECORATORS = %w[get post put patch delete head options trace query route api_route websocket]
    ROUTE_CALLS      = %w[add_api_route add_api_websocket_route]

    private alias PrefixSite = Registration | Noir::PythonSourceIndex::Assignment
    private alias LoopCalls = Hash(Tuple(Int32, Int32), Array(::String))

    @fastapi_import_cache = Hash(::String, Hash(::String, Tuple(::String, Int32))).new
    @fastapi_loop_calls = Hash(Tuple(::String, ::String), LoopCalls).new
    @fastapi_project_roots = [] of ::String

    @logging_dependencies = Hash(Tuple(::String, Int32, ::String), Bool).new

    @constructor_deps = Hash(Tuple(::String, ::String), Registration).new

    def analyze
      @constructor_deps.clear
      include_router_map = Hash(::String, Hash(::String, Router)).new
      fastapi_app_instances = [] of Tuple(::String, ::String)
      parameter_app_instances = [] of Tuple(::String, ::String)
      fixture_builders = [] of ::String
      module_level_routers = Set(Tuple(::String, ::String)).new

      begin
        # Resolve each production source to its owning scan base once. This
        # avoids rescanning files beneath overlapping base paths.
        python_files = python_source_files
        router_names = router_class_names(python_files)
        custom_router_names = router_names.reject(&.ends_with?("Router"))
        constructors = router_names + ["FastAPI"]
        each_python_source do |path, current_base_path|
          source = read_file_content(path)

          fixture_builders << path if source.includes?("@pytest.fixture") && (source.includes?("APIRouter") || Noir::PythonRouteExpansion.fixture_builder?(source))

          # This pass only discovers FastAPI app and APIRouter instances.
          # Resolving imports for every Python module is wasted work when
          # it cannot declare either one. Keep project-defined router
          # subclasses in the gate too: their names need not contain
          # "Router" (for example, `class UserAPI(APIRouter)`).
          custom_router_name_present = custom_router_names.any? { |name| source.includes?(name) }
          next unless source.includes?("FastAPI") || source.includes?("Router") || custom_router_name_present

          # Most modules need neither split lines nor resolved imports
          # until the emission pass, after project roots are known.
          codelines = nil.as(Array(::String)?)
          syntax = Noir::PythonSourceIndex.parse(source)
          # Keep project-defined application classes local to their module:
          # a class with the same name elsewhere may be unrelated.
          subclasses = local_app_classes(syntax)
          instances_in_file = Noir::PythonRegistrationExtractor.instances(syntax, constructors + subclasses, "fastapi", "FastAPI")
          local_definitions = Hash(::String, Hash(Int32, Router)).new
          instances_in_file.each do |instance|
            name = instance.name
            if (call = instance.call) && call.keyword("dependencies") && constructor_dependencies?(syntax, call, name)
              @constructor_deps[{path, name}] = call
            end
            routers = include_router_map[path] ||= Hash(::String, Router).new
            if instance.constructor == "FastAPI" || subclasses.includes?(instance.constructor)
              routers[name] ||= Router.new("")
              # Annotated parameters may register routes, but only constructed
              # apps anchor a project's import paths.
              instances = instance.parameter ? parameter_app_instances : fastapi_app_instances
              instances << {path, name} unless instances.includes?({path, name})
            else
              module_level_routers << {path, name} if instance.module_level
              prefix = instance.call.try(&.keyword("prefix"))
              definition = if prefix
                             imports = find_fastapi_imported_modules(current_base_path, path, source)
                             router_prefix(prefix, source, imports, instance.call)
                           else
                             Router.new("")
                           end
              if owner = instance.call.try(&.scope)
                (local_definitions[name] ||= Hash(Int32, Router).new)[owner] = definition
                next if module_level_routers.includes?({path, name})
              end
              routers[name] = definition
            end
          end

          if routers = include_router_map[path]?
            collect_router_choices(syntax, instances_in_file, routers, local_definitions)
            # Independent app builders often reuse the name "router".
            # Keep each local constructor and its registrations together.
            local_definitions.each do |name, definitions|
              next if definitions.size == 1 && !module_level_routers.includes?({path, name})
              definitions.each do |owner, definition|
                fn = syntax.function_rows[owner]? || next
                codelines ||= source.split("\n")
                lines = Noir::PythonFactoryCall.owned_ranges(codelines, fn.body_row...(fn.end_row + 1), name)
                routers[name].local_definitions[owner] = Router.new(definition.prefix, definition.guessed?, scope: lines)
              end
            end
          end

          # Where a function binds the name of a module-level router
          # again, its routes and includes belong to that local.
          include_router_map[path]?.try &.each do |name, registered|
            next unless module_level_routers.includes?({path, name}) && Noir::PythonFactoryCall.rebound_in_function?(source, name)
            codelines ||= source.split("\n")
            registered.module_scope = Noir::PythonFactoryCall.owned_ranges(codelines, 0...codelines.size, name)
          end
        end
      rescue e : Exception
        logger.debug e.message
      end

      fastapi_base_paths = fastapi_project_roots(fastapi_app_instances)
      @fastapi_project_roots = fastapi_base_paths
      @fastapi_import_cache.clear
      @fastapi_loop_calls.clear

      begin
        # Seed prefix configuration from every FastAPI app instance. A
        # router included more than once (two prefixes, or two parents)
        # collects one mounted prefix per inclusion path.
        prefix_visited = Set(::String).new
        # An app another app mounts is served only under the mount path,
        # so it is reached through that mount instead of seeded as a root —
        # unless the mount is a route-less wrapper in another file
        # (`wrapper = FastAPI(); wrapper.mount("/x", app)` in a dev script):
        # the real app is then likely served on its own too, so keep both.
        mounted_apps = Set(Tuple(::String, ::String)).new
        fastapi_app_instances.each do |app_file, app_instance|
          source = read_file_content(app_file)
          base = fastapi_base_path_for(app_file, fastapi_base_paths)
          import_modules = find_fastapi_imported_modules(base, app_file, source)
          loop_calls = bound_route_calls(app_file, base, source, import_modules)
          extract_app_mount_calls(source, app_instance, loop_calls).each do |args, registration|
            next unless mount = parse_app_mount(args, source, import_modules, registration)
            router_bindings(source, registration, mount[1]).each do |candidate, _|
              target = resolve_router_reference(app_file, source, import_modules, include_router_map, candidate)
              next unless target && target.key != {app_file, app_instance}
              next if target.key[0] != app_file && !declares_own_routes?(source, app_instance)
              mounted_apps << target.key
            end
          end
        end
        (fastapi_app_instances + (parameter_app_instances - fastapi_app_instances)).each do |app_file, app_instance|
          next if mounted_apps.includes?({app_file, app_instance})
          app_base_path = fastapi_base_path_for(app_file, fastapi_base_paths)
          configure_router_prefix(app_file, include_router_map, app_base_path, "", app_instance, prefix_visited)
        end
        seed_unmounted_router_roots(include_router_map, fastapi_base_paths,
          (fastapi_app_instances + parameter_app_instances).to_set, prefix_visited)

        emit_map = imported_instance_mounts(include_router_map, fastapi_base_paths)
        include_router_map.each do |path, router_map|
          (emit_map[path] ||= [] of Tuple(::String, Router)).concat(router_map.flat_map { |name, registered| registered.mounts.map { |router| {name, router} } })
        end

        # Match scoped mounts in the caller, then resolve the handler and
        # report the registration line in the module that actually adds it.
        batches = Hash(::String, Array(RegistrationGroup)).new
        resolver = Noir::PythonRouteExpansion::Resolver.new do |file, code, symbol|
          base = fastapi_base_path_for(file, fastapi_base_paths)
          route_definition(base, file, code, symbol)
        end
        # An app created by a dataclass default factory has no top-level
        # binding. Only consider source files admitted by the engine.
        fixture_builders.each { |file| emit_map[file] ||= [] of Tuple(::String, Router) }
        emit_map.each do |path, instance_mounts|
          source = read_file_content(path)
          linked = [] of Noir::PythonRouteExpansion::Linked
          syntax = Noir::PythonSourceIndex.parse(source)
          # Group only potential registrations. Grouping every nested call
          # copies unrelated records into per-receiver arrays.
          registrations = Hash(::String, Array(Registration)).new
          Noir::PythonRouteExpansion.registrations(source, syntax, path, resolver, linked).each do |call|
            next if call.branch.inactive?
            if call.definition_row
              next unless ROUTE_DECORATORS.includes?(call.name)
            else
              next unless ROUTE_CALLS.includes?(call.name) || call.name == "mount"
            end
            (registrations[call.receiver] ||= [] of Registration) << call
          end
          if source.includes?("@pytest.fixture")
            fixture_router_groups(syntax, registrations).each do |group|
              (batches[path] ||= [] of RegistrationGroup) << group
            end
          end
          instance_mounts << {"", Router.new("")} if linked.any?(&.call.receiver.empty?)
          instance_mounts.each do |name, router|
            if !name.empty? && (calls = registrations[name]?)
              local = router.unrestricted? ? calls : calls.select { |call| router.covers?(call.row) }
              (batches[path] ||= [] of RegistrationGroup) << {router, local, nil} unless local.empty?
            end
            linked.select { |item| item.call.receiver == name && router.covers?(item.site) }.group_by { |item| {item.path, item.handler} }.each do |(origin, handler_site), items|
              (batches[origin] ||= [] of RegistrationGroup) << {router, items.map(&.call), handler_site}
            end
          end
        rescue e : Exception
          logger.debug e.message
        end

        batches.each do |path, groups|
          source = read_file_content(path)
          import_base_path = fastapi_base_path_for(path, fastapi_base_paths)
          definition_base_path = python_base_path_for(path)
          import_modules = find_fastapi_imported_modules(import_base_path, path, source)
          codelines = source.split("\n")
          loop_calls = bound_route_calls(path, import_base_path, source, import_modules)
          pagination = source.includes?("fastapi_pagination") ? python_syntax(codelines) : nil
          groups.each do |router_class, registrations, handler_site|
            registrations.each do |registration|
              next if registration.branch.inactive?
              index = registration.row
              if def_line = registration.definition_row
                route_attr = registration.name
                next unless ROUTE_DECORATORS.includes?(route_attr)
                expression = path_expression(registration) || next
                http_route_path = resolve_string_expression(expression, source, import_modules) || next
                http_method_name = route_attr.downcase
                websocket_route = http_method_name == "websocket"
                if http_method_name.in?(%w[websocket route api_route])
                  http_method_name = "GET"
                elsif !HTTP_METHODS.includes?(http_method_name)
                  next
                end

                http_method_name = http_method_name.upcase

                # Path parameters come from the whole served path: a router
                # prefix's `{group_slug}` binds a handler or dependency
                # parameter of that name just like the route's own.
                full_path = Noir::URLPath.strip_type_converters(router_class.join(http_route_path))
                params = extract_fastapi_handler_params(codelines, def_line, full_path, source, import_modules, path, import_base_path)
                extra = class_view_params(codelines, registration, full_path, source, path, import_base_path)
                add_dependency_inputs(extra, router_class, registration, full_path, source, path, import_base_path, codelines)
                # A declared or validated input takes precedence over a
                # logging read, independent of dependency order.
                extra.each do |param|
                  next if param.logging_only?
                  params << param unless params.any? { |known| known.name == param.name && known.param_type == param.param_type }
                end

                # Honor `methods=[...]` on `@router.route(...)` /
                # `@router.api_route(...)` decorators by emitting
                # one endpoint per declared method. Without this
                # the decorator's method-list was discarded and a
                # single GET endpoint was produced for what may be
                # a multi-verb handler.
                if pagination
                  return_type = pagination.function_rows[def_line]?.try(&.return_type) || ""
                  add_pagination_params(params, registration, pagination, return_type)
                end
                extra.each do |param|
                  next unless param.logging_only?
                  params << param unless params.any? { |known| known.name == param.name && known.param_type == param.param_type }
                end
                declared_methods = registration.methods
                emit_methods = declared_methods.empty? ? [http_method_name] : declared_methods

                details = Details.new(PathInfo.new(path, index + 1))
                base_endpoint = Endpoint.new(full_path, emit_methods.first, params, details)
                base_endpoint = mark_router_resolution(base_endpoint, router_class, registration)
                base_endpoint.protocol = "ws" if websocket_route
                base_endpoint.handler = handler_at(codelines, def_line, path)

                # `parse_code_block(codelines[def_line..])` keeps the
                # def line, so body row 0 lives at file line `def_line`.
                if callees_needed? && (handler_codeblock = parse_code_block(codelines[def_line..]))
                  push_callees_from(
                    base_endpoint,
                    handler_codeblock,
                    def_line,
                    path,
                    definition_base_path: definition_base_path,
                    source: source
                  )
                end

                emit_methods.each do |method|
                  endpoint_to_add = if method == emit_methods.first
                                      base_endpoint
                                    else
                                      Endpoint.new(full_path, method, params, details).tap do |dup_ep|
                                        dup_ep.protocol = "ws" if websocket_route
                                        dup_ep.handler = base_endpoint.handler
                                        dup_ep.resolution = base_endpoint.resolution
                                        base_endpoint.callees.each { |c| dup_ep.push_callee(c) }
                                      end
                                    end
                  result << endpoint_to_add
                end
              end

              next unless ROUTE_CALLS.includes?(registration.name) || registration.name == "mount"
              bound_calls(registration, loop_calls).each do |call|
                expression = path_expression(call) || next
                prog_path = resolve_string_expression(expression, source, import_modules) || next
                if call.name == "mount"
                  next unless call.arguments.includes?("StaticFiles")
                  endpoint = Endpoint.new(static_route_path(router_class.join(prog_path)), "GET", Details.new(PathInfo.new(path, index + 1)))
                  result << mark_router_resolution(endpoint, router_class, registration)
                  next
                end
                endpoint_expr = call.argument(1, "endpoint").try(&.value)
                prog_websocket_route = call.name.includes?("websocket")
                prog_methods = call.methods
                prog_methods << "GET" if prog_methods.empty?
                prog_full = Noir::URLPath.strip_type_converters(router_class.join(prog_path))
                prog_details = Details.new(PathInfo.new(path, index + 1))
                prog_params = [] of Param
                prog_callees = [] of Callee
                prog_handler = nil.as(Handler?)
                if callees_needed? && endpoint_expr
                  if handler_callee = clean_programmatic_handler_callee(endpoint_expr)
                    prog_callees << Callee.new(handler_callee, path, index + 1)
                  end
                end
                # Factory closures often all have the same name. Use the
                # exact returned declaration before any name-based lookup.
                handler = handler_site ? {handler_site.path, ""} : resolve_programmatic_handler(endpoint_expr, path, codelines, import_modules)
                if handler
                  handler_path, handler_name = handler
                  handler_source = handler_path == path ? source : read_file_content(handler_path)
                  handler_lines = handler_path == path ? codelines : dependency_lines(handler_path, handler_source)
                  handler_imports = handler_path == path ? import_modules : find_fastapi_imported_modules(import_base_path, handler_path, handler_source)
                  if handler_def_line = handler_site.try(&.row) || find_function_def_line(handler_lines, handler_name)
                    prog_handler = handler_at(handler_lines, handler_def_line, handler_path)
                    prog_params = extract_fastapi_handler_params(handler_lines, handler_def_line, prog_full, handler_source, handler_imports, handler_path, import_base_path, factory: handler_site)
                    if callees_needed? && (handler_codeblock = parse_code_block(handler_lines[handler_def_line..]))
                      prog_callees.concat(build_callees_from(
                        handler_codeblock,
                        handler_def_line,
                        handler_path,
                        definition_base_path: definition_base_path,
                        source: handler_source
                      ))
                    end
                  end
                end
                inherited = [] of Param
                add_dependency_inputs(inherited, router_class, call, prog_full, source, path, import_base_path, codelines)
                inherited.sort_by! { |param| param.logging_only? ? 1 : 0 }
                inherited.each do |param|
                  prog_params << param unless prog_params.any? { |known| known.name == param.name && known.param_type == param.param_type }
                end
                add_pagination_params(prog_params, call, pagination, wrapped_model: handler_site.try(&.wrapped_model)) if pagination
                prog_methods.each do |m|
                  endpoint = Endpoint.new(prog_full, m, prog_params, prog_details)
                  endpoint = mark_router_resolution(endpoint, router_class, registration)
                  endpoint.protocol = "ws" if prog_websocket_route
                  endpoint.handler = prog_handler
                  prog_callees.each { |c| endpoint.push_callee(c) }
                  result << endpoint
                end
              end
            end
          end
        rescue e : Exception
          logger.debug e.message
        end
      end
      Fiber.yield

      result
    end

    # A fixture parameter shadows same-named routers in other tests.
    # Transfer only the registrations of a proven, local fixture consumer.
    private def fixture_router_groups(syntax, registrations) : Array(RegistrationGroup)
      groups = [] of RegistrationGroup
      syntax.functions.each do |provider|
        owner = provider.scope || next
        next unless syntax.class_rows.has_key?(owner)
        next unless syntax.decorators[provider.row]?.try(&.includes?("pytest.fixture"))
        next unless syntax.import_target("pytest.fixture", owner, provider.row) == "pytest.fixture"
        call = syntax.returned_call(provider.row) || next
        next unless syntax.import_target(call.callee, provider.row, call.row).in?("fastapi.APIRouter", "fastapi.routing.APIRouter")
        name = provider.name
        candidates = registrations[name]? || next
        prefix = call.args.find(&.keyword.==("prefix"))
        next if prefix && !prefix.literal
        methods = syntax.methods_by_scope[owner]
        next unless methods.count(&.name.==(name)) == 1
        methods.each do |consumer|
          next unless consumer.params.any?(&.name.==(name))
          next if syntax.assignments.any? { |a| a.scope == consumer.row && a.name == name }
          selected = candidates.select do |route|
            next false unless route.definition_row
            scope = route.scope
            scope == consumer.row || (scope && syntax.class_rows[scope]?.try(&.scope) == consumer.row)
          end
          next if selected.empty?
          candidates.reject! { |route| selected.includes?(route) }
          groups << {Router.new(prefix.try(&.literal) || "", registration_unknown: true), selected, nil}
        end
      end
      groups
    end

    private def route_definition(base, file, source, symbol) : Tuple(::String, ::String, ::String)?
      head, _, attr = symbol.partition('.')
      path, name = Noir::ImportGraph::Python.find_imported_symbols(base, file, source)[head]? || return
      unless attr.empty?
        return unless name.empty?
        name = attr
        if File.basename(path) == "__init__.py"
          path, name = Noir::ImportGraph::Python.find_imported_symbols(base, path, read_file_content(path))[name]? || {path, name}
        end
      end
      return if name.empty? || path.empty?
      {path, read_file_content(path), name}
    end

    # `{name, mounted router}` per file that decorates routes on an app or
    # router declared in another module (`from srv.application import app`),
    # served under the mounts of the instance it names.
    private def imported_instance_mounts(include_router_map : Hash(::String, Hash(::String, Router)),
                                         project_roots : Array(::String)) : Hash(::String, Array(Tuple(::String, Router)))
      uses = Hash(::String, Array(Tuple(::String, Router))).new
      python_source_files.each do |path|
        source = read_file_content(path)
        next unless source.includes?('@')
        local = include_router_map[path]?
        names = Set(::String).new
        Noir::PythonSourceIndex.parse(source).calls.each do |call|
          next unless call.definition_row && ROUTE_DECORATORS.includes?(call.name)
          names << call.receiver unless local.try(&.has_key?(call.receiver))
        end
        next if names.empty?
        import_modules = find_fastapi_imported_modules(fastapi_base_path_for(path, project_roots), path, source)
        names.each do |name|
          next unless (target = resolve_router_reference(path, source, import_modules, include_router_map, name)) && target.key[0] != path
          next unless router = include_router_map[target.key[0]]?.try(&.[target.key[1]]?)
          # A function-local router is not the module attribute imported
          # here, and the lines a mount covers are the defining file's.
          (uses[path] ||= [] of Tuple(::String, Router)).concat(router.mounts.reject(&.scope).map { |mounted| {name, Router.new(mounted.prefix, target.guessed || mounted.guessed?, mounted.registration_unknown?)} })
        end
      end
      uses
    end

    # FastAPI also exposes its own router. A switch between that router
    # and a new, separately included APIRouter can serve two paths.
    private def collect_router_choices(syntax : Noir::PythonSourceIndex,
                                       instances : Array(Noir::PythonRegistrationExtractor::Instance),
                                       routers : Hash(::String, Router), local_definitions) : Nil
      syntax.assignments.each do |binding|
        choices = binding.choices || next
        next if binding.conditional || !binding.name.matches?(VAR_NAME_FULL_RE)
        next unless choices.includes?("APIRouter()")
        direct = choices.find(&.ends_with?(".router")) || next
        app = direct.rchop(".router")
        next unless instances.any? { |item| item.name == app && item.constructor == "FastAPI" && item.call.try(&.scope) == binding.scope }
        next unless syntax.assignments.count { |item| item.name == binding.name && item.scope == binding.scope } == 1
        definition = Router.new("")
        if owner = binding.scope
          (local_definitions[binding.name] ||= Hash(Int32, Router).new)[owner] = definition
        end
        routers[binding.name] ||= definition
        routers[app].router_choices << {binding.name, binding.scope}
      end
    end

    private def local_app_classes(syntax : Noir::PythonSourceIndex) : Array(::String)
      bases = Set(::String).new
      syntax.imports.each do |item|
        next if item.scope
        case item.target
        when "fastapi.FastAPI", "fastapi.applications.FastAPI"
          bases << item.name
        when "fastapi"
          bases << "#{item.name}.FastAPI"
        end
      end
      names = [] of ::String
      syntax.classes.each do |klass|
        next if klass.scope || !klass.bases.any? { |base| bases.includes?(base) }
        bases << klass.name
        names << klass.name
      end
      names
    end

    # `APIRouter` and every project class deriving from it, directly or
    # through another project router class (`class UserAPIRouter(APIRouter)`
    # that only pins `dependencies=`). Their instances take `prefix=` and
    # serve routes exactly like an APIRouter.
    private def router_class_names(files : Array(::String)) : Array(::String)
      bases = Hash(::String, Array(::String)).new
      files.each do |path|
        source = read_file_content(path)
        next unless source.includes?("Router")
        Noir::PythonSourceIndex.parse(source).classes.each do |klass|
          bases[klass.name] = klass.bases.map(&.split(".").last) unless klass.scope
        end
      end
      names = LIBRARY_ROUTER_CLASSES.dup
      loop do
        added = bases.keys.select { |name| !names.includes?(name) && bases[name].any? { |b| names.includes?(b) } }
        break if added.empty?
        names.concat(added)
      end
      names
    end

    private def find_fastapi_imported_modules(app_base_path : ::String,
                                              file_path : ::String,
                                              source : ::String? = nil) : Hash(::String, Tuple(::String, Int32))
      cache_key = "#{app_base_path}\u{0}#{file_path}"
      if cached = @fastapi_import_cache[cache_key]?
        return cached
      end

      import_modules = find_imported_modules(app_base_path, file_path, source)
      local_base_path = File.dirname(file_path)
      unless local_base_path == app_base_path
        local_import_modules = find_imported_modules(local_base_path, file_path, source)
        local_import_modules.each do |name, import_info|
          import_modules[name] = import_info unless import_modules.has_key?(name)
        end
      end

      # Every FastAPI project root that contains the file acts like another
      # `sys.path` entry: a dead `FastAPI()` file at a shallower path must
      # not hide the real app's `from app.routers import ...`.
      @fastapi_project_roots.each do |root|
        next if root == app_base_path || root == local_base_path
        next unless Noir::PathScope.under_root?(file_path, root)
        find_imported_modules(root, file_path, source).each do |name, import_info|
          existing = import_modules[name]?
          if import_info[0].empty?
            import_modules[name] ||= import_info
          else
            import_modules[name] = import_info if existing.nil? || existing[0].empty?
          end
        end
      end

      # A top-level package that lives under another directory of the
      # checkout (`src/acme/` with `src` on PYTHONPATH, a path-dependency
      # beside the app) is another `sys.path` entry too: names the roots
      # above could not place are looked up there.
      package_root_imports(file_path, source || read_file_content(file_path), app_base_path).each do |name, import_info|
        existing = import_modules[name]?
        import_modules[name] = import_info if existing.nil? || existing[0].empty?
      end

      # The module resolver leaves a name bound to a package — `from .
      # import auth` (auth/), or `from app.routes import router` defined in
      # routes/__init__.py — with an empty path, which cut every prefix
      # chain that runs through a package `__init__.py`. Fill those from
      # the symbol resolver, following explicit package re-exports.
      # Try the app, local and registered project roots just like the module
      # lookup above; nested files may need the app's root for absolute imports.
      ([app_base_path, local_base_path] + @fastapi_project_roots).uniq.each do |root|
        break unless import_modules.any? { |_, info| info[0].empty? }
        Noir::ImportGraph::Python.find_imported_symbols(root, file_path, source).each do |name, symbol|
          existing = import_modules[name]?
          next unless existing && existing[0].empty?
          import_modules[name] = {symbol[0], existing[1]}
        end
      end

      @fastapi_import_cache[cache_key] = import_modules
      import_modules
    end

    @package_roots : Hash(::String, Array(::String))?
    @package_root_imports = Hash(::String, Hash(::String, Tuple(::String, Int32))).new

    # `name` as `path` imports it: from the app's own roots, else from
    # another package root in the checkout.
    private def fastapi_import(name : ::String, path : ::String, source : ::String,
                               base_path : ::String) : Tuple(::String, Int32)?
      info = find_fastapi_imported_modules(base_path, path, source)[name]?
      return info if info && !info[0].empty?
      package_root_imports(path, source, base_path)[name]?
    end

    # Imports of `path` resolved against a top-level package elsewhere in
    # the same scan base, as another `sys.path` entry would: a
    # path-dependency `shared/shared/` beside the app, or `core/` next to
    # `routers/` in a service run from its source dir. Each root only
    # answers for the package it was picked for. A root containing the
    # file wins (deepest first); a package several unrelated roots hold is
    # ambiguous and left alone.
    # A vendored copy of a dependency can be treated as the import target even without a project
    # marker.
    private def package_root_imports(path : ::String, source : ::String,
                                     base_path : ::String) : Hash(::String, Tuple(::String, Int32))
      @package_root_imports.fetch(path) do
        imports = Hash(::String, Tuple(::String, Int32)).new
        resolved = Hash(::String, Hash(::String, Tuple(::String, Int32))).new
        imported_packages(path, source).values.uniq!.each do |package|
          roots_for_package(package, path).each do |root|
            # Already asked by `find_fastapi_imported_modules`.
            next if root == base_path || root == File.dirname(path)
            package_dir = File.join(root, package) + "/"
            (resolved[root] ||= find_imported_modules(root, path, source)).each do |name, info|
              imports[name] = info if info[0].starts_with?(package_dir) && !imports.has_key?(name)
            end
          end
        end
        @package_root_imports[path] = imports
      end
    end

    private def roots_for_package(package : ::String, path : ::String, allow_ambiguous : Bool = false) : Array(::String)
      roots = package_roots[package]? || return [] of ::String
      own_base = python_base_path_for(path)
      roots = roots.select { |root| python_base_path_for(root) == own_base }
      containing = roots.select { |root| Noir::PathScope.under_root?(path, root) }
      return containing.sort_by!(&.size).reverse! unless containing.empty?
      allow_ambiguous || roots.size == 1 ? roots : [] of ::String
    end

    # Top-level package name => the directories holding it (a package dir
    # whose parent is not a package), across every scanned production
    # `__init__.py`.
    private def package_roots : Hash(::String, Array(::String))
      @package_roots ||= begin
        package_dirs = get_files_by_basename("__init__.py").reject do |init|
          base_relative_path(init).includes?("/site-packages/") || python_test_path?(init)
        end.map { |init| File.dirname(init) }.to_set
        roots = Hash(::String, Array(::String)).new
        package_dirs.each do |dir|
          parent = File.dirname(dir)
          (roots[File.basename(dir)] ||= [] of ::String) << parent unless package_dirs.includes?(parent)
        end
        roots
      end
    end

    # Configures the prefix for each router
    def configure_router_prefix(file : ::String,
                                include_router_map : Hash(::String, Hash(::String, Router)),
                                app_base_path : ::String,
                                router_prefix : ::String = "",
                                target_instance_name : ::String? = nil,
                                visited : Set(::String) = Set(::String).new, guessed : Bool = false,
                                own_prefix : Router? = nil, conditional : Bool = false,
                                inherited : Router::DependencySite? = nil)
      return if file.empty? || !File.exists?(file)

      # Parse the source file for router configuration
      source = read_file_content(file)
      import_modules = find_fastapi_imported_modules(app_base_path, file, source)
      loop_calls = bound_route_calls(file, app_base_path, source, import_modules)
      include_router_map[file].each do |instance_name, router_class|
        next if target_instance_name && instance_name != target_instance_name

        # `visited` holds two kinds of key. The bare router key marks the
        # routers on the current include path, so a cyclic include graph
        # stops instead of recursing forever. The router + inherited
        # prefix key memoises each configuration, so a router included
        # under two prefixes is configured once per prefix while a
        # diamond-shaped include graph is not re-walked once per path.
        visit_key = "#{file}::#{instance_name}"
        next if visited.includes?(visit_key)
        scope = own_prefix.try(&.scope)
        next unless visited.add?("#{visit_key}\0#{router_prefix}\0#{guessed}\0#{conditional}\0#{own_prefix.try(&.prefix)}\0#{scope}")
        visited.add(visit_key)

        # PREPEND the inherited prefix to the router's own. The
        # initial pass captures `APIRouter(prefix="/users")`, so
        # `router_class.prefix` may already be `/users`; if we
        # overwrite it here with `router_prefix`, the constructor
        # prefix is silently dropped and routes inside the router
        # collapse to the parent's prefix only. Regression on
        # full-stack-fastapi-template: `users.router` and
        # `items.router` both declare `prefix=...` at construction
        # time, but their routes were surfacing without the
        # `/users` / `/items` segment.
        #
        # A router a factory function built takes its prefix from the
        # call's arguments, so the call site's own prefix stands in for the
        # constructor's. Such a router is a local of the factory, so the
        # mount serves only the routes and includes in the factory's body
        # (two factories in one file may both name theirs `router`).
        own = own_prefix || router_class
        mounted = Router.new(combine_fastapi_router_prefixes(router_prefix, own.prefix))
        inherited_guess = guessed || own.guessed?
        router_class.add_mount(mounted.prefix, inherited_guess, scope, conditional, inherited)
        router_class.router_choices.each do |name, owner|
          local = owner.try { |id| include_router_map[file][name].local_definitions[id]? }
          configure_router_prefix(file, include_router_map, app_base_path, mounted.prefix, name, visited, inherited_guess, own_prefix: local, conditional: true)
        end
        own_lines = own_prefix ? scope : router_class.module_scope

        # Parse `{app}.include_router(...)` calls. Real FastAPI apps
        # often use keyword form (`router=users.router`) and nested
        # options (`dependencies=[Depends(...)]`), so parse arguments
        # with the same top-level splitter used by route decorators
        # instead of a comma split or a regex that stops at the first
        # nested `)`.
        extract_include_router_calls(source, instance_name, loop_calls, own_lines).each do |args, registration|
          router_instance_name = extract_include_router_target(args)
          next if router_instance_name.empty?

          raw_value = top_level_keyword_expression(args, "prefix")
          prefix = raw_value ? router_prefix(raw_value, source, import_modules, registration, keep_leading_literal: true) : Router.new("")

          router_bindings(source, registration, router_instance_name).each do |candidate, guarded|
            # Register router's prefix recursively, so the included router's
            # OWN `include_router` calls are processed under the inherited
            # prefix too.
            # A call (`make_router("/v2")`) builds its router; a name that no
            # router answers to may be bound to such a call.
            factory_prefix = nil
            target = Noir::PythonFactoryCall.parse_call(candidate) ? nil : resolve_router_reference(file, source, import_modules, include_router_map, candidate)
            if target.nil? && (built = resolve_router_factory_call(file, source, import_modules, include_router_map, candidate))
              target, factory_prefix = built
            end
            if target
              if (owner = registration.scope) && target.key[0] == file
                factory_prefix ||= include_router_map[file][target.key[1]]?.try(&.local_definitions[owner]?)
              end
              # FastAPI copies dependencies on include_router. A mounted
              # sub-application below starts a separate dependency graph.
              dependencies = inherited
              unless registration.scope || guarded || target.guessed
                if (constructor = @constructor_deps[{file, instance_name}]?) && constructor.row < registration.row
                  dependencies = Router::DependencySite.new(file, constructor, dependencies)
                end
                if registration.keyword("dependencies")
                  dependencies = Router::DependencySite.new(file, registration, dependencies)
                end
              end
              if local_site = factory_prefix.try(&.dependencies)
                dependencies = Router::DependencySite.new(local_site.file, local_site.call, dependencies)
              end
              configure_router_prefix(target.key[0], include_router_map, app_base_path, mounted.join_prefix(prefix.prefix), target.key[1], visited, inherited_guess || prefix.guessed? || target.guessed, own_prefix: factory_prefix, conditional: conditional || guarded, inherited: dependencies)
            end
          end
        end

        # `app.mount("/sub", subapi)` serves the sub-application's routes
        # under the mount path, like an include_router prefix.
        extract_app_mount_calls(source, instance_name, loop_calls, own_lines).each do |args, registration|
          next unless mount = parse_app_mount(args, source, import_modules, registration)
          mount_path = mount[0]
          router_bindings(source, registration, mount[1]).each do |candidate, guarded|
            if target = resolve_router_reference(file, source, import_modules, include_router_map, candidate)
              configure_router_prefix(target.key[0], include_router_map, app_base_path, mounted.join_prefix(mount_path.prefix), target.key[1], visited, inherited_guess || mount_path.guessed? || target.guessed, conditional: conditional || guarded)
            end
          end
        end
        visited.delete(visit_key)
      end
    end

    private def combine_fastapi_router_prefixes(parent : ::String, own : ::String) : ::String
      unresolved = parent.includes?(Router::UNREAD_PREFIX) || own.includes?(Router::UNREAD_PREFIX)
      combined = combine_router_prefixes(parent.gsub(Router::UNREAD_PREFIX, ""), own.gsub(Router::UNREAD_PREFIX, ""))
      unresolved ? "#{Router::UNREAD_PREFIX}#{combined}" : combined
    end

    # A router handed to a helper that includes its parameter into an app is
    # served under its own prefix, and the routers it includes under it.
    # Polar builds `APIRouter(prefix="/v1")` and passes it to
    # `add_versioned_routers(app, router, ...)`, whose
    # `app.include_router(api_router)` names a parameter: every router below
    # lost `/v1`, and `/customer-portal` in turn. Only such a router is
    # seeded, and only when nothing includes it: a router never mounted (dead
    # code) or mounted only from a test keeps its bare own-prefix routes, as
    # before, rather than lending its prefix to a whole subtree.
    private def seed_unmounted_router_roots(include_router_map : Hash(::String, Hash(::String, Router)),
                                            project_roots : Array(::String),
                                            apps : Set(Tuple(::String, ::String)),
                                            visited : Set(::String)) : Nil
      included = Set(Tuple(::String, ::String)).new
      include_router_map.each do |file, routers|
        source = read_file_content(file)
        next unless source.includes?("include_router")
        base_path = fastapi_base_path_for(file, project_roots)
        import_modules = find_fastapi_imported_modules(base_path, file, source)
        loop_calls = bound_route_calls(file, base_path, source, import_modules)
        routers.each_key do |name|
          extract_include_router_calls(source, name, loop_calls).each do |args, registration|
            target_name = extract_include_router_target(args)
            next if target_name.empty?
            router_bindings(source, registration, target_name).each do |candidate, _|
              if target = resolve_router_reference(file, source, import_modules, include_router_map, candidate)
                included << target.key
              end
            end
          end
        end
      end
      handed = routers_handed_to_include_helpers(include_router_map, project_roots)
      return if handed.empty?
      include_router_map.each do |file, routers|
        routers.each do |name, router|
          key = {file, name}
          next unless router.mounted_prefixes.empty? && handed.includes?(key)
          next if apps.includes?(key) || included.includes?(key)
          configure_router_prefix(file, include_router_map, fastapi_base_path_for(file, project_roots), Router::UNREAD_PREFIX, name, visited)
        end
      end
    end

    # Identify the parameter passed to include_router within its owning
    # function, then bind that parameter at the helper's call sites.
    private def routers_handed_to_include_helpers(include_router_map : Hash(::String, Hash(::String, Router)),
                                                  project_roots : Array(::String)) : Set(Tuple(::String, ::String))
      handed = Set(Tuple(::String, ::String)).new
      helpers = Hash(Tuple(::String, ::String), Array(Tuple(Int32, ::String))).new
      python_source_files.each do |path|
        source = read_file_content(path)
        next unless source.includes?("include_router")
        syntax = Noir::PythonSourceIndex.parse(source)
        syntax.calls.each do |call|
          next if call.name != "include_router" || call.receiver.empty?
          scope = call.scope || next
          function = syntax.function_rows[scope]? || next
          router = call.argument(0, "router") || next
          next unless router.kind == "identifier"
          position = function.params.index { |param| param.name == router.value } || next
          (helpers[{path, function.name}] ||= [] of Tuple(Int32, ::String)) << {position, router.value}
        end
      end
      return handed if helpers.empty?
      names = helpers.keys.map(&.[1]).to_set
      mentions_helper = Regex.union(names)
      python_source_files.each do |path|
        source = read_file_content(path)
        next unless source.matches?(mentions_helper)
        syntax = Noir::PythonSourceIndex.parse(source)
        candidates = names.dup
        syntax.imports.each do |item|
          candidates << item.name if names.includes?(item.target.rpartition('.')[2])
        end
        import_modules : Hash(::String, Tuple(::String, Int32))? = nil
        syntax.calls.each do |call|
          next unless candidates.includes?(call.name)
          # A helper imported under an alias still belongs to its defining
          # module. An unrelated same-named function must not mount a router.
          definition = resolve_factory_definition(path, source, call.callee) || next
          bindings = helpers[definition]? || next
          bindings.each do |position, param|
            arg = call.argument(position, param) || next
            next unless arg.kind == "identifier"
            import_modules ||= find_fastapi_imported_modules(fastapi_base_path_for(path, project_roots), path, source)
            if target = resolve_router_reference(path, source, import_modules, include_router_map, arg.value)
              handed << target.key
            end
          end
        end
      end
      handed
    end

    private def fastapi_project_roots(app_instances : Array(Tuple(::String, ::String))) : Array(::String)
      roots = [] of ::String
      app_instances.each do |app_file, _|
        root = fastapi_project_root_for(app_file)
        roots << root unless roots.includes?(root)
        legacy_root = fastapi_legacy_root(app_file)
        roots << legacy_root unless roots.includes?(legacy_root)
      end
      # Prefer the shallow app root. Deep helper modules can also construct
      # FastAPI instances, but imports such as `from app...` resolve from the
      # project root, not the helper's package directory.
      roots.sort_by!(&.size)
      roots
    end

    # The parent of the app file's directory, the root `from app.main import
    # ...` resolves from when the app lives in `app/`. When that parent lies
    # above the scan base (the scan is rooted at the package directory
    # itself), the base stands in: what the parent would resolve lies under
    # the base, and the import resolver reads `app.x` there as `x`.
    private def fastapi_legacy_root(app_file : ::String) : ::String
      legacy_root = Path.new(File.dirname(app_file)).parent.to_s
      base = import_boundary_for(app_file)
      return legacy_root if base.empty?
      normalized_base = Noir::PathScope.normalize_root(base)
      normalized_root = Noir::PathScope.normalize_root(legacy_root)
      return legacy_root if normalized_root == normalized_base || !Noir::PathScope.under_normalized_root?(normalized_base, normalized_root)
      base
    end

    private def fastapi_project_root_for(app_file : ::String) : ::String
      legacy_root = fastapi_legacy_root(app_file)
      root = python_project_root(app_file)
      # The marker index holds expanded directories, while a relative scan
      # keys files by the base as typed (`./app/main.py`, `proj/app/...`).
      # Respell the root the same way, or the imports it resolves never
      # match a scanned file. A root at the base itself is the base.
      unless Path.new(app_file).absolute?
        base = import_boundary_for(app_file)
        unless base.empty? || Path.new(base).absolute?
          if Noir::PathScope.normalize_root(root) == Noir::PathScope.normalize_root(base)
            root = base
          else
            relative_root = Noir::PathScope.relative_under(root, base)
            root = base == "." ? relative_root : File.join(base, relative_root)
          end
        end
      end
      return legacy_root if Noir::PathScope.normalize_root(root) == Noir::PathScope.normalize_root(legacy_root)

      # Custom `sys.path` edits are ignored. Use the project root only when it resolves an import
      # the legacy root misses.
      source = read_file_content(app_file)
      project_imports = find_imported_modules(root, app_file, source)
      legacy_imports = find_imported_modules(legacy_root, app_file, source)
      if project_imports.any? do |name, info|
           !info[0].empty? && legacy_imports[name]?.try(&.[0].empty?) != false
         end
        root
      else
        legacy_root
      end
    end

    private def fastapi_base_path_for(path : ::String, project_roots : Array(::String)) : ::String
      # project_roots is sorted shallowest-first, so the first containing
      # root is the package root the app's absolute imports resolve from.
      project_roots.find { |root| Noir::PathScope.under_root?(path, root) } || python_base_path_for(path)
    end

    # Walk backwards from this registration. An alias captures the value
    # at assignment time, so later rebindings of the source cannot change
    # it. A runtime branch leaves both the old and new values possible.
    private def router_bindings(source : ::String, call : Registration, name : ::String)
      guarded = call.branch.conditional?
      return [{name, guarded}] unless name.matches?(VAR_NAME_FULL_RE)
      syntax = Noir::PythonSourceIndex.parse(source)
      pending = Set{ {name, syntax.branch_path(call.row)} }
      targets = Set(::String).new
      syntax.assignments.reverse_each do |binding|
        next unless binding.scope == call.scope && binding.row < call.row
        next if binding.branch.inactive?
        next unless pending.any? { |key, _| key == binding.name }
        required = syntax.branch_path(binding.row)
        previous = pending
        pending = Set(Tuple(::String, Array(Int32))).new
        previous.each do |key, path|
          # Once we cross a test, its result cannot affect earlier
          # statements. Merge equivalent histories at that point.
          path = path.select { |test| test.abs <= binding.row + 1 }
          if key != binding.name || required.any? { |test| path.includes?(-test) }
            pending << {key, path}
            next
          end
          # The assignment wins where all its enclosing tests hold.
          # Only the complementary paths can still use the old value.
          required.each do |test|
            next if path.includes?(test)
            guarded = true
            pending << {key, path + [-test]}
            path = path + [test]
          end
          if binding.kind.in?("identifier", "attribute")
            pending << {binding.value, path}
          else
            targets << binding.name
          end
        end
        break if pending.empty?
      end
      pending.each { |key, _| targets << key }
      targets.map { |target| {target, guarded} }
    end

    private alias InstanceCalls = Array(Tuple(::String, Registration))

    # With `scope`, only the calls on those lines (a factory's own router).
    private def extract_include_router_calls(source : ::String, instance_name : ::String, loop_calls : LoopCalls?,
                                             scope : Router::Scope? = nil) : InstanceCalls
      extract_instance_calls(source, instance_name, "include_router", scope, loop_calls)
    end

    private def extract_app_mount_calls(source : ::String, instance_name : ::String, loop_calls : LoopCalls?,
                                        scope : Router::Scope? = nil) : InstanceCalls
      extract_instance_calls(source, instance_name, "mount", scope, loop_calls).reject { |args, _| args.includes?("StaticFiles") }
    end

    private def declares_own_routes?(source : ::String, instance_name : ::String) : Bool
      Noir::PythonSourceIndex.parse(source).calls.any? do |call|
        call.receiver == instance_name && (call.name == "include_router" || ROUTE_CALLS.includes?(call.name) ||
          (call.definition_row && ROUTE_DECORATORS.includes?(call.name)))
      end
    end

    private def extract_instance_calls(source : ::String, receiver : ::String, method : ::String,
                                       scope : Router::Scope? = nil, loop_calls : LoopCalls? = nil) : InstanceCalls
      calls = InstanceCalls.new
      return calls unless source.includes?(method)
      Noir::PythonSourceIndex.parse(source).calls.each do |call|
        next unless call.receiver == receiver && call.name == method
        next if call.branch.inactive?
        next if scope && scope.none?(&.includes?(call.row))
        bound_calls(call, loop_calls).each { |bound| calls << {bound.arguments, call} }
      end
      calls
    end

    # `{prefix, target}` of an app mount: `mount("/sub", sub)` or
    # `mount(path="/sub", app=sub)`.
    private def parse_app_mount(args : ::String, source : ::String,
                                import_modules : Hash(::String, Tuple(::String, Int32)), site : Registration) : Tuple(Router, ::String)?
      positional = split_python_arguments(args).map(&.strip).reject(&.empty?).take_while { |arg| !top_level_keyword_argument?(arg) }
      target = extract_python_keyword_expression(args, "app").try(&.strip) || positional[1]?
      path_expr = positional[0]? || extract_python_keyword_expression(args, "path")
      return unless target && path_expr
      {router_prefix(path_expr, source, import_modules, site), target}
    end

    private record RouterReference, key : Tuple(::String, ::String), guessed : Bool = false

    # `{file, instance}` a router or app reference used in `file` is
    # registered under: a same-file name, an imported name (aliases
    # translated back) or `module.attr`. Nil when it names nothing known.
    private def resolve_router_reference(file : ::String,
                                         source : ::String,
                                         import_modules : Hash(::String, Tuple(::String, Int32)),
                                         include_router_map : Hash(::String, Hash(::String, Router)),
                                         name : ::String) : RouterReference?
      case name.count(".")
      when 0
        # A router included from the SAME file (e.g. dispatch's
        # `api_router.include_router(authenticated_organization_api_router)`).
        return RouterReference.new({file, name}) if include_router_map[file]?.try(&.has_key?(name))
        return unless imported = import_modules[name]?
        import_module_path = imported.first
        return unless target_map = include_router_map[import_module_path]?
        # The local name is frequently an alias
        # (`from .api import router as api_router`). The target
        # file registers the router under its ORIGINAL symbol
        # (`router`), so translate the alias back before recursing.
        # Passing the alias straight through made the
        # `target_instance_name` filter never match, silently
        # dropping the ENTIRE sub-router prefix tree — the dominant
        # FastAPI accuracy bug on real apps (fastapi-realworld,
        # Netflix/dispatch) that lean on `import router as X`.
        original, guessed = fastapi_original_import_name(file, source, name, import_module_path, target_map)
        RouterReference.new({import_module_path, original}, guessed)
      else
        # `module.router`, `pkg.router` re-exported by `pkg/__init__.py`, or
        # a chain of modules (`api.v1.users.router`), read left to right.
        module_name, _, rest = name.partition('.')
        return unless imported = import_modules[module_name]?
        current = imported.first
        attrs = rest.split('.')
        attrs.each_with_index do |attr, i|
          last = i == attrs.size - 1
          return RouterReference.new({current, attr}) if last && include_router_map.has_key?(current)
          return if current.empty?
          symbol = Noir::ImportGraph::Python.find_imported_symbols(fastapi_base_path_for(current, @fastapi_project_roots),
            current, read_file_content(current))[attr]? || return
          if symbol[1].empty?
            current = symbol[0]
          else
            return unless last && include_router_map[symbol[0]]?.try(&.has_key?(symbol[1]))
            return RouterReference.new({symbol[0], symbol[1]})
          end
        end
        nil
      end
    end

    # The router a factory call builds, and the prefix it gets from the
    # call's arguments: `make_router("/v2")` for
    # `def make_router(prefix): router = APIRouter(prefix=prefix); ...;
    # return router`, called inline, through a module, or via a name bound
    # to the call.
    private def resolve_router_factory_call(file : ::String,
                                            source : ::String,
                                            import_modules : Hash(::String, Tuple(::String, Int32)),
                                            include_router_map : Hash(::String, Hash(::String, Router)),
                                            expression : ::String) : Tuple(RouterReference, Router)?
      expr = expression.strip
      if expr.matches?(VAR_NAME_FULL_RE)
        lines = source.split("\n")
        index = lines.index(&.matches?(/^\s*#{Regex.escape(expr)}\s*(?::[^=]+)?=\s*[A-Za-z_]/)) || return
        expr = join_until_python_call_closes(lines, index, lines[index]).partition('=')[2]
      end
      call = Noir::PythonFactoryCall.parse_call(expr) || return
      definition, call = router_factory_target(file, source, call) || return
      factory_file, factory_name = definition
      factory_source = read_file_content(factory_file)
      lines = factory_source.split("\n")
      def_line, body = Noir::PythonFactoryCall.function_span(lines, factory_name) || return
      routers = include_router_map[factory_file]? || return
      # The router is the factory's own local: its routes are the ones on
      # the factory's lines, not those of a same-named router elsewhere in
      # the file or in a nested function that binds the name again.
      router_name, scope, constructor = Noir::PythonFactoryCall.returned_names(lines, body).uniq.compact_map do |name|
        next unless routers.has_key?(name)
        owned = Noir::PythonFactoryCall.owned_ranges(lines, body, name)
        next unless owned.any? { |range| Noir::PythonFactoryCall.returned_names(lines, range).includes?(name) }
        ctor = owned.each.flat_map(&.each).find { |i| lines[i].matches?(/^\s*#{Regex.escape(name)}\s*(?::[^=]+)?=.*\(/) } || next
        {name, owned, ctor}
      end.first? || return
      constructor_call = join_until_python_call_closes(lines, constructor, lines[constructor]).partition('(')[2]
      raw_prefix = extract_python_keyword_expression(constructor_call, "prefix")
      syntax = python_syntax(lines)
      site = syntax.calls.find { |item| item.row == constructor && item.binding == router_name && item.scope == def_line }
      mount = Router.new("", scope: scope)
      # Only the constructor of the returned local supplies dependencies.
      # Two builders often use the same local name with different inputs.
      if site && site.keyword("dependencies") && site.branch.always? &&
         syntax.import_target(site.callee, def_line, site.row).in?("fastapi.APIRouter", "fastapi.routing.APIRouter")
        binding = syntax.visible_binding(router_name, def_line, body.end + 1)
        if binding.is_a?(Noir::PythonSourceIndex::Assignment) && binding.start_byte == site.start_byte
          mount.dependencies = Router::DependencySite.new(factory_file, site, nil)
        end
      end
      reference = RouterReference.new({factory_file, router_name})
      return {reference, mount} unless raw_prefix

      factory_modules = find_fastapi_imported_modules(fastapi_base_path_for(factory_file, @fastapi_project_roots), factory_file, factory_source)
      params = parse_function_def(lines, def_line).try(&.params) || [] of FunctionParameter
      call_args = split_python_arguments(call.args).map(&.strip).reject(&.empty?)
      bindings = Hash(::String, ::String).new
      params.each_with_index do |param, position|
        name = param.name
        next if name.starts_with?('*') || name.empty?
        keyword = call_args.find(&.matches?(/\A#{Regex.escape(name)}\s*=(?!=)/)).try(&.partition('=')[2].strip)
        positional = call_args.reject { |arg| top_level_keyword_argument?(arg) }[position]?
        if value = keyword || positional
          if resolved = resolve_string_expression(value, source, import_modules)
            bindings[name] = resolved
          end
        elsif !param.default.empty? && (resolved = resolve_string_expression(param.default, factory_source, factory_modules))
          bindings[name] = resolved
        end
      end

      prefix = router_prefix(substitute_factory_params(raw_prefix, bindings), factory_source, factory_modules, site, keep_leading_literal: true)
      resolved = Router.new(prefix.prefix, prefix.guessed?, scope: scope)
      resolved.dependencies = mount.dependencies
      {reference, resolved}
    end

    # Follow module-level wrappers and service methods across import
    # aliases until the function that actually builds the router.
    private def router_factory_target(file : ::String, source : ::String, call : Noir::PythonFactoryCall::Call)
      visited = Set(Tuple(::String, ::String)).new
      16.times do
        definition = resolve_factory_definition(file, source, call.callee)
        unless definition
          definition, call = delegated_router_factory(file, source, call) || return
        end
        return unless visited.add?(definition)
        file, name = definition
        source = read_file_content(file)
        syntax = Noir::PythonSourceIndex.parse(source)
        fn = syntax.functions.find { |item| item.name == name && !item.scope }
        return {definition, call} unless fn && (target = syntax.returned_call(fn.row))
        call = forward_factory_arguments(fn, call, target, 0)
      end
      nil
    end

    # A service method may supply its own arguments (e.g. self.db) before
    # forwarding values from the caller to the imported factory.
    private def delegated_router_factory(file : ::String, source : ::String, call : Noir::PythonFactoryCall::Call)
      receiver, _, name = call.callee.rpartition('.')
      return if receiver.empty?
      base = fastapi_base_path_for(file, @fastapi_project_roots)
      symbols = Noir::ImportGraph::Python.find_imported_symbols(base, file, source)
      owner, instance = symbols[receiver]? || {file, receiver}
      return if instance.empty?
      origin = owner == file ? source : read_file_content(owner)
      index = Noir::PythonSourceIndex.parse(origin)
      bindings = index.assignments.select { |item| !item.scope && item.name == instance }
      return unless bindings.size == 1 && bindings.first.kind == "call"
      return if bindings.first.conditional
      constructor = index.calls.find { |item| item.binding == instance && !item.scope } || return
      # A generic constructor such as Service[User, ID](...) names Service.
      type = constructor.callee.partition('[')[0]
      return unless type.matches?(VAR_NAME_FULL_RE)
      imports = Noir::ImportGraph::Python.find_imported_symbols(base, owner, origin)
      path, class_name = imports[type]? || {owner, type}
      code = read_file_content(path)
      syntax = Noir::PythonSourceIndex.parse(code)
      klass = syntax.classes.find { |item| item.name == class_name && !item.scope } || return
      method = syntax.methods_by_scope[klass.row]?.try(&.find { |item| item.name == name }) || return
      target = syntax.returned_call(method.row) || return
      definition = Noir::ImportGraph::Python.find_imported_symbols(base, path, code)[target.callee]? || return
      return if definition[1].empty?

      {definition, forward_factory_arguments(method, call, target, 1)}
    end

    private def forward_factory_arguments(fn : Noir::PythonSourceIndex::Declaration,
                                          call : Noir::PythonFactoryCall::Call,
                                          target : Registration, offset : Int32) : Noir::PythonFactoryCall::Call
      args = Noir::PythonSourceIndex.parse("f(#{call.args})").calls.first?
      forwarded = target.args.map do |arg|
        position = fn.params.index { |param| param.name == arg.value }
        if args && position && position >= offset
          value = args.argument(position - offset, arg.value).try(&.value) || fn.params[position].default.presence
        end
        value ? (arg.keyword ? "#{arg.keyword}=#{value}" : value) : arg.text
      end
      Noir::PythonFactoryCall::Call.new(target.callee, forwarded.join(", "))
    end

    # Bind the call's string arguments into a prefix expression: a bare
    # parameter, a `+` operand, or an f-string `{field}`.
    private def substitute_factory_params(expression : ::String, bindings : Hash(::String, ::String)) : ::String
      return expression if bindings.empty?
      (split_python_expression(expression, '+') || [expression]).map do |part|
        operand = part.strip
        if value = bindings[operand]?
          value.inspect
        elsif operand.matches?(/\A[rRuU]*[fF][rRuU]*['"]/)
          bindings.reduce(operand) { |text, (name, value)| text.gsub("{#{name}}", value) }
        else
          operand
        end
      end.join(" + ")
    end

    # The file and name of the function a call's callee names: defined in
    # `file`, or imported by name, alias or module.
    private def resolve_factory_definition(file : ::String,
                                           source : ::String,
                                           callee : ::String) : Tuple(::String, ::String)?
      module_name, _, name = callee.rpartition('.')
      if module_name.empty? && Noir::PythonSourceIndex.parse(source).functions.any? { |decl| decl.name == name }
        return {file, name}
      end

      ([fastapi_base_path_for(file, @fastapi_project_roots), File.dirname(file)] + @fastapi_project_roots).uniq.each do |root|
        symbols = Noir::ImportGraph::Python.find_imported_symbols(root, file, source)
        if module_name.empty?
          symbol = symbols[name]? || next
          return symbol if symbol[0].presence && !symbol[1].empty?
        else
          symbol = symbols[module_name]? || next
          return {symbol[0], name} if symbol[1].empty? && !symbol[0].empty?
        end
      end
      nil
    end

    # The expression of a top-level `keyword=...` argument, so a keyword
    # inside a nested call does not stand in for it.
    private def top_level_keyword_expression(args : ::String, keyword : ::String) : ::String?
      split_python_arguments(args).each do |arg|
        if match = arg.strip.match(/\A#{Regex.escape(keyword)}\s*=(?!=)\s*(.*)\z/m)
          value = match[1].strip
          return value unless value.empty?
        end
      end
      nil
    end

    private def fastapi_original_import_name(file : ::String,
                                             source : ::String,
                                             local_name : ::String,
                                             target_path : ::String,
                                             target_map : Hash(::String, Router)) : Tuple(::String, Bool)
      original, guessed = resolve_original_import_name(source, local_name, target_map)
      return {original, guessed} if target_map.has_key?(original)

      roots = [fastapi_base_path_for(file, @fastapi_project_roots), File.dirname(file)] + @fastapi_project_roots
      roots.uniq.each do |root|
        symbols = Noir::ImportGraph::Python.find_imported_symbols(root, file, source)
        if imported = symbols[local_name]?
          return {imported[1], false} if imported[0] == target_path && target_map.has_key?(imported[1])
        end
      end
      {original, guessed}
    end

    # Translate a locally-used router name back to the symbol it is
    # registered under inside the imported file's `target_map`
    # (instance name → Router). Real FastAPI apps overwhelmingly wire
    # sub-routers with `from .pkg import router as pkg_router` and then
    # `parent.include_router(pkg_router, ...)`. The imported file
    # registers the router under its ORIGINAL name (`router`), so the
    # alias has to be resolved before recursing — otherwise
    # `configure_router_prefix`'s `target_instance_name` filter never
    # matches and every prefix below that include is lost.
    #
    # Resolution order, each guarded against `target_map`'s real keys:
    #   1. The local name already names a router in the target file.
    #   2. An `<orig> as <local>` import line maps the alias back.
    #   3. The target file declares exactly one router — the include
    #      can only mean that one.
    # Falls back to the local name (the prior behaviour) otherwise.
    private def resolve_original_import_name(importing_source : ::String,
                                             local_name : ::String,
                                             target_map : Hash(::String, Router)) : Tuple(::String, Bool)
      return {local_name, false} if target_map.has_key?(local_name)

      aliased = false
      importing_source.each_line do |raw|
        stripped = raw.lstrip
        # Any line: a parenthesised import puts `router as users_router,`
        # on a line of its own.
        next unless stripped.includes?(" as ") && stripped.includes?(local_name)
        if match = stripped.match(/\b(#{PYTHON_VAR_NAME_REGEX})\s+as\s+#{Regex.escape(local_name)}\b/)
          original = match[1]
          return {original, false} if target_map.has_key?(original)
          aliased = true
        end
      end

      # An import under its own name that the file does not register names
      # something else (a router of a class noir does not know); handing it
      # the file's one router moved that router's prefix onto it.
      return {target_map.first_key, true} if aliased && target_map.size == 1

      {local_name, false}
    end

    private def extract_include_router_target(args : ::String) : ::String
      if router_keyword = extract_python_keyword_expression(args, "router")
        return router_keyword.strip
      end

      split_python_arguments(args).each do |arg|
        stripped = arg.strip
        next if stripped.empty?
        break if top_level_keyword_argument?(stripped)
        return stripped
      end

      ""
    end

    # Best-effort resolver for a non-literal `prefix=` expression in
    # `include_router(...)`. Handles two shapes the wild produces:
    #
    #   * `prefix=API_V1_STR` — a top-level constant imported via
    #     `from app.core.config import API_V1_STR`. We look up the
    #     constant's defining module via `import_modules` and search
    #     it for `NAME = "literal"`.
    #   * `prefix=settings.API_V1_STR` — class-attribute access on an
    #     imported instance. We look up `settings`'s module and search
    #     it for `API_V1_STR: str = "literal"` (the BaseSettings shape
    #     full-stack-fastapi-template uses) or `API_V1_STR = "literal"`.
    #
    # Returns nil when the expression doesn't match either shape or
    # we can't find the underlying file — the caller then falls back
    # to an empty prefix so we never surface raw Python expressions
    # in URLs.
    def resolve_constant_value(expression : ::String,
                               import_modules : Hash(::String, Tuple(::String, Int32)), prefix : Bool = false,
                               source : ::String? = nil) : ::String?
      expr = expression.strip
      module_path = nil
      const_name = nil

      if attr_match = expr.match(/^([A-Za-z_][A-Za-z0-9_]*)\.([A-Za-z_][A-Za-z0-9_]*)$/)
        module_alias, attr_name = attr_match[1], attr_match[2]
        return unless import_modules.has_key?(module_alias)
        module_path = import_modules[module_alias].first
        const_name = attr_name
      elsif name_match = expr.match(/^([A-Za-z_][A-Za-z0-9_]*)$/)
        bare_name = name_match[1]
        return unless import_modules.has_key?(bare_name)
        module_path = import_modules[bare_name].first
        const_name = bare_name
      end

      return unless module_path && const_name
      return unless File.exists?(module_path)

      module_source = read_file_content(module_path)
      if prefix && source && attr_match
        original = Noir::PythonSourceIndex.parse(source).imports.find do |item|
          !item.scope && item.name == attr_match[1] && item.target.includes?('.')
        end
        expr = "#{original.target.split('.').last}.#{const_name}" if original
      end
      if prefix && (value = environment_attribute(module_source, expr, module_member: true))
        return value
      end
      # Match either a typed assignment (`NAME: str = "..."`) or a
      # bare assignment (`NAME = "..."`). Indented assignments are
      # accepted because BaseSettings-style configs nest the
      # constant inside a class body.
      pattern = /^\s*#{Regex.escape(const_name)}\s*(?::[^=\n#]+)?=\s*['"]([^'"]*)['"]/m
      if match = module_source.match(pattern)
        return match[1]
      end

      nil
    end

    private def resolve_string_expression(expression : ::String,
                                          source : ::String,
                                          import_modules : Hash(::String, Tuple(::String, Int32)),
                                          depth : Int32 = 0, site : PrefixSite? = nil) : ::String?
      return if depth > 3

      expr = expression.strip
      if parts = split_python_expression(expr, '+')
        resolved_parts = [] of ::String
        parts.each do |part|
          resolved = resolve_string_expression(part, source, import_modules, depth + 1, site)
          return unless resolved
          resolved_parts << resolved
        end
        return resolved_parts.join
      end

      if lit = expr.match(/^([rRuUbBfF]*)['"]([^'"]*)['"]$/)
        prefixes = lit[1].downcase
        value = lit[2]
        if prefixes.includes?("f") && value.includes?("{")
          return resolve_f_string(value, source, import_modules, depth + 1, site)
        end
        return value
      end

      if site
        return resolve_prefix_reference(expr, source, import_modules, site, depth)
      end
      resolve_constant_in_source(expr, source, import_modules, depth) ||
        resolve_local_factory_attribute(expr, source, import_modules, depth) ||
        resolve_constant_value(expr, import_modules)
    end

    private def resolve_local_factory_attribute(expression : ::String,
                                                source : ::String,
                                                import_modules : Hash(::String, Tuple(::String, Int32)),
                                                depth : Int32, prefix : Bool = false) : ::String?
      return if depth > 3
      attr_match = expression.match(/^([A-Za-z_][A-Za-z0-9_]*)\.([A-Za-z_][A-Za-z0-9_]*)$/)
      return unless attr_match

      object_name, attr_name = attr_match[1], attr_match[2]
      call_match = source.match(/^\s*#{Regex.escape(object_name)}\s*(?::[^=\n#]+)?=\s*([A-Za-z_][A-Za-z0-9_]*(?:\.[A-Za-z_][A-Za-z0-9_]*)*)\s*\(/m)
      return unless call_match

      callee = call_match[1]
      callee_root = callee.split(".", 2)[0]
      callee_name = callee.split(".")[-1]
      if imported = import_modules[callee_root]?
        module_path = imported.first
        return resolve_attribute_from_file(module_path, attr_name, callee_name, depth + 1, prefix) unless module_path.empty?
      end

      nil
    end

    private def resolve_attribute_from_file(module_path : ::String,
                                            attr_name : ::String,
                                            factory_name : ::String?,
                                            depth : Int32, prefix : Bool = false) : ::String?
      return if depth > 4
      return unless File.exists?(module_path)

      module_source = read_file_content(module_path)
      if prefix && factory_name
        declarations = @prefix_declarations[module_source] ||= Noir::PythonDeclarations.parse(module_source)
        klass = declarations.settings_class(factory_name) || factory_name
        # A same-named field on an unrelated class in this module
        # supplies no evidence about the result of the factory.
        return unless declarations.classes.has_key?(klass) || klass != factory_name
        return resolve_class_attribute_from_file(module_path, module_source, klass, attr_name, depth + 1, prefix)
      end
      if value = resolve_attribute_default_in_source(module_source, attr_name)
        return value
      end

      if factory_name
        if return_type = extract_function_return_annotation(module_source, factory_name)
          if value = resolve_class_attribute_from_file(module_path, module_source, return_type, attr_name, depth + 1, prefix)
            return value
          end
        end
      end

      nil
    end

    private def resolve_class_attribute_from_file(module_path : ::String,
                                                  module_source : ::String,
                                                  class_name : ::String,
                                                  attr_name : ::String,
                                                  depth : Int32, prefix : Bool = false) : ::String?
      return if depth > 4

      if prefix && (value = class_environment_attribute(module_source, class_name, attr_name))
        return value
      end
      if value = resolve_class_attribute_default(module_source, class_name, attr_name)
        return value
      end

      import_modules = imported_modules_for_resolution(module_path, module_source)
      if imported = import_modules[class_name]?
        imported_path = imported.first
        return if imported_path.empty? || imported_path == module_path
        imported_source = read_file_content(imported_path)
        return resolve_class_attribute_from_file(imported_path, imported_source, class_name, attr_name, depth + 1, prefix)
      end

      nil
    end

    private def imported_modules_for_resolution(module_path : ::String, module_source : ::String) : Hash(::String, Tuple(::String, Int32))
      merged = Hash(::String, Tuple(::String, Int32)).new
      candidate_bases = [] of ::String
      base_paths.each do |base_path|
        candidate_bases << base_path if path_under_root?(module_path, base_path)
      end
      candidate_bases << File.dirname(module_path)

      candidate_bases.uniq.each do |base_path|
        find_fastapi_imported_modules(base_path, module_path, module_source).each do |name, import_info|
          merged[name] = import_info unless merged.has_key?(name)
        end
      end

      merged
    end

    private def extract_function_return_annotation(source : ::String, function_name : ::String) : ::String?
      match = source.match(/^\s*def\s+#{Regex.escape(function_name)}\s*\([^)]*\)\s*->\s*([A-Za-z_][A-Za-z0-9_]*)\s*:/m)
      match ? match[1] : nil
    end

    private def resolve_attribute_default_in_source(source : ::String, attr_name : ::String) : ::String?
      pattern = /^\s*#{Regex.escape(attr_name)}\s*(?::[^=\n#]+)?=\s*['"]([^'"]*)['"]/m
      if match = source.match(pattern)
        return match[1]
      end

      nil
    end

    private def resolve_class_attribute_default(source : ::String, class_name : ::String, attr_name : ::String) : ::String?
      class_start = source.index(/class\s+#{Regex.escape(class_name)}\s*[\(:]/)
      return unless class_start

      class_codeblock = parse_code_block(source[class_start..])
      return unless class_codeblock

      resolve_attribute_default_in_source(class_codeblock, attr_name)
    end

    private def resolve_f_string(value : ::String,
                                 source : ::String,
                                 import_modules : Hash(::String, Tuple(::String, Int32)),
                                 depth : Int32, site : PrefixSite? = nil) : ::String?
      # `String#[]` walks from the start on every call for non-ASCII
      # content, so indexing `value` directly inside this while loop was
      # O(n^2); `chars` (Array(Char)) gives O(1) random access instead.
      # `value.index`/range-slice stay on `value` — they only run once
      # per `{...}` placeholder found, not once per character.
      chars = value.chars
      result = String.build do |io|
        index = 0
        while index < chars.size
          if chars[index] == '{'
            if index + 1 < chars.size && chars[index + 1] == '{'
              io << '{'
              index += 2
              next
            end

            end_index = value.index('}', index + 1)
            return unless end_index
            expression = value[(index + 1)...end_index].strip
            return if expression.empty? || expression.includes?(":") || expression.includes?("!")
            resolved = resolve_string_expression(expression, source, import_modules, depth + 1, site)
            return unless resolved
            io << resolved
            index = end_index + 1
          elsif chars[index] == '}' && index + 1 < chars.size && chars[index + 1] == '}'
            io << '}'
            index += 2
          else
            io << chars[index]
            index += 1
          end
        end
      end
      result
    end

    private def resolve_constant_in_source(expression : ::String,
                                           source : ::String,
                                           import_modules : Hash(::String, Tuple(::String, Int32)),
                                           depth : Int32) : ::String?
      return unless expression.matches?(/^[A-Za-z_][A-Za-z0-9_]*$/)
      pattern = /^\s*#{Regex.escape(expression)}\s*(?::[^=]+)?=\s*([^#]+)/
      source.each_line do |line|
        next unless match = line.match(pattern)
        raw_value = match[1].strip
        next if raw_value.empty?
        return resolve_string_expression(raw_value, source, import_modules, depth + 1)
      end
      nil
    end

    private def extract_python_keyword_expression(call_tail : ::String, keyword : ::String) : ::String?
      return unless call_tail.includes?(keyword)
      match = call_tail.match(/\b#{Regex.escape(keyword)}\s*=/)
      return unless match

      index = match.end
      # `String#[]` walks from the start on every call for non-ASCII
      # content, so indexing `call_tail` directly inside this while loop
      # was O(n^2); `chars` gives O(1) random access instead.
      chars = call_tail.chars
      expression = String.build do |io|
        depth = 0
        in_quote = nil
        escaped = false
        while index < chars.size
          ch = chars[index]
          if in_quote
            io << ch
            if escaped
              escaped = false
            elsif ch == '\\'
              escaped = true
            elsif ch == in_quote
              in_quote = nil
            end
          else
            case ch
            when '\'', '"'
              in_quote = ch
              io << ch
            when '(', '[', '{'
              depth += 1
              io << ch
            when ')', ']', '}'
              break if depth <= 0 && ch == ')'
              depth -= 1 if depth > 0
              io << ch
            when ','
              break if depth == 0
              io << ch
            else
              io << ch
            end
          end
          index += 1
        end
      end.strip

      expression.empty? ? nil : expression
    end

    private def path_expression(call : Registration) : ::String?
      call.keyword("path") || call.keyword("rule") || call.keyword("uri") || call.args.find(&.keyword.nil?).try(&.value)
    end

    private def bound_calls(call : Registration, loop_calls : LoopCalls?) : Array(Registration)
      return [call] unless loop_calls && (iterations = loop_calls[{call.row, call.column}]?)
      bound = iterations.compact_map do |text|
        Noir::PythonSourceIndex.parse(text).calls.find { |item| item.receiver == call.receiver && item.name == call.name }
      end
      bound.empty? ? [call] : bound
    end

    private def bound_route_calls(path : ::String, base_path : ::String, source : ::String,
                                  import_modules : Hash(::String, Tuple(::String, Int32))) : LoopCalls?
      return unless source.includes?("for ") && (source.includes?("add_api_") || source.includes?("include_router") || source.includes?(".mount"))
      @fastapi_loop_calls[{path, base_path}] ||= Noir::TreeSitterPythonRouteExtractor.loop_bound_calls(source) do |name|
        imported_table_literal(name, import_modules)
      end
    end

    # The literal table an imported `name` is bound to in its module.
    private def imported_table_literal(name : ::String, import_modules : Hash(::String, Tuple(::String, Int32))) : ::String?
      module_path = import_modules[name]?.try(&.first)
      return if module_path.nil? || module_path.empty? || !File.exists?(module_path)
      Noir::TreeSitterPythonRouteExtractor.module_table_literal(read_file_content(module_path), name)
    end

    private def resolve_programmatic_handler(expression : ::String?,
                                             current_path : ::String,
                                             lines : Array(::String),
                                             import_modules : Hash(::String, Tuple(::String, Int32))) : Tuple(::String, ::String)?
      return unless expression
      handler_reference = clean_programmatic_handler_reference(expression) || return

      if handler_reference.includes?(".")
        receiver, function_name = handler_reference.split(".", 2)
        if import_info = import_modules[receiver]?
          import_path = import_info.first
          return {import_path, function_name} unless import_path.empty?
        end

        sibling_module_path = File.join(File.dirname(current_path), "#{receiver}.py")
        return {sibling_module_path, function_name} if File.exists?(sibling_module_path)

        return
      end

      return {current_path, handler_reference} if find_function_def_line(lines, handler_reference)

      if import_info = import_modules[handler_reference]?
        import_path = import_info.first
        return {import_path, handler_reference} unless import_path.empty?
      end

      nil
    end

    private def clean_programmatic_handler_callee(expression : ::String) : ::String?
      reference = expression.strip.split("#", 2)[0].strip
      if match = reference.match(HANDLER_CALL_RE)
        return match[1]
      end
      return reference if reference.matches?(HANDLER_REF_RE)

      nil
    end

    private def clean_programmatic_handler_reference(expression : ::String) : ::String?
      reference = expression.strip.split("#", 2)[0].strip
      return reference if reference.matches?(HANDLER_REF_RE)

      nil
    end

    private def find_function_def_line(lines : Array(::String), function_name : ::String) : Int32?
      python_syntax(lines).first_function_row(function_name)
    end

    private def extract_fastapi_handler_params(codelines : Array(::String),
                                               def_line : Int32,
                                               route_path : ::String,
                                               handler_source : ::String,
                                               import_modules : Hash(::String, Tuple(::String, Int32)),
                                               handler_path : ::String,
                                               base_path : ::String,
                                               depth : Int32 = 0, factory : HandlerSite? = nil,
                                               signature : Array(FunctionParameter)? = nil,
                                               wire_names : Hash(::String, ::String)? = nil, side_effect : Bool = false) : Array(Param)
      params = [] of Param
      signature ||= parse_function_def(codelines, def_line).try(&.params)
      return params unless signature

      path_param_names = Noir::URLPath.names(route_path, Noir::URLPath::BRACE_CONVERTER).uniq!

      # A single plain Request has no body or dependency declarations.
      # Skip model inference only for a verified framework import.
      if !factory && !side_effect && signature.size == 1
        request = signature.first
        if request.type == "Request" && request.default.empty? && !request.name.in?("self", "cls") &&
           !path_param_names.includes?(request.name) && fastapi_request_type?("Request", codelines, require_import: true)
          if function = python_syntax(codelines).function_rows[def_line]?
            return asgi_request_inputs(python_syntax(codelines), function, request.name, starlette: false, path_keys: path_param_names)
          end
        end
      end

      # Each body occupies one slot. Only a lone, unembedded slot can be
      # replaced with top-level fields once the whole signature is known.
      bodies = Hash(Int32, Array(Param)).new
      if factory && handler_source.includes?("__signature__") && (override = python_syntax(codelines).factory_signature(def_line))
        signature = override.map { |p| FunctionParameter.new(p.name, p.type, p.default) }
      end
      signature.each do |param|
        # A variadic placeholder on a returned closure is not a literal
        # query key. The factory can supply its signature at runtime.
        next if factory && param.name.starts_with?('*')
        next if param.name == "*" || path_param_names.includes?(param.name)
        next if param.name.in?(%w[self cls])
        next if param.type == "WebSocket"
        if body = factory.try(&.bodies[param.name]?)
          fields = [] of Param
          if file = body.path
            fields = find_base_model_params(read_file_content(file), body.model, param.name, path: file, base_path: base_path)
            if excluded = body.excluded
              fields.reject!(&.name.==(excluded))
              fields.map! do |field|
                field.required = true
                field.value = ""
                field
              end
            end
          end
          bodies[params.size] = fields.empty? ? [opaque_model_body(param.type)] : fields
          params << Param.new(param.name, "", "json")
          next
        end
        if dependency = factory.try(&.dependencies[param.name]?)
          file, row = dependency
          code = read_file_content(file)
          imports = find_fastapi_imported_modules(base_path, file, code)
          params.concat(extract_fastapi_handler_params(dependency_lines(file, code), row, route_path, code, imports, file, base_path, depth + 1))
          next
        end
        source, path = handler_source, handler_path
        dependency_row = def_line
        expanded_annotation = false
        receiver, _, attribute = param.type.rpartition('.')
        binding = receiver.empty? ? attribute : receiver
        if depth < 3 && (VAR_NAME_FULL_RE.matches?(param.type) || QUALIFIED_NAME_RE.matches?(param.type)) &&
           (import_modules.has_key?(binding) || source.includes?("Annotated") || source.includes?("import *")) &&
           (alias_site = annotated_alias(param.type, source, path, base_path))
          expanded_annotation = true
          expression, source, path, dependency_row = alias_site
          param = FunctionParameter.new(param.name, expression, param.default)
        end
        # `Depends()` on a password-flow form model reads the two
        # `application/x-www-form-urlencoded` fields the client must send.
        if param.type.includes?("OAuth2PasswordRequestForm")
          params << Param.new("username", "", "form") << Param.new("password", "", "form")
          next
        end
        # `x: Model = Depends()` / `Depends(Model)`: FastAPI calls the
        # class, so its `__init__` parameters (or, for a Pydantic model, its
        # fields as query parameters) are what the request carries.
        if (dep_class = fastapi_class_dependency(param)) && depth < 3 &&
           (site = model_site(dep_class, source, path, base_path))
          params.concat(class_dependency_params(dep_class, site, base_path, depth))
          next
        end
        if fastapi_dependency_param?(param)
          # A dependency function's own parameters are request parameters
          # too: FastAPI resolves them for the route.
          params.concat(dependency_function_params(param, route_path, source, path, base_path, depth, dependency_row)) if depth < 3
          next
        end

        # Defaults live in the handler's module even when the annotation
        # came from an imported Annotated alias.
        param_type = nil
        alias_syntax = nil
        alias_row = def_line
        if param.default.matches?(VAR_NAME_FULL_RE) && !param.default.in?("None", "True", "False") &&
           (marker = parameter_default(param.default, python_syntax(codelines), def_line, handler_source, handler_path, base_path))
          alias_syntax = marker.syntax
          alias_row = marker.binding.row
          param = FunctionParameter.new(param.name, param.type, marker.binding.value)
          # A named dependency default is an injection, even when the
          # handler has no type annotation. Resolve it where it was built.
          if marker.name.in?("Depends", "Security")
            if depth < 3
              params.concat(dependency_function_params(param, route_path, marker.source, marker.path, base_path, depth, alias_row))
            end
            next
          end
          # The declaration decides the location, even if its description
          # mentions a different kind of parameter.
          param_type = infer_parameter_type(marker.name + "(")
        elsif !param.default.empty?
          param_type = infer_parameter_type(param.default)
        end
        default_value = return_literal_value(param.default)
        if param_type.nil? && !param.type.empty?
          # `payload: dict[str, Any]` / `tags: list[str]` with no `Query()`
          # is a body field: only the outer type decides, not its `str`.
          if fastapi_peeled_type(param.type).try(&.matches?(BODY_CONTAINER_TYPE_RE)) && !param.type.matches?(LOCATION_MARKER_RE)
            param_type = "json"
          else
            param_type = param.type
            param_type = param_type.split("Annotated[", 2)[-1].split(",", 2)[-1] if param_type.includes?("Annotated[")
            param_type = param_type.split("Union[", 2)[-1] if param_type.includes?("Union[")
            param_type = infer_parameter_type(param_type, true)
          end
        else
          param_type = "query" if param_type.nil?
        end

        model = fastapi_model_name(param.type, qualified: true)

        # `q: Annotated[FilterModel, Query()]` (likewise `Header()` /
        # `Cookie()` / `Form()`): a parameter model, whose fields each
        # arrive there.
        if model && (location = param_type) && location.in?(%w[query header cookie form]) && !fastapi_param_declaration(param).empty?
          convert = location == "header" && !fastapi_param_declaration(param).matches?(NO_CONVERT_UNDERSCORES_RE)
          fields = model_params_for(model, param.name, source, path, base_path, location, convert)
          unless fields.empty?
            params.concat(fields)
            next
          end
        end

        fields = [] of Param
        if param_type.nil? && model && fastapi_request_type?(model, codelines)
          syntax = python_syntax(codelines)
          if function = syntax.function_rows[def_line]?
            reads = asgi_request_inputs(syntax, function, param.name, starlette: false, path_keys: path_param_names)
            if side_effect && !reads.empty?
              key = {handler_path, def_line, param.name}
              logging = @logging_dependencies.fetch(key) do
                observer = Noir::PythonLoggingDependency.new(syntax, function, param.name)
                Noir::ExtractionResultCache.store_capped(@logging_dependencies, key, observer.logging_only?(codelines))
              end
              if logging
                evidence = Tag.new("logging-only", "Read by a logging dependency", "python_fastapi", path: handler_path, line: def_line + 1)
                reads.each { |read| read.add_tag(evidence) if read.param_type.in?("query", "header", "cookie") }
              end
            end
            params.concat(reads)
          end
          next
        elsif (param_type.nil? || param_type == "json") && fastapi_peeled_type(param.type).try(&.matches?(DICT_BODY_TYPE_RE))
          param_type = "json"
          if block = parse_code_block(codelines[def_line..])
            fields = find_dictionary_params(block, FunctionParameter.new(param.name, "dict", param.default))
          end
        elsif model && (param_type.nil? || param_type == "json")
          fields = model_params_for(model, param.name, source, path, base_path)
          if fields.any? { |field| field.param_type == "json" }
            param_type = "json"
          elsif !fields.empty? && param_type.nil?
            params.concat(fields) # A string Enum is a query parameter.
            next
          elsif unresolved_body_model?(model, source, path, base_path)
            param_type = "json"
            fields = [opaque_model_body(model)]
          elsif param_type.nil?
            next unless fastapi_query_value_type?(model, source, path, base_path)
            param_type = "query"
          else
            fields.clear
          end
        elsif param_type.nil?
          if peeled = fastapi_peeled_type(param.type)
            next unless peeled.matches?(QUERY_VALUE_TYPE_RE)
            param_type = "query"
          else
            # An unclassified union may include a body model.
            param_type = "json"
            fields = [opaque_model_body(param.type)]
          end
        end

        if !wire_names.try(&.has_key?(param.name)) && (param.default.includes?("alias") || (!expanded_annotation && param.type.includes?("alias")))
          alias_syntax ||= python_syntax(codelines)
        end
        wire_name = wire_names.try(&.[param.name]?) || fastapi_wire_name(param, param_type, alias_syntax, alias_row)
        result = Param.new(wire_name, default_value, param_type)
        if param_type == "json"
          embedded = fastapi_param_declaration(param).matches?(BODY_EMBED_RE)
          bodies[params.size] = embedded ? [] of Param : fields
          if fields.any? { |field| field.schema || !field.required.nil? }
            result.schema = ParamSchema.new("object", properties: fields)
          end
        end
        result.schema ||= fastapi_annotation_schema(param.type, source, path, base_path, [] of Tuple(::String?, ::String))
        result.required = python_input_required(param.default) if result.schema
        params << result
      end

      if bodies.size == 1 && params.none? { |param| param.param_type == "form" }
        index, fields = bodies.first
        params[index, 1] = fields unless fields.empty?
      end
      params
    end

    NON_BODY_MODULES = %w[typing typing_extensions uuid datetime decimal enum pathlib ipaddress fastapi starlette pydantic]
    # Classes FastAPI injects instead of reading from the request.
    INJECTED_TYPES      = %w[Request Response BackgroundTasks SecurityScopes HTTPConnection WebSocket]
    ENUM_BASE_RE        = /(?:\A|\.)(?:\w*Enum|IntFlag|Flag)\z/
    QUERY_VALUE_TYPE_RE = /\A(?:(?:typing(?:_extensions)?\.)?Literal\[|(?:pydantic\.)?con(?:int|float|str|decimal|date|bytes)\()/

    @query_value_types = Hash(Tuple(::String, ::String, ::String), Bool).new

    # Whether a model-less annotation that yields no body fields is a value
    # FastAPI reads from the query: an unresolved name (`UUID`, `date`,
    # `PositiveInt`, a stdlib-qualified `datetime.date`) or a project Enum.
    # Enum detection checks direct base names. Indirect inheritance through a project class is
    # unsupported.
    private def fastapi_query_value_type?(model : ::String, source : ::String, path : ::String, base_path : ::String) : Bool
      @query_value_types.fetch({model, path, base_path}) do
        receiver, _, name = model.rpartition('.')
        @query_value_types[{model, path, base_path}] = if INJECTED_TYPES.includes?(name)
                                                         false
                                                       elsif resolved = resolve_model_reference(model, source, path, base_path)
                                                         class_name, class_source, _ = resolved
                                                         header = class_source.match(/^[ \t]*class[ \t]+#{Regex.escape(class_name)}[ \t]*\(([^)]*)\)/m)
                                                         !!header && split_python_top_level(header[1], ',').any?(&.strip.matches?(ENUM_BASE_RE))
                                                       else
                                                         receiver.empty? || NON_BODY_MODULES.includes?(receiver.split('.').first)
                                                       end
      end
    end

    @imported_packages = Hash(::String, Hash(::String, ::String)).new

    # Names as bound in the handler module, including imports whose files
    # are outside the scan. A relative import belongs to the project.
    private def imported_packages(path : ::String, source : ::String) : Hash(::String, ::String)
      @imported_packages[path] ||= begin
        packages = Hash(::String, ::String).new
        Noir::ImportGraph::Python.each_import_statement(source) do |from, names|
          names.split(',').each do |spec|
            original, _, renamed = spec.strip.partition(/\s+as\s+/)
            next if original.empty? || original == "*"
            local = renamed.empty? ? original : renamed
            packages[local] = (from.empty? ? original : from).split('.').first
          end
        end
        packages
      end
    end

    private def unresolved_body_model?(model : ::String, source : ::String, path : ::String,
                                       base_path : ::String) : Bool
      if resolve_model_reference(model, source, path, base_path)
        return !fastapi_query_value_type?(model, source, path, base_path)
      end
      receiver, _, name = model.rpartition('.')
      return false if INJECTED_TYPES.includes?(name)
      packages = imported_packages(path, source)
      if package = packages[receiver.empty? ? name : receiver]?
        return !NON_BODY_MODULES.includes?(package)
      end
      # An unavailable class annotation can also come from a star import.
      name.matches?(/\A[A-Z]/) && !NON_BODY_MODULES.includes?(receiver.split('.').first)
    end

    private def opaque_model_body(model : ::String) : Param
      Param.new("body", "", "json").tap do |body|
        body.add_tag(Tag.new("unresolved", "Could not resolve body fields for #{model}", "analyzer"))
      end
    end

    private def fastapi_dependency_param?(param : FunctionParameter) : Bool
      fastapi_dependency_expression?(param.default) ||
        fastapi_dependency_expression?(param.type)
    end

    private def fastapi_dependency_expression?(expression : ::String) : Bool
      expression.includes?("Depends(") || expression.includes?("Security(")
    end

    private def top_level_keyword_argument?(arg : ::String) : Bool
      !!arg.match(/^[A-Za-z_][A-Za-z0-9_]*\s*=/)
    end

    private def split_python_arguments(args : ::String) : Array(::String)
      split_python_top_level(args, ',')
    end

    private def split_python_expression(expression : ::String, delimiter : Char) : Array(::String)?
      parts = split_python_top_level(expression, delimiter)
      return if parts.size <= 1
      parts
    end

    # This marker only travels inside a prefix expression (including + and
    # f-strings). Strip it before joining URLs or comparing router mounts.
    ENV_DEFAULT = "\u{FDD2}"

    @prefix_declarations = Hash(::String, Noir::PythonDeclarations::Scope).new

    # Follow assignments at the point where their RHS was evaluated.
    # In particular, neither a sibling function nor a later reassignment
    # can change an already registered prefix.
    private def resolve_prefix_reference(expr, source, import_modules, site, depth) : ::String?
      root = expr.match(/\A([A-Za-z_]\w*)/).try(&.[1]) || return
      syntax = Noir::PythonSourceIndex.parse(source)
      binding = syntax.visible_binding(root, site.scope, site.row)
      return if binding == :unknown
      if binding.is_a?(Noir::PythonSourceIndex::Assignment)
        if expr == root
          return resolve_string_expression(binding.value, source, import_modules, depth + 1, binding)
        end
        if expr.matches?(/\A\w+\.\w+\z/) && binding.value.matches?(/\A\w+(?:\(\s*\))?\z/)
          return resolve_string_expression("#{binding.value}.#{expr.partition('.')[2]}", source, import_modules, depth + 1, binding)
        end
        return
      end

      imported = binding.as?(Noir::PythonSourceIndex::Import)
      if expr.includes?('(')
        if imported
          expanded = "#{imported.target}#{expr.lchop(root)}"
          if value = Noir::PythonDeclarations.environment_default(expanded)
            return "#{ENV_DEFAULT}#{value}"
          end
        end
        if match = expr.match(/\A(\w+)\(\s*\)\.(\w+)\z/)
          return settings_provider_default(source, import_modules, root, match[2], depth, imported)
        end
        return environment_attribute(source, expr) if binding.is_a?(Noir::PythonSourceIndex::Declaration) && expr == "#{root}()"
        return
      end
      resolve_constant_value(expr, import_modules, prefix: true, source: source) if imported
    end

    private def settings_provider_default(source, import_modules, provider, field, depth, imported) : ::String?
      if imported
        path = import_modules[provider]?.try(&.first) || return
        return unless File.file?(path)
        return resolve_attribute_from_file(path, field, imported.target.split('.').last, depth + 1, prefix: true)
      end
      declarations = @prefix_declarations[source] ||= Noir::PythonDeclarations.parse(source)
      klass = declarations.settings_class(provider) || provider
      if imported = import_modules[klass]?
        path = imported.first
        return unless File.file?(path)
        return class_environment_attribute(read_file_content(path), klass, field)
      end
      class_environment_attribute(source, klass, field)
    end

    private def environment_attribute(source, expression, module_member = false) : ::String?
      return unless source.includes?("getenv") || source.includes?("environ") || source.includes?("BaseSettings")
      scope = @prefix_declarations[source] ||= Noir::PythonDeclarations.parse(source)
      scope.environment_attribute(expression, module_member).try { |value| "#{ENV_DEFAULT}#{value}" }
    end

    private def class_environment_attribute(source, class_name, name) : ::String?
      scope = @prefix_declarations[source] ||= Noir::PythonDeclarations.parse(source)
      scope.class_environment_default(class_name, name).try { |value| "#{ENV_DEFAULT}#{value}" }
    end

    private def router_prefix(expression, source, import_modules, site : PrefixSite?, keep_leading_literal = false) : Router
      if value = resolve_string_expression(expression, source, import_modules, site: site)
        return Router.new(value) unless value.includes?(ENV_DEFAULT)
        path = value.gsub(ENV_DEFAULT, "")
        return Router.new(path, guessed: true) if path.empty? || path.starts_with?('/')
      end
      tail = unread_prefix_tail(expression, source, import_modules)
      tail ||= expression.match(/^['"]([^'"]*)['"]/).try(&.[1]) if keep_leading_literal
      Router.new("#{Router::UNREAD_PREFIX}#{tail}")
    end

    # Only retain a final slash-rooted literal when every earlier operand is
    # unread. This leaves a literal followed by a runtime value unchanged.
    # Only `+` concatenation and simple f-string suffixes are resolved.
    private def unread_prefix_tail(expression : ::String,
                                   source : ::String,
                                   import_modules : Hash(::String, Tuple(::String, Int32))) : ::String?
      if parts = split_python_expression(expression, '+')
        tail = string_prefix_literal(parts.last) || f_string_prefix_tail(parts.last)
        return unless tail && tail.starts_with?('/')
        return unless parts[0...-1].all? { |part| unread_prefix_operand?(part, source, import_modules) }
        return tail
      end

      f_string_prefix_tail(expression)
    end

    private def string_prefix_literal(expression : ::String) : ::String?
      expression.strip.match(/^([rRuU]*)['"]([^'"]*)['"]$/).try(&.[2])
    end

    private def f_string_prefix_tail(expression : ::String) : ::String?
      match = expression.strip.match(/^([rRuUfF]*)(['"])(.*)(['"])$/)
      return unless match && match[1].downcase.includes?('f') && match[2] == match[4]

      match[3].match(/\A(?:\{[^{}]+\})+(\/[^{}]*)\z/).try(&.[1])
    end

    private def unread_prefix_operand?(expression : ::String,
                                       source : ::String,
                                       import_modules : Hash(::String, Tuple(::String, Int32)),
                                       depth : Int32 = 0) : Bool
      return false if depth > 4
      expr = expression.strip
      return false if resolve_string_expression(expr, source, import_modules)
      if parts = split_python_expression(expr, '+')
        return parts.all? { |part| unread_prefix_operand?(part, source, import_modules, depth + 1) }
      end
      if match = expr.match(/^([rRuUfF]*)(['"])(.*)(['"])$/)
        return match[3].starts_with?("{") if match[1].downcase.includes?('f') && match[2] == match[4]
        return false
      end
      !!expr.match(/^(?:[A-Za-z_]\w*(?:\.[A-Za-z_]\w*)*(?:\[[^\]]+\])?|[A-Za-z_]\w*(?:\.[A-Za-z_]\w*)*\s*\()/)
    end

    private def mark_router_resolution(endpoint : Endpoint, router : Router, registration : Registration) : Endpoint
      endpoint.mark_resolution("registration") if router.registration_unknown? || registration.branch.conditional?
      if router.prefix_unresolved?
        endpoint.mark_resolution("prefix")
      elsif router.guessed?
        endpoint.mark_resolution("prefix", Endpoint::RESOLUTION_HEURISTIC)
      end
      endpoint
    end

    # Delegates to the shared splitter. `Rules::SHARED_DEPTH_RAW`, not
    # `Rules::PYTHON`: this loop counted `(`, `[` and `{` on ONE depth
    # counter, which is observable on the unbalanced fragments the route
    # regexes actually hand it. The two wrappers above stay local — the
    # `nil`-on-single-part contract of `split_python_expression` is a FastAPI
    # call-site convention, not a splitting rule.
    private def split_python_top_level(input : ::String, delimiter : Char) : Array(::String)
      Noir::TopLevelSplit.split(input, delimiter, Noir::TopLevelSplit::Rules::SHARED_DEPTH_RAW)
    end

    # The Python identifier a FastAPI handler declares is not always the name
    # the client sends. Two rules rewrite it, and Noir honored neither:
    #
    #   * `alias=` overrides the name outright, for every parameter class
    #     (`Header`, `Query`, `Cookie`, `Form`, `File`, `Body`, `Path`).
    #   * `Header` — and only `Header` — additionally maps `_` to `-`, because
    #     an HTTP header name can't carry an underscore in most stacks. That
    #     is `convert_underscores`, and it defaults to **True**; passing
    #     `convert_underscores=False` is what opts back out.
    #
    # Reporting the identifier verbatim is not a cosmetic mismatch: it is the
    # name Noir hands to the next stage. `-f curl` emitted `-H 'x_token: '`
    # for `x_token: str = Header(None)`, a header the app reads as nothing,
    # and a DAST tool importing the OpenAPI doc probed `?q_name=` for a
    # parameter the app only accepts as `q-name`.
    FASTAPI_PARAM_CLASS_RE    = /\b(?:Header|Query|Cookie|Path|Body|Form|File)\s*\(/
    NO_CONVERT_UNDERSCORES_RE = /\bconvert_underscores\s*=\s*False\b/

    # `param_type` is Noir's resolved slot ("header", "query", ...), which is
    # what decides whether the underscore rule applies; the declaration text
    # is whichever of the default value or the annotation actually carries the
    # `Header(...)` / `Query(...)` call, since `Annotated[str, Header()]` puts
    # it in the annotation and `= Header()` puts it in the default.
    private def fastapi_wire_name(param : FunctionParameter, param_type : ::String,
                                  syntax : Noir::PythonSourceIndex?, row : Int32) : ::String
      declaration = fastapi_param_declaration(param)
      return param.name if declaration.empty?

      if explicit = Helper.declared_alias(declaration)
        return explicit
      end
      if syntax && declaration.includes?("alias") && (constant = parameter_alias(declaration, syntax, row))
        return constant
      end

      return param.name unless param_type == "header"
      return param.name if declaration.matches?(NO_CONVERT_UNDERSCORES_RE)
      param.name.tr("_", "-")
    end

    # Gated on an actual parameter-class call so a plain default that merely
    # contains the text `alias=` (`mode: str = "alias=1"`) is left alone.
    private def fastapi_param_declaration(param : FunctionParameter) : ::String
      return param.default if param.default.matches?(FASTAPI_PARAM_CLASS_RE)
      return param.type if param.type.matches?(FASTAPI_PARAM_CLASS_RE)
      ""
    end

    # Inspect the field default and top-level Annotated metadata. A Field
    # on a nested type does not rename the containing attribute.
    private def model_field_alias(field : FunctionParameter) : ::String?
      if field.default.matches?(/\A(?:[\w.]+\.)?(?:Field|Header)\s*\(/)
        if name = Helper.declared_alias(field.default)
          return name
        end
      end
      return unless field.type.includes?("alias") && (hint = field.type.match(/\A(?:typing(?:_extensions)?\.)?Annotated\[(.*)\]\z/m))
      split_python_top_level(hint[1], ',').skip(1).reverse_each do |part|
        next unless part.strip.matches?(/\A(?:[\w.]+\.)?(?:Field|Header)\s*\(/)
        if name = Helper.declared_alias(part)
          return name
        end
      end
      nil
    end

    # Infers the type of the parameter based on its default value or type annotation
    def infer_parameter_type(data : ::String, is_param_type = false) : ::String?
      # Whole names only: a `SigninForm` / `SearchQuery` model is a body,
      # not `Form()` / `Query()`.
      if data.matches?(/\bCookie\b/)
        "cookie"
      elsif data.matches?(/\bHeader\b/)
        "header"
      elsif data.matches?(/\bBody\b/)
        "json"
      elsif data.matches?(/\b(?:Form|File|UploadFile)\b/)
        "form"
      elsif data.matches?(/\bQuery\b/)
        "query"
      elsif data.matches?(/\bWebSocket\b/)
        "websocket"
      elsif data.matches?(/\bPath\s*\(/)
        "path"
      elsif is_param_type
        # default variable type
        # Whole names only: `CreateUserRegistration` is not a `str`.
        "query" if data.matches?(SCALAR_TYPE_RE)
      end
    end

    BODY_EMBED_RE         = /\bembed\s*=\s*True\b/
    MODEL_TYPE_WRAPPER_RE = /^(?:typing\.)?(Optional|Annotated|Union)\[(.*)\]$/m
    MODEL_FIELD_LINE_RE   = /^[A-Za-z]\w*\s*:/

    private def fastapi_request_type?(model : ::String, lines : Array(::String), *, require_import = false) : Bool
      root, _, tail = model.partition('.')
      binding = python_syntax(lines).unique_module_binding(root)
      # Keep the conventional bare name in partial sources. A local
      # Pydantic class named Request must still go through model lookup.
      return !require_import && model == "Request" unless binding
      return false unless binding.is_a?(Noir::PythonSourceIndex::Import)
      target = tail.empty? ? binding.target : "#{binding.target}.#{tail}"
      target.in?("fastapi.Request", "fastapi.requests.Request", "starlette.requests.Request")
    end

    # The class a parameter annotation names once `Optional[...]`,
    # `Union[X, None]`, `X | None` and `Annotated[X, ...]` are peeled off;
    # nil when what is left is not a bare identifier (with `qualified`,
    # nor a module-qualified one such as `schemas.Item`).
    private def fastapi_model_name(type : ::String, qualified : Bool = false) : ::String?
      fastapi_peeled_type(type).try do |peeled|
        peeled if VAR_NAME_FULL_RE.matches?(peeled) || (qualified && QUALIFIED_NAME_RE.matches?(peeled))
      end
    end

    # The annotation with `Optional[...]`, `Union[X, None]`, `X | None` and
    # `Annotated[X, ...]` peeled off; nil for a union of several types.
    private def fastapi_peeled_type(type : ::String) : ::String?
      type = type.strip
      loop do
        if match = type.match(MODEL_TYPE_WRAPPER_RE)
          args = split_python_top_level(match[2], ',').map(&.strip).reject(&.empty?)
          args = args.first(1) if match[1] == "Annotated"
          args = args.reject { |arg| arg == "None" }
          return unless args.size == 1
          type = args.first
        elsif type.includes?('|')
          args = split_python_top_level(type, '|').map(&.strip).reject { |arg| arg == "None" }
          # `list[A | B]` has its `|` inside brackets: the split hands the
          # same text back, which is not a bare name and would loop forever.
          return unless args.size == 1 && args.first != type
          type = args.first
        else
          break
        end
      end
      type
    end

    # Memoised per file: a module with many routes resolves the same model
    # once per route, and each resolution scans the whole module. Copies are
    # handed out because a param's tag list is shared between copies.
    @model_params_memo = Hash(Tuple(::String, ::String, ::String, ::String, ::String, Bool), Array(Param)).new

    private def model_params_for(model : ::String, param_name : ::String, source : ::String,
                                 path : ::String, base_path : ::String, location : ::String = "json", convert = false) : Array(Param)
      fields = @model_params_memo[{model, param_name, path, base_path, location, convert}] ||= begin
        if resolved = resolve_model_reference(model, source, path, base_path)
          class_name, class_source, class_path = resolved
          find_base_model_params(class_source, class_name, param_name, path: class_path, base_path: base_path, location: location, convert_headers: convert)
        elsif location == "json"
          package_model_fields(model, param_name, source, path)
        else
          [] of Param
        end
      end
      fields.map(&.detached_copy)
    end

    # When several unrelated roots can supply the import, keep the union
    # of their fields and mark only the claims the definitions disagree on.
    private def package_model_fields(model : ::String, param_name : ::String, source : ::String, path : ::String) : Array(Param)
      receiver, _, attribute = model.rpartition('.')
      local = receiver.empty? ? model : receiver
      package = imported_packages(path, source)[local]? || return [] of Param
      candidates = [] of Array(Param)
      roots_for_package(package, path, allow_ambiguous: true).each do |root|
        symbol = Noir::ImportGraph::Python.find_imported_symbols(root, path, source)[local]?
        next unless symbol
        file, original = symbol
        name = receiver.empty? ? original : attribute
        next if name.empty? || (!receiver.empty? && !original.empty?)
        next unless site = model_site(name, read_file_content(file), file, root)
        fields = find_base_model_params(site[0], name, param_name, path: site[1], base_path: root)
        return fields if Noir::PathScope.under_root?(path, root)
        candidates << fields
      end
      return candidates.first if candidates.size == 1

      candidates.flatten.group_by { |field| {field.name, field.param_type} }.map do |_, variants|
        field = variants.first
        defaults_differ = variants.any? { |variant| variant.value != field.value }
        if variants.size < candidates.size || defaults_differ
          field.value = "" if defaults_differ
          field.add_tag(Tag.new("unresolved", "Candidate definitions of #{model} differ on this field", "analyzer"))
        end
        field
      end
    end

    QUALIFIED_NAME_RE = /^#{PYTHON_VAR_NAME_REGEX}(?:\.#{PYTHON_VAR_NAME_REGEX})+$/

    # `{class name, source, file}` for a model as `path` names it: a bare
    # name, an import alias (`from .base import Item as BaseItem`), or a
    # module-qualified name (`schemas.Item`, `import app.schemas as s` then
    # `s.Item`). A generic subscript (`Page[Item]`) is dropped.
    @model_references = Hash(Tuple(::String, ::String, ::String), Tuple(::String, ::String, ::String)?).new

    # Memoised per file like `model_params_for`.
    private def resolve_model_reference(reference : ::String, source : ::String, path : ::String,
                                        base_path : ::String) : Tuple(::String, ::String, ::String)?
      @model_references.fetch({reference, path, base_path}) do
        @model_references[{reference, path, base_path}] = uncached_model_reference(reference, source, path, base_path)
      end
    end

    private def uncached_model_reference(reference : ::String, source : ::String, path : ::String,
                                         base_path : ::String) : Tuple(::String, ::String, ::String)?
      name = reference.strip.sub(/\[.*\]\z/m, "").strip
      if VAR_NAME_FULL_RE.matches?(name)
        if site = model_site(name, source, path, base_path)
          return {name, site[0], site[1]}
        end
      elsif !QUALIFIED_NAME_RE.matches?(name)
        return
      end

      receiver, _, attribute = name.rpartition('.')
      [base_path, File.dirname(path)].uniq!.each do |root|
        symbol = Noir::ImportGraph::Python.find_imported_symbols(root, path, source)[receiver.empty? ? name : receiver]?
        next if symbol.nil? || symbol[0].empty? || symbol[0] == path
        # A bare name must be an alias of another class; a qualified one
        # must start at a module.
        class_name = receiver.empty? ? symbol[1] : (symbol[1].empty? ? attribute : nil)
        next if class_name.nil? || class_name.empty? || (receiver.empty? && class_name == name)
        if site = model_site(class_name, read_file_content(symbol[0]), symbol[0], base_path)
          return {class_name, site[0], site[1]}
        end
      end
      nil
    end

    SCALAR_TYPE_RE = /\b(?:str|int|float|bool|EmailStr)\b/
    # A bare `dict` keeps reading the keys the handler takes from it.
    BODY_CONTAINER_TYPE_RE = /\A(?:typing\.)?(?:dict\[|(?:Dict|list|List|set|Set|frozenset|FrozenSet|tuple|Tuple|Sequence)(?:\[|\z))/
    DICT_BODY_TYPE_RE      = /\A(?:typing\.)?(?:dict|Dict)(?:\[|\z)/
    LOCATION_MARKER_RE     = /\b(?:Query|Header|Cookie|Body|Form|File|UploadFile|Path|WebSocket|Depends|Security)\b/
    STAR_IMPORT_RE         = /^from\s+([\w.]+)\s+import\s+\*/m
    ALIAS_GENERATOR_RE     = /\balias_generator\s*=\s*([\w.]+)/
    DEPENDS_EMPTY_RE       = /\bDepends\s*\(\s*\)/
    DEPENDS_CLASS_RE       = /\bDepends\s*\(\s*([A-Z]\w*)\s*\)/
    INIT_DEF_RE            = /^\s+(?:async\s+)?def\s+__init__\s*\(/

    # `{source, file}` declaring `class model`, as named from `path`: the
    # same file, else the module it is imported from, following package
    # re-exports (`from .auth import Model`, `from .auth import *` in an
    # `__init__.py`).
    #
    # With `function`, the same for a top-level `def model`.
    private def model_site(model : ::String, source : ::String, path : ::String, base_path : ::String,
                           depth : Int32 = 0, function : Bool = false, defined : Regex? = nil) : Tuple(::String, ::String)?
      escaped = Regex.escape(model)
      defined ||= function ? /^(?:async\s+)?def\s+#{escaped}\s*\(/m : /^\s*class\s+#{escaped}\s*[(:]/m
      return {source, path} if source.matches?(defined)
      return if depth > 5
      if (info = fastapi_import(model, path, source, base_path)) && info[0] != path
        return model_site(model, read_file_content(info[0]), info[0], base_path, depth + 1, function, defined)
      end
      source.scan(STAR_IMPORT_RE) do |m|
        target = Noir::ImportGraph::Python.find_imported_symbols(base_path, path, "from #{m[1]} import #{model}")[model]?
        next if target.nil? || target[0].empty? || target[0] == path
        if found = model_site(model, read_file_content(target[0]), target[0], base_path, depth + 1, function, defined)
          return found
        end
      end
      # A dependency defined inside an app factory (`def create_app():`).
      # A nested function matches by name anywhere in the route's file, regardless of its enclosing
      # scope.
      return {source, path} if function && depth == 0 && source.matches?(/^\s+(?:async\s+)?def\s+#{escaped}\s*\(/m)
      nil
    end

    @annotated_aliases = Hash(Tuple(::String, ::String), Tuple(::String, ::String, ::String, Int32)?).new

    private record ParameterDefault, name : ::String, binding : Noir::PythonSourceIndex::Assignment,
      syntax : Noir::PythonSourceIndex, source : ::String, path : ::String

    private def module_assignment(name : ::String, syntax : Noir::PythonSourceIndex, row : Int32) : Noir::PythonSourceIndex::Assignment?
      bindings = syntax.assignments.select { |item| !item.scope && item.row < row && item.name == name }
      return if bindings.size != 1 || bindings.first.conditional
      return if syntax.imports.any? { |item| !item.scope && item.row < row && item.name == name }
      return if syntax.functions.any? { |fn| !fn.scope && fn.row < row && fn.name == name }
      return if syntax.classes.any? { |klass| !klass.scope && klass.row < row && klass.name == name }
      bindings.first
    end

    # Cookie(alias=COOKIE_NAME) captures the name when the marker is built.
    # Only read a keyword directly on the marker, never a nested call.
    private def parameter_alias(declaration : ::String, syntax : Noir::PythonSourceIndex, row : Int32) : ::String?
      calls = Noir::PythonSourceIndex.parse(declaration).calls.select do |call|
        !call.parent && call.receiver.empty? && call.name.in?("Query", "Header", "Cookie", "Path", "Body", "Form", "File")
      end
      return unless calls.size == 1
      args = calls.first.args
      arg = args.find(&.keyword.==("validation_alias")) || args.find(&.keyword.==("alias"))
      return unless arg && arg.kind == "identifier"
      module_assignment(arg.value, syntax, row).try(&.literal).try(&.presence)
    end

    # `limit: int = PageSize` evaluates PageSize when the def executes.
    # Follow one explicit import and only an unambiguous module binding.
    private def parameter_default(name : ::String, syntax : Noir::PythonSourceIndex, row : Int32,
                                  source : ::String, path : ::String, base_path : ::String) : ParameterDefault?
      imports = syntax.imports.select { |item| !item.scope && item.row < row && item.name == name }
      if imports.size == 1
        return unless imports.first.branch.always?
        return if syntax.assignments.any? { |item| !item.scope && item.row < row && item.name == name }
        file, _ = fastapi_import(name, path, source, base_path) || return
        return if file == path
        name = imports.first.target.rpartition('.').last
        path = file
        source = read_file_content(file)
        syntax = Noir::PythonSourceIndex.parse(source)
        row = Int32::MAX
      elsif !imports.empty?
        return
      end
      binding = module_assignment(name, syntax, row) || return
      return unless binding.kind == "call"
      match = binding.value.match(/\A(Query|Header|Cookie|Path|Body|Form|File|Depends|Security)\s*\(/) || return
      marker = match[1]
      providers = syntax.imports.select { |item| !item.scope && item.row < binding.row && item.name == marker }
      return unless providers.size == 1 && providers.first.branch.always? && providers.first.target.in?("fastapi.#{marker}", "fastapi.params.#{marker}")
      return if syntax.assignments.any? { |item| !item.scope && item.row < binding.row && item.name == marker }
      return if syntax.functions.any? { |fn| !fn.scope && fn.row < binding.row && fn.name == marker }
      return if syntax.classes.any? { |klass| !klass.scope && klass.row < binding.row && klass.name == marker }
      ParameterDefault.new(marker, binding, syntax, source, path)
    end

    # The `Annotated[...]` expression a module-level alias names
    # (`CommonParameters = Annotated[dict, Depends(f)]`, possibly over
    # several lines), with the source and path of the file assigning it,
    # followed through imports.
    private def annotated_alias(name : ::String, source : ::String, path : ::String,
                                base_path : ::String) : Tuple(::String, ::String, ::String, Int32)?
      @annotated_aliases.fetch({path, name}) do
        receiver, _, attribute = name.rpartition('.')
        unless receiver.empty?
          info = fastapi_import(receiver, path, source, base_path)
          return @annotated_aliases[{path, name}] = info.try do |file, _|
            annotated_alias(attribute, read_file_content(file), file, base_path)
          end
        end
        # The index already owns the complete RHS, including multiline
        # annotations. Avoid folding the full module again for each alias.
        @annotated_aliases[{path, name}] = annotated_binding(name, source, path, base_path)
      end
    end

    private def annotated_binding(name, source, path, base_path) : Tuple(::String, ::String, ::String, Int32)?
      binding = Noir::PythonSourceIndex.parse(source).visible_binding(name, nil, Int32::MAX)
      if binding.is_a?(Noir::PythonSourceIndex::Import) || (!binding && source.includes?("import *"))
        if binding.is_a?(Noir::PythonSourceIndex::Import)
          file, _ = fastapi_import(name, path, source, base_path) || return
          name = binding.target.rpartition('.').last
          source = read_file_content(file)
          path = file
        end
        defined = /^#{Regex.escape(name)}\s*(?::[^=\n]+)?=\s*(?:[A-Za-z_]\w*\.)?Annotated\s*\[/m
        source, path = model_site(name, source, path, base_path, defined: defined) || return
        binding = Noir::PythonSourceIndex.parse(source).visible_binding(name, nil, Int32::MAX)
      end
      return unless binding.is_a?(Noir::PythonSourceIndex::Assignment)
      return if binding.conditional
      return unless binding.value.matches?(/\A(?:[A-Za-z_]\w*\.)?Annotated\s*\[/)
      {binding.value, source, path, binding.row}
    end

    DEPENDS_CALLEE_RE = /\b(?:Depends|Security)\s*\(\s*(?:dependency\s*=\s*)?(#{PYTHON_VAR_NAME_REGEX}(?:\.#{PYTHON_VAR_NAME_REGEX})?)\s*[,)]/

    # The request parameters of the function a `Depends(func)` /
    # `Depends(module.func)` parameter calls, read from its definition.
    private def dependency_function_params(param : FunctionParameter, route_path : ::String, source : ::String,
                                           path : ::String, base_path : ::String, depth : Int32, row : Int32) : Array(Param)
      expression = fastapi_dependency_expression?(param.default) ? param.default : param.type
      if expression.matches?(DEPENDENCY_FACTORY_RE)
        return dependency_factory_params(expression, row, route_path, source, path, base_path, depth, handler_name: param.name)
      end
      callee = param.default.match(DEPENDS_CALLEE_RE).try(&.[1]) || param.type.match(DEPENDS_CALLEE_RE).try(&.[1])
      return [] of Param unless callee
      # Reuse the module index across routes. Parsing by source here hashes
      # the entire module for every parameter that uses Depends.
      syntax = python_syntax(dependency_lines(path, source))
      scope = syntax.function_rows[row]?.try(&.scope)
      marker = expression.match(/\b((?:\w+\.)?(?:Depends|Security))\s*\(/).try(&.[1])
      bound = !!(marker && dependency_marker?(syntax, marker, scope, row) && visible_dependency?(syntax, callee, scope, row))
      dependency_callee_params(callee, route_path, source, path, base_path, depth, bound)
    end

    private def dependency_marker?(syntax, marker, scope, row)
      syntax.import_target(marker, scope, row).in?("fastapi.Depends", "fastapi.params.Depends", "fastapi.Security", "fastapi.params.Security")
    end

    # A dependency value is captured where the marker is constructed.
    # A later assignment or a shadowing parameter cannot supply that value.
    private def visible_dependency?(syntax, callee, scope, row)
      head = callee.partition('.').first
      binding = syntax.visible_binding(head, scope, row)
      !!(binding && binding != :unknown && binding == syntax.unique_module_binding(head))
    end

    # Only propagate dependencies on the same module-level app or router.
    # A mount, include or unrelated app may have a different dependency list.
    private def constructor_dependencies?(syntax, call, name) : Bool
      return false if call.scope || !call.branch.always?
      return false unless syntax.import_target(call.callee, nil, call.row).in?(
                            "fastapi.FastAPI", "fastapi.applications.FastAPI", "fastapi.APIRouter", "fastapi.routing.APIRouter")
      binding = syntax.unique_module_binding(name)
      binding.is_a?(Noir::PythonSourceIndex::Assignment) && binding.kind == "call" &&
        binding.start_byte == call.start_byte && binding.value.bytesize == call.end_byte - call.start_byte
    end

    # Evaluate each inherited declaration in its own module, with the final URL.
    private def add_dependency_inputs(params, router, call, route_path, source, path, base_path, lines)
      unless call.name == "route"
        inherited = router.dependencies
        while site = inherited
          file = site.file
          code = file == path ? source : read_file_content(file)
          origin = file == path ? base_path : fastapi_base_path_for(file, @fastapi_project_roots)
          rows = file == path ? lines : dependency_lines(file, code)
          params.concat(decorator_dependency_params(site.call, route_path, code, file, origin, site.call.row, rows))
          inherited = site.parent
        end
        if !call.scope && (constructor = @constructor_deps[{path, call.receiver}]?) && constructor.row < call.row
          params.concat(decorator_dependency_params(constructor, route_path, source, path, base_path, constructor.row, lines))
        end
      end
      if call.keyword("dependencies")
        params.concat(decorator_dependency_params(call, route_path, source, path, base_path, call.row, lines))
      end
    end

    @last_dependency_list : Noir::PythonDependencyList?
    @dependency_lists = Hash(Tuple(::String, Int32, ::String), Array(Noir::PythonDependencyList::Entry)).new

    # FastAPI resolves each entry in `dependencies=[...]` like a
    # parameter's `Depends(...)`. An item may be a name bound to one in the
    # same file (`internal = Depends(require_internal)`).
    private def decorator_dependency_params(decorator : Registration, route_path : ::String, source : ::String,
                                            path : ::String, base_path : ::String, row : Int32, lines : Array(::String)) : Array(Param)
      params = [] of Param
      list = decorator.keyword("dependencies") || return params
      syntax = python_syntax(lines)
      # Every mounted endpoint may share a declaration, but its final
      # path can bind different names. Cache only unevaluated entries.
      key = {path, decorator.start_byte, list}
      entries = @dependency_lists.fetch(key) do
        resolver = @last_dependency_list
        unless resolver && resolver.index.same?(syntax)
          @last_dependency_list = resolver = Noir::PythonDependencyList.new(syntax)
        end
        Noir::ExtractionResultCache.store_capped(@dependency_lists, key, resolver.resolve(list, decorator.scope, row), 256)
      end
      entries.each do |entry|
        item = entry.expression
        strict = !decorator.definition_row || entry.row != row
        # Only a verified Depends used for its side effects is eligible.
        # Keep Security, value dependencies and unresolved markers intact.
        marker = item.match(/\A((?:\w+\.)?(?:Depends|Security))\s*\(/).try(&.[1])
        next unless marker
        verified = dependency_marker?(syntax, marker, entry.scope, entry.row)
        next if strict && !verified
        side_effect = verified && marker.ends_with?("Depends")
        if item.matches?(DEPENDENCY_FACTORY_RE)
          params.concat(dependency_factory_params(item, entry.row, route_path, source, path, base_path, 0, side_effect: side_effect))
          next
        end
        callee = item.match(DEPENDS_CALLEE_RE).try(&.[1])
        next unless callee
        # A factory-local dependency captures this function, even when
        # another factory (or the module) declares the same name. Do not
        # put a local signature in the module-level callee cache.
        if verified && entry.scope && !callee.includes?('.')
          local = syntax.visible_binding(callee, entry.scope, entry.row)
          if local.is_a?(Noir::PythonSourceIndex::Declaration) && local.scope && syntax.function_rows.has_key?(local.row)
            next if syntax.decorators.has_key?(local.row)
            imports = find_fastapi_imported_modules(base_path, path, source)
            params.concat(extract_fastapi_handler_params(lines, local.row, route_path, source, imports, path, base_path, 1, side_effect: side_effect))
            next
          end
        end
        bound = verified && visible_dependency?(syntax, callee, entry.scope, entry.row)
        next if strict && !bound
        params.concat(dependency_callee_params(callee, route_path, source, path, base_path, 0, bound, side_effect: side_effect))
      end
      params
    end

    # Keep unverified uses separate from calls that can bind an instance.
    @dependency_params_memo = Hash(Tuple(::String, ::String, ::String, Int32, Array(::String), Bool, Bool), Array(Param)).new

    private def dependency_callee_params(callee : ::String, route_path : ::String, source : ::String,
                                         path : ::String, base_path : ::String, depth : Int32, bound : Bool, *, side_effect : Bool = false) : Array(Param)
      key = {callee, path, base_path, depth, Noir::URLPath.names(route_path, Noir::URLPath::BRACE_CONVERTER).uniq!, side_effect, bound}
      (@dependency_params_memo[key] ||= uncached_dependency_callee_params(callee, route_path, source, path, base_path, depth, side_effect, bound)).map(&.detached_copy)
    end

    # Depends(Owner.method) can name a class, including one imported
    # under an alias. Resolve the owner before considering a module function.
    # An empty result means we found the class but no supported method.
    private def class_method_params(owner : ::String, name : ::String, route_path : ::String, source : ::String,
                                    path : ::String, base_path : ::String, depth : Int32) : Array(Param)?
      syntax = Noir::PythonSourceIndex.parse(source)
      binding = syntax.visible_binding(owner, nil, Int32::MAX)
      if binding.is_a?(Noir::PythonSourceIndex::Import)
        info = fastapi_import(owner, path, source, base_path) || return
        path = info[0]
        source = read_file_content(path)
        syntax = Noir::PythonSourceIndex.parse(source)
        owner = binding.target.rpartition('.').last
        binding = syntax.visible_binding(owner, nil, Int32::MAX)
      end
      return unless binding.is_a?(Noir::PythonSourceIndex::Declaration) && syntax.class_rows.has_key?(binding.row)
      member = syntax.visible_binding(name, binding.row, Int32::MAX)
      return [] of Param unless member.is_a?(Noir::PythonSourceIndex::Declaration) && member.scope == binding.row &&
                                syntax.function_rows.has_key?(member.row)
      decorators = syntax.decorators[member.row]? || return [] of Param
      return [] of Param unless decorators.includes?("classmethod") || decorators.includes?("staticmethod")
      signature = member.params.map { |param| FunctionParameter.new(param.name, param.type, param.default) }
      signature.shift? if decorators.includes?("classmethod")
      imports = find_fastapi_imported_modules(base_path, path, source)
      extract_fastapi_handler_params(dependency_lines(path, source), member.row, route_path, source, imports, path, base_path,
        depth + 1, signature: signature)
    end

    private def uncached_dependency_callee_params(callee : ::String, route_path : ::String, source : ::String,
                                                  path : ::String, base_path : ::String, depth : Int32, side_effect : Bool, bound : Bool) : Array(Param)
      module_name, _, name = callee.rpartition('.')
      unless module_name.empty?
        if params = class_method_params(module_name, name, route_path, source, path, base_path, depth)
          return params
        end
      end
      site = if module_name.empty?
               model_site(name, source, path, base_path, function: true)
             elsif info = fastapi_import(module_name, path, source, base_path)
               model_site(name, read_file_content(info[0]), info[0], base_path, function: true)
             end
      unless site
        return [] of Param unless bound
        return callable_dependency_params(callee, route_path, source, path, base_path, depth, side_effect)
      end
      lines = dependency_lines(site[1], site[0])
      def_re = /^(?:async\s+)?def\s+#{Regex.escape(name)}\s*\(/
      nested_re = /^\s+(?:async\s+)?def\s+#{Regex.escape(name)}\s*\(/
      return [] of Param unless def_idx = lines.index(&.matches?(def_re)) || lines.index(&.matches?(nested_re))
      # A fixture supplies its return value to the enclosing app factory.
      # Its own injected arguments are not request parameters.
      if site[0].includes?("pytest")
        syntax = python_syntax(lines)
        if decorators = syntax.decorators[def_idx]?
          scope = syntax.function_rows[def_idx]?.try(&.scope)
          return [] of Param if decorators.any? { |d| syntax.import_target(d, scope, def_idx) == "pytest.fixture" }
        end
      end
      imports = find_fastapi_imported_modules(base_path, site[1], site[0])
      extract_fastapi_handler_params(lines, def_idx, route_path, site[0], imports, site[1], base_path, depth + 1, side_effect: side_effect)
    end

    # Depends(instance) calls the bound __call__ method. Constructor
    # arguments configure the instance and are not request inputs.
    private def callable_dependency_params(callee, route_path, source, path, base_path, depth, side_effect) : Array(Param)
      syntax = Noir::PythonSourceIndex.parse(source)
      head = callee.partition('.').first
      if syntax.unique_module_binding(head).is_a?(Noir::PythonSourceIndex::Import)
        path, source, callee = route_definition(base_path, path, source, callee) || return [] of Param
        syntax = Noir::PythonSourceIndex.parse(source)
      end
      instance = syntax.unique_module_binding(callee)
      return [] of Param unless instance.is_a?(Noir::PythonSourceIndex::Assignment) && instance.kind == "call"
      call = syntax.calls.find { |item| item.start_byte == instance.start_byte && item.end_byte == instance.start_byte + instance.value.bytesize }
      return [] of Param unless call && call.callee.matches?(VAR_NAME_FULL_RE)
      owner = syntax.unique_module_binding(call.callee)
      return [] of Param unless owner.is_a?(Noir::PythonSourceIndex::Declaration) && owner.row < instance.row && syntax.class_rows.has_key?(owner.row)
      return [] of Param if syntax.decorators.has_key?(owner.row) || syntax.module_binds?("#{call.callee}.__call__")
      method = syntax.visible_binding("__call__", owner.row, owner.end_row + 1)
      return [] of Param unless method.is_a?(Noir::PythonSourceIndex::Declaration) && method.scope == owner.row &&
                                syntax.function_rows.has_key?(method.row)
      return [] of Param if method.params.empty? || syntax.decorators.has_key?(method.row)
      signature = method.params.skip(1).map { |param| FunctionParameter.new(param.name, param.type, param.default) }
      imports = find_fastapi_imported_modules(base_path, path, source)
      extract_fastapi_handler_params(dependency_lines(path, source), method.row, route_path, source, imports, path, base_path,
        depth + 1, signature: signature, side_effect: side_effect)
    end

    CLASS_HEADER_RE          = /^(\s*)class\s+(#{PYTHON_VAR_NAME_REGEX})\s*(?:\(([^)]*)\))?\s*:/
    CLASS_DEPENDENCY_ATTR_RE = /^\s*#{PYTHON_VAR_NAME_REGEX}\s*(?::[^=]+)?=\s*(?:Depends|Security)\s*\(/

    # Request parameters a class-based view (`@cbv(router)`, a project
    # `@controller(router)`) injects into its route method at `index`:
    # the dependencies its class and in-project bases declare as
    # `name: T = Depends(...)` attributes, a subclass attribute shadowing a
    # base one of the same name.
    private def class_view_params(codelines : Array(::String), registration : Registration, route_path : ::String,
                                  source : ::String, path : ::String, base_path : ::String) : Array(Param)
      params = [] of Param
      index = registration.row
      indent = codelines[index].size - codelines[index].lstrip.size
      return params if indent == 0
      class_idx = nil
      (index - 1).downto(0) do |idx|
        stripped = codelines[idx].lstrip
        next if stripped.empty? || stripped.starts_with?('#')
        next if codelines[idx].size - stripped.size >= indent
        class_idx = idx if codelines[idx].matches?(CLASS_HEADER_RE)
        break
      end
      return params unless class_idx
      syntax = python_syntax(codelines)
      if signature = cbv_signature(syntax, class_idx, registration.receiver)
        imports = find_fastapi_imported_modules(base_path, path, source)
        params.concat(extract_fastapi_handler_params(codelines, class_idx, route_path, source, imports, path, base_path, 1, signature: signature))
      end
      attrs = [] of Tuple(::String, ::String, ::String)
      collect_class_view_attrs(codelines, class_idx, source, path, base_path, attrs, Set(::String).new)
      attrs.each do |_, statement, file|
        file_source = file == path ? source : read_file_content(file)
        imports = find_fastapi_imported_modules(base_path, file, file_source)
        extract_fastapi_handler_params(["def _(#{statement}):"], 0, route_path, file_source, imports, file, base_path, 1).each do |param|
          params << param unless params.any? { |known| known.name == param.name && known.param_type == param.param_type }
        end
      end
      params
    end

    # fastapi-utils builds a signature from __init__ and annotated class
    # attributes. ClassVar and variadic arguments are excluded by _init_cbv.
    private def cbv_signature(syntax, row, receiver) : Array(FunctionParameter)?
      return unless syntax.decorators.has_key?(row)
      decorator = syntax.calls.find do |call|
        call.definition_row == row && call.argument(0, "router").try(&.value) == receiver &&
          syntax.import_target(call.callee, call.scope, call.row) == "fastapi_utils.cbv.cbv"
      end
      return unless decorator
      params = [] of FunctionParameter
      if init = syntax.methods_by_scope[row]?.try(&.reverse_each.find(&.name.==("__init__")))
        init.params.skip(1).each do |param|
          next if param.name.starts_with?('*')
          params << FunctionParameter.new(param.name, param.type, param.default)
        end
      end
      syntax.fields.each do |field|
        next unless field.scope == row && VAR_NAME_FULL_RE.matches?(field.name)
        outer = field.type.partition('[').first.strip
        next if outer.in?("ClassVar", "typing.ClassVar") || syntax.import_target(outer, row, field.row).in?("typing.ClassVar", "typing_extensions.ClassVar")
        # Direct Depends/Security fields are already handled with inherited
        # dependencies by collect_class_view_attrs.
        next if field.default.matches?(/\A(?:Depends|Security)\s*\(/)
        params << FunctionParameter.new(field.name, field.type, field.default)
      end
      params unless params.empty?
    end

    private def collect_class_view_attrs(lines : Array(::String), class_idx : Int32, source : ::String, path : ::String,
                                         base_path : ::String, attrs : Array(Tuple(::String, ::String, ::String)),
                                         seen : Set(::String))
      header = lines[class_idx].match(CLASS_HEADER_RE) || return
      return if seen.size > 12 || !seen.add?("#{path}\0#{header[2]}")
      class_indent = header[1].size
      body_indent = nil
      ((class_idx + 1)...lines.size).each do |idx|
        stripped = lines[idx].lstrip
        next if stripped.empty? || stripped.starts_with?('#')
        line_indent = lines[idx].size - stripped.size
        break if line_indent <= class_indent
        body_indent ||= line_indent
        next unless line_indent == body_indent && stripped.matches?(CLASS_DEPENDENCY_ATTR_RE)
        statement = strip_python_comment(stripped).strip
        name = statement.split(/[\s:=]/, 2)[0]
        attrs << {name, statement, path} unless attrs.any? { |attr| attr[0] == name }
      end
      (header[3]? || "").split(',').each do |base|
        base = base.strip.sub(/\[.*\z/m, "")
        next unless VAR_NAME_FULL_RE.matches?(base)
        next unless site = model_site(base, source, path, base_path)
        base_lines = site[0].split("\n")
        next unless base_idx = base_lines.index(&.matches?(/^\s*class\s+#{Regex.escape(base)}\s*[(:]/))
        collect_class_view_attrs(base_lines, base_idx, site[0], site[1], base_path, attrs, seen)
      end
    end

    # The class a `Depends()` / `Depends(Class)` parameter instantiates.
    private def fastapi_class_dependency(param : FunctionParameter) : ::String?
      [param.default, param.type].each do |expression|
        next unless expression.includes?("Depends")
        if expression.matches?(DEPENDS_EMPTY_RE)
          annotated = param.type.includes?("Depends") ? param.type.sub(/,\s*Depends\s*\(\s*\)\s*\]\s*\z/, "]") : param.type
          return fastapi_model_name(annotated)
        elsif m = expression.match(DEPENDS_CLASS_RE)
          return m[1]
        end
      end
      nil
    end

    # What a class dependency reads from the request: its `__init__`
    # parameters, resolved like a handler's, or — without one — a Pydantic
    # model's fields as query parameters.
    private def class_dependency_params(class_name : ::String, site : Tuple(::String, ::String),
                                        base_path : ::String, depth : Int32) : Array(Param)
      source, file = site
      lines = source.split("\n")
      class_idx = lines.index(&.matches?(/^\s*class\s+#{Regex.escape(class_name)}\s*[(:]/)) || return [] of Param
      class_indent = lines[class_idx].size - lines[class_idx].lstrip.size
      ((class_idx + 1)...lines.size).each do |idx|
        line = lines[idx]
        stripped = line.lstrip
        next if stripped.empty? || stripped.starts_with?('#')
        break if line.size - stripped.size <= class_indent
        if line.matches?(INIT_DEF_RE)
          imports = find_fastapi_imported_modules(base_path, file, source)
          return extract_fastapi_handler_params(lines, idx, "", source, imports, file, base_path, depth + 1)
        end
      end
      find_base_model_params(source, class_name, class_name, path: file, base_path: base_path, location: "query")
    end

    # Finds the parameters for a base model class, base classes first
    # (Pydantic orders inherited fields that way): those declared in the
    # same source, else, given `path`, where the source imports them from.
    # Field names follow an inherited `alias_generator` named for camelCase
    # unless a `Field(alias=...)` names the field itself.
    # Ormar models can declare request fields with unannotated column
    # constructors. Resolve both the model and the constructor by import.
    private def ormar_fields(source, class_name) : Array(Param)?
      index = Noir::PythonSourceIndex.parse(source)
      decl = index.visible_binding(class_name, nil, Int32::MAX)
      return unless decl.is_a?(Noir::PythonSourceIndex::Declaration)
      return unless decl.bases.any? { |base| index.import_target(base, decl.scope, decl.row) == "ormar.Model" }
      fields = [] of Param
      index.calls.each do |call|
        next unless call.scope == decl.row && call.branch.always?
        name = call.binding || next
        next unless VAR_NAME_FULL_RE.matches?(name)
        next unless index.visible_binding(name, decl.row, decl.end_row + 1).try { |a| a.is_a?(Noir::PythonSourceIndex::Assignment) && a.start_byte == call.start_byte }
        type = case index.import_target(call.callee, call.scope, call.row)
               when "ormar.Integer", "ormar.BigInteger" then "integer"
               when "ormar.Float"                       then "number"
               when "ormar.String", "ormar.Text"        then "string"
               when "ormar.Boolean"                     then "boolean"
               else                                          next
               end
        automatic = call.keyword("primary_key") == "True" && (call.keyword("autoincrement") || (type == "integer" ? "True" : "False")) == "True"
        default = call.keyword("default")
        param = Param.new(name, default ? return_literal_value(default) : "", "json")
        param.schema = ParamSchema.new(type)
        param.required = !automatic && !default && !call.keyword("server_default") && call.keyword("nullable") != "True"
        fields << param
      end
      fields
    end

    def find_base_model_params(source : ::String, class_name : ::String, param_name : ::String,
                               visited : Set(::String) = Set(::String).new,
                               path : ::String? = nil, base_path : ::String? = nil,
                               location : ::String = "json", convert_headers = false, schema_ancestors = [] of Tuple(::String?, ::String)) : Array(Param)
      if location == "json" && source.includes?("ormar") && (orm = ormar_fields(source, class_name))
        return orm
      end
      fields = ModelFields.new
      result = collect_model_fields(source, class_name, param_name, visited, path, base_path, fields)
      return result if result.is_a?(Array(Param))
      camel = result
      ancestors = schema_ancestors + [{path, class_name}]
      # Apply wire-name collisions only after Python attribute resolution.
      fields.values.compact.reverse!.uniq!(&.name).reverse!.map do |field|
        name = field.name
        name = name.split('_').map_with_index { |part, i| i == 0 ? part : part.capitalize }.join if camel && !field.explicit_alias
        if location == "header" && name == field.attribute
          marker = field.default.matches?(/\A(?:fastapi\.)?Header\s*\(/) ? field.default : field.type_hint
          convert = marker.matches?(/\bHeader\s*\(/) ? !marker.matches?(NO_CONVERT_UNDERSCORES_RE) : convert_headers
          name = name.tr("_", "-") if convert
        end
        param = Param.new(name, return_literal_value(field.default), location)
        param.schema = fastapi_annotation_schema(field.type_hint, field.source, field.path, base_path, ancestors)
        param.required = python_input_required(field.default)
        param
      end
    end

    private record ModelField, attribute : ::String, name : ::String, explicit_alias : Bool, type_hint : ::String,
      default : ::String, source : ::String, path : ::String?

    # A ClassVar still shadows an input from a later base.
    private alias ModelFields = Hash(::String, ModelField?)

    # Fills `fields` with input declarations for
    # `class_name` and its bases, returning whether an alias generator
    # camelizes them (nil when none is set), or the enum shortcut params.
    private def collect_model_fields(source : ::String, class_name : ::String, param_name : ::String,
                                     visited : Set(::String), path : ::String?, base_path : ::String?,
                                     fields : ModelFields) : Bool? | Array(Param)
      return unless visited.add?("#{path}\u{0}#{class_name}")
      all_lines = path ? dependency_lines(path, source) : source.split('\n')
      syntax = python_syntax(all_lines)
      klass = syntax.unique_module_binding(class_name)
      dataclass = false
      if klass.is_a?(Noir::PythonSourceIndex::Declaration) && syntax.class_rows.has_key?(klass.row)
        dataclass = !!syntax.decorators[klass.row]?.try(&.any? do |name|
          syntax.import_target(name, nil, klass.row).in?("dataclasses.dataclass", "pydantic.dataclasses.dataclass")
        end)
        # Reuse indexed class boundaries and the module's line cache. The
        # entire file need not be split for every model in the same module.
        lines = all_lines[klass.row..klass.end_row]
        return unless dataclass || lines.first.matches?(/\A\s*class\s+\w+\s*\(/)
        bases = klass.bases.join(',')
      else
        block = parse_code_block(source, /\s*class\s+#{Regex.escape(class_name)}\s*\(/) || return
        lines = block.split('\n')
        bases = lines[0].split("(", 2)[-1].split(")")[0]
      end
      if bases.match(/(\b)*str,\s*(enum\.){0,1}Enum(\b)*/)
        return [Param.new(param_name.strip, "", "query")]
      end
      camel = nil.as(Bool?)
      # Pydantic resolves each base's fields before merging. Even an
      # inherited field on the left wins over a later base's override.
      # Configuration still merges from left to right.
      split_python_top_level(bases, ',').each do |base|
        # `Page[T]` inherits `Page`'s fields; `metaclass=...` is no base.
        base = base.strip.sub(/\[.*\]\z/m, "").strip
        next if base.in?("BaseModel", "pydantic.BaseModel") || base.includes?('=')
        base_source = source
        base_file = path
        unless VAR_NAME_FULL_RE.matches?(base) && source.matches?(/^\s*class\s+#{Regex.escape(base)}\s*\(/m)
          next unless path && base_path && (resolved = resolve_model_reference(base, source, path, base_path))
          base, base_source, base_file = resolved
        end
        parent = fields.empty? ? fields : ModelFields.new
        inherited = collect_model_fields(base_source, base, param_name, visited, base_file, base_path, parent)
        unless parent.same?(fields)
          parent.each { |name, value| fields[name] = value unless fields.has_key?(name) }
        end
        camel = inherited if inherited.is_a?(Bool)
      end

      has_class_vars = syntax.imports.any? { |item| item.target.in?("typing.ClassVar", "typing_extensions.ClassVar") }
      in_docstring = Helper.docstring_line_flags(lines)
      folded = fold_python_continuations(lines)
      body_indent = nil
      folded.each_with_index do |line, index|
        next if index == 0 || in_docstring[index]
        stripped = line.lstrip
        next if stripped.empty? || stripped.starts_with?('#')
        body_indent ||= line.size - stripped.size
        next unless line.size - stripped.size == body_indent
        if generator = stripped.match(ALIAS_GENERATOR_RE)
          camel = generator[1].downcase.includes?("camel")
        end
        next unless stripped.matches?(MODEL_FIELD_LINE_RE) || (dataclass && stripped.matches?(/\A_\w+\s*:/))

        field = parse_function_def(["def _(#{strip_python_comment(stripped)}):"], 0).try(&.params.first?)
        next if field.nil? || field.type.empty?
        # Python overrides by attribute even when the new alias differs.
        previous = fields.delete(field.name)
        # Re-annotating a dataclass attribute without assigning a new
        # default retains the class attribute, including a Pydantic Field.
        if dataclass && field.default.empty? && previous && previous.default.matches?(/\A(?:[\w.]+\.)?Field\s*\(/)
          field = FunctionParameter.new(field.name, field.type, previous.default)
        end
        if has_class_vars || dataclass || field.type.includes?("ClassVar")
          outer = field.type.partition('[').first.strip
          target = syntax.import_target(outer, nil, klass.row) if klass.is_a?(Noir::PythonSourceIndex::Declaration)
          if outer == "ClassVar" || target.in?("typing.ClassVar", "typing_extensions.ClassVar")
            fields[field.name] = nil
            next
          end
          next if dataclass && target == "dataclasses.KW_ONLY"
        end

        field_alias = model_field_alias(field)
        name = field_alias || field.name
        fields[field.name] = ModelField.new(field.name, name, !field_alias.nil?, field.type, field.default, source, path)
      end

      camel
    end

    private def fastapi_scalar_schema(type_hint : ::String) : ParamSchema?
      return unless type = fastapi_peeled_type(type_hint)
      data_type = case type
                  when "str"   then "string"
                  when "bool"  then "boolean"
                  when "int"   then "integer"
                  when "float" then "number"
                  end
      ParamSchema.new(data_type) if data_type
    end

    private def fastapi_annotation_schema(type_hint : ::String, source : ::String, path : ::String?,
                                          base_path : ::String?, ancestors : Array(Tuple(::String?, ::String)), depth = 0) : ParamSchema?
      if scalar = fastapi_scalar_schema(type_hint)
        return scalar
      end
      return if ancestors.size + depth >= 8
      type = fastapi_peeled_type(type_hint) || type_hint.strip
      # A forward reference can wrap the entire annotation or just an
      # array element. Only inspect type positions, never Literal values.
      if (type.starts_with?('"') || type.starts_with?('\'')) && (inner = python_literal_value(type))
        return fastapi_annotation_schema(inner, source, path, base_path, ancestors, depth + 1)
      end
      if array = type.match(/\A(?:typing\.)?(?:list|List|set|Set|frozenset|FrozenSet|Sequence|tuple|Tuple)\[(.+)\]\z/m)
        arguments = split_python_top_level(array[1], ',').map(&.strip).reject(&.empty?)
        item_type = arguments.first?
        tuple_type = type.matches?(/\A(?:typing\.)?(?:tuple|Tuple)\[/)
        homogeneous = arguments.size <= 1 || (arguments.size == 2 && arguments.last? == "...")
        items = if item_type && (!tuple_type || homogeneous)
                  fastapi_annotation_schema(item_type, source, path, base_path, ancestors, depth + 1)
                end
        return ParamSchema.new("array", items: items)
      end
      if literal = type.match(/\A(?:typing(?:_extensions)?\.)?Literal\[(.+)\]\z/m)
        return fastapi_literal_schema(literal[1])
      end
      return ParamSchema.new("object") if type.matches?(DICT_BODY_TYPE_RE)
      return unless path && base_path && (reference = fastapi_model_name(type, qualified: true))
      return unless resolved = resolve_model_reference(reference, source, path, base_path)
      model, model_source, model_path = resolved
      return if ancestors.includes?({model_path, model})

      fields = find_base_model_params(model_source, model, model, path: model_path, base_path: base_path, schema_ancestors: ancestors)
      return if fields.empty? || fields.any? { |field| field.request_type != "json" }
      ParamSchema.new("object", properties: fields)
    end

    private def fastapi_literal_schema(arguments : ::String) : ParamSchema?
      values = [] of ParamSchema::Scalar
      split_python_top_level(arguments, ',').each do |argument|
        token = argument.strip
        next if token.empty?
        if quote = token.match(/\A(?:"([^"\\]*)"|'([^'\\]*)')\z/m)
          values << (quote[1]? || quote[2])
        elsif token.in?("True", "False")
          values << (token == "True")
        elsif number = token.to_i64?
          values << number
        elsif (number = token.to_f64?) && number.finite?
          values << number
        else
          return
        end
      end

      return if values.empty?
      data_type = if values.all?(::String)
                    "string"
                  elsif values.all?(Bool)
                    "boolean"
                  elsif values.all?(Int64)
                    "integer"
                  elsif values.all? { |value| value.is_a?(Int64 | Float64) }
                    "number"
                  end
      ParamSchema.new(data_type, enum_values: values) if data_type
    end

    private def python_input_required(expression : ::String) : Bool
      default = expression.strip
      if call = default.match(/\A(?:[\w.]+\.)?(?:Field|Body|Form|Query|Header|Cookie|Path)\((.*)\)\z/m)
        arguments = split_python_top_level(call[1], ',')
        return false if arguments.any?(&.matches?(/^\s*default_factory\s*=/))
        keyword = arguments.find(&.matches?(/^\s*default\s*=/))
        return python_input_required(keyword.split('=', 2)[1]) if keyword

        first = arguments.first?.try(&.strip)
        return true if first.nil? || first.matches?(/\A\w+\s*=/)
        default = first
      end
      default.in?("", "...", "Ellipsis")
    end

    # Finds parameters in dictionary structures
    def find_dictionary_params(source : ::String, param : FunctionParameter) : Array(Param)
      return [] of Param unless param.type.in?("Request", "dict")
      Noir::TreeSitterPythonRouteExtractor.extract_request_params(source, param.name,
        dictionary: param.type == "dict").map { |name, type| Param.new(name, "", type) }
    end
  end

  # Router class for handling URL prefix joining
  class Router
    UNREAD_PREFIX = "\u{FDD0}"

    # Source line ranges a router's routes must sit in.
    alias Scope = Array(Range(Int32, Int32))

    property prefix : ::String
    # Effective prefixes this router is served under, one per inclusion
    # path from an app (`include_router(r, prefix="/v1")` and again under
    # "/v2" gives two), each with the lines it serves (nil for the whole
    # file). Empty when no app includes it.
    @mounted = [] of Tuple(::String, Scope?)

    # Share the parent's chain between children, including deep routers.
    class DependencySite
      getter file : ::String
      getter call : Noir::PythonSourceIndex::Call
      getter parent : DependencySite?

      def initialize(@file, @call, @parent)
      end
    end

    # Keep the source of each declaration, not its evaluated parameters.
    # The final mount path determines which names are path parameters.
    @mount_dependencies : Hash(Tuple(::String, Scope?), DependencySite)?
    property dependencies : DependencySite?

    getter router_choices = [] of Tuple(::String, Int32?)
    getter local_definitions = Hash(Int32, Router).new
    @conditional_mounts = Set(Tuple(::String, Scope?)).new
    @guessed_prefixes = Set(Tuple(::String, Scope?)).new
    getter? guessed : Bool
    getter? registration_unknown : Bool
    # A router a factory function builds is a local of that function:
    # only the routes declared in its body are its own.
    getter scope : Scope?
    # For a module-level router whose name a function also binds locally,
    # the lines where the name means the module-level router.
    property module_scope : Scope?
    # Lines a scoped mount of the same name claims, which a mount of the
    # file-level router does not serve.
    @excluded : Scope

    def initialize(@prefix : ::String, @guessed = false, @registration_unknown = false,
                   @scope : Scope? = nil, @excluded : Scope = Scope.new, @module_scope : Scope? = nil)
    end

    def mounted_prefixes : Array(::String)
      @mounted.map(&.[0]).uniq!
    end

    # An exact include establishes this path even if a second alias was guessed.
    def add_mount(prefix : ::String, guessed : Bool, scope : Scope? = nil, conditional : Bool = false,
                  dependencies : DependencySite? = nil)
      key = {prefix, scope}
      unless @mounted.includes?(key)
        @mounted << key
        @conditional_mounts << key if conditional
        @guessed_prefixes << key if guessed
      end
      if dependencies
        (@mount_dependencies ||= Hash(Tuple(::String, Scope?), DependencySite).new)[key] = dependencies
      end
      @conditional_mounts.delete(key) unless conditional
      @guessed_prefixes.delete(key) unless guessed
    end

    # One router per mounted prefix, or itself when never included.
    def mounts : Array(Router)
      module_lines = @module_scope
      return [Router.new(@prefix, @guessed, registration_unknown: true, module_scope: module_lines)] if @mounted.empty?
      claimed = @mounted.compact_map(&.[1]).flatten
      @mounted.map do |key|
        router = if scope = key[1]
                   Router.new(key[0], @guessed_prefixes.includes?(key), @conditional_mounts.includes?(key), scope: scope)
                 else
                   Router.new(key[0], @guessed_prefixes.includes?(key), @conditional_mounts.includes?(key), excluded: claimed, module_scope: module_lines)
                 end
        router.dependencies = @mount_dependencies.try(&.[key]?)
        router
      end
    end

    def unrestricted? : Bool
      @scope.nil? && @module_scope.nil? && @excluded.empty?
    end

    # Whether a route declared on line `index` belongs to this mount.
    def covers?(index : Int32) : Bool
      return false if (own = @scope) && own.none?(&.includes?(index))
      return false if (module_lines = @module_scope) && module_lines.none?(&.includes?(index))
      @excluded.none?(&.includes?(index))
    end

    def prefix_unresolved? : Bool
      @prefix.includes?(UNREAD_PREFIX)
    end

    def join(url : ::String) : ::String
      # An empty route path adds nothing beyond the prefix:
      # `APIRouter(prefix="/user")` + `@router.get("")` resolves to
      # `/user`, NOT `/user/`. (A literal `"/"` route still keeps its
      # trailing slash, e.g. `prefix="/items"` + `"/"` → `/items/`.)
      # Without this guard every `""`-path route in a prefixed router
      # surfaced with a spurious trailing slash (fastapi-realworld).
      compose_router_url(@prefix.gsub(UNREAD_PREFIX, ""), url)
    end

    def join_prefix(url : ::String) : ::String
      unresolved = prefix_unresolved? || url.includes?(UNREAD_PREFIX)
      joined = compose_router_url(@prefix.gsub(UNREAD_PREFIX, ""), url.gsub(UNREAD_PREFIX, ""))
      unresolved ? "#{UNREAD_PREFIX}#{joined}" : joined
    end

    private def compose_router_url(prefix : ::String, url : ::String) : ::String
      return prefix if url.empty? && !prefix.empty?

      Noir::URLPath.join(prefix, url, :require_seam)
    end
  end
end
