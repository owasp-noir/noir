require "../../engines/go_engine"

module Analyzer::Go
  class Fiber < GoEngine
    analyzer_for "go_fiber"

    IMPORT_MARKER = "github.com/gofiber/fiber"
    BUILDER_TYPE  = "fiber.Router"
    # Struct field types that hold a router (`s.app.Get(...)`).
    ROUTER_TYPES = {IMPORT_MARKER => %w[App Router Group]}

    STATIC_METHODS = %w[Static]

    def analyze
      # Source Analysis
      public_dirs = [] of (Hash(String, String))
      package_groups, file_contents = collect_package_groups_ts(import_marker: IMPORT_MARKER)
      # Pre-pass for cross-file identifier-handler resolution (see Gin).
      package_function_bodies = collect_package_function_bodies(file_contents)
      package_method_bodies = collect_package_controller_method_bodies(file_contents)
      import_path_function_bodies = collect_import_path_function_bodies(package_function_bodies)
      import_path_method_bodies = collect_import_path_method_bodies(package_method_bodies)
      # `RegisterUsers(app.Group("/api"))` + `func RegisterUsers(r fiber.Router)`:
      # the prefix lives at the call site (see `resolve_router_builder_prefixes`).
      builder_prefixes_by_dir = resolve_router_builder_prefixes(file_contents, package_groups, BUILDER_TYPE)
      # `func RegisterAdmin(admin *svr.Admin)` with `type Admin struct {
      # fiber.Router }` built once from a group: the prefix comes with the type.
      wrappers = resolve_router_wrappers(file_contents, BUILDER_TYPE)
      framework_dirs = framework_package_dirs(file_contents, IMPORT_MARKER)
      named_scope = named_handler_scope(file_contents)
      resolver = Noir::GoRequestParamExtractor::Resolver.new(named_scope.bodies, file_contents, named_scope.import_dirs, "fiber", named_scope.structs)
      router_fields = package_router_fields(file_contents, ROUTER_TYPES, named_scope.import_dirs, package_groups)
      # `app.Use("/john", micro)` / `app.Mount(...)`: each package's sub-app
      # mounts, resolved by binding across its files.
      mounted_apps = Hash(String, Noir::TreeSitterGoRouteExtractor::MountedApps).new
      file_contents.group_by { |file, _| File.dirname(file) }.each_value do |entries|
        mounted_apps.merge!(Noir::TreeSitterGoRouteExtractor.sub_app_mounts(entries.to_h, IMPORT_MARKER, %w[Mount Use]))
      end
      each_framework_route_file(file_contents, framework_dirs, ["Add", "Static"]) do |path, content, dir|
        # Tree-sitter pre-pass for Fiber's verb-method routes.
        # websocket.New(...) detection stays on the raw line text
        # because it's a sibling expression, not part of the route
        # argument list.
        receivers, cross_file_groups = file_router_receivers(router_fields, path, content, ts_groups_for_directory(package_groups, dir))
        # `app.Route("/r", func(r fiber.Router){...})` scopes a prefix to
        # the closure; `app.Mount("/mnt", micro)` prefixes a sub-app by
        # name, and `mounted_apps` corrects that by binding.
        ts_routes = Noir::TreeSitterGoRouteExtractor.extract_routes(
          content, cross_file_groups, handle_method: "Add",
          closure_group_methods: ["Route"], mount_methods: ["Mount"],
          router_fields: receivers, mounted_apps: mounted_apps[path]?, static_methods: STATIC_METHODS)
        expand_builders = router_builder_expansions(content, BUILDER_TYPE, builder_prefixes_by_dir[dir]?, cross_file_groups)
        expand_builders += router_wrapper_expansions(content, path, wrappers, expand_builders) unless wrappers.empty?
        suppress_ranges = expand_builders.map { |_, rb, _| rb.start_row..rb.end_row }
        take_static_mounts(ts_routes, path, public_dirs, suppress_ranges)
        named = go_named_handler(content, path, ts_routes, named_scope)

        # Resolve 1-hop callees for every route (see Gin).
        route_offsets = ts_routes.map(&.offset).to_set
        external_fns = ts_function_bodies_for_directory(package_function_bodies, dir)
        external_methods = ts_controller_method_bodies_for_directory(package_method_bodies, dir)
        callees_by_route = Noir::GoCalleeExtractor.callees_for_routes_if(
          callees_needed?,
          content,
          path,
          route_offsets,
          external_fns,
          external_methods,
          imported_functions: import_path_function_bodies,
          imported_methods: import_path_method_bodies
        )

        each_context_registration(content, ts_routes, named, suppress_ranges) do |group, body|
          endpoints = [] of Endpoint
          group.each do |route|
            details = go_route_details(route, path, content)
            Noir::TreeSitterGoRouteExtractor.fan_out_verbs(route.verb).each do |verb|
              new_endpoint = Endpoint.new(route.path, verb, details)
              new_endpoint.protocol = "ws" if route.handler.includes?("websocket.New(")
              if entries = callees_by_route[route.offset]?
                entries.each do |entry|
                  name, callee_path, callee_line = entry
                  new_endpoint.push_callee(Callee.new(name, path: callee_path, line: callee_line))
                end
              end
              new_endpoint.handler = named.handler_for(route)
              new_endpoint.resolution = named.resolution_for(route)
              result << new_endpoint
              named.bind(route, new_endpoint)
              endpoints << new_endpoint
            end
          end
          Noir::GoRequestParamExtractor.apply_context_reads(body, endpoints, path, resolver)
          add_binding_params(body, path, endpoints, resolver)
        end

        builder_bodies = Hash(UInt64, Tuple(Endpoint, Array(String))).new
        expand_router_builders(content, path, expand_builders, callees_by_route, named, "Add",
          static_methods: STATIC_METHODS, public_dirs: public_dirs) do |line, ep|
          (builder_bodies[ep.params.object_id] ||= {ep, [] of String})[1] << line
        end
        builder_bodies.each_value do |(ep, body)|
          Noir::GoRequestParamExtractor.apply_context_reads(body, [ep], path, resolver)
          add_binding_params(body, path, [ep], resolver)
        end

        named.each_target_body do |file, body_lines, eps, middleware|
          Noir::GoRequestParamExtractor.apply_context_reads(body_lines, eps, file, resolver, middleware)
        end
        named.each_bound_body(direct_only: true) { |file, body_lines, eps| add_binding_params(body_lines, file, eps, resolver) }
      end

      resolve_public_dirs(public_dirs, STATIC_GET_HEAD)

      result
    end
  end
end
