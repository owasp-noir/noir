require "../../engines/go_engine"

module Analyzer::Go
  class Hertz < GoEngine
    analyzer_for "go_hertz"

    # Hertz (https://github.com/cloudwego/hertz) mirrors Gin's routing API:
    #   h := server.Default()
    #   h.GET("/ping", handler)
    #   h.Any("/path", handler)           -- expands to all HTTP methods
    #   g := h.Group("/api/v1"); g.GET(...)
    # and uses the same parameter accessors on the RequestContext:
    #   ctx.Query / DefaultQuery / PostForm / DefaultPostForm / GetHeader / Cookie
    HTTP_METHODS_EXPANDED = %w[GET POST PUT DELETE PATCH OPTIONS HEAD]
    HTTP_METHODS_ALLOWED  = (HTTP_METHODS_EXPANDED + %w[TRACE CONNECT QUERY ANY]).to_set
    IMPORT_MARKER         = "github.com/cloudwego/hertz"
    BUILDER_TYPE          = "*route.RouterGroup"
    # Struct field types that hold a router (`s.h.GET(...)`).
    ROUTER_TYPES = {"github.com/cloudwego/hertz/pkg/app/server" => %w[Hertz],
                    "github.com/cloudwego/hertz/pkg/route"      => %w[Engine RouterGroup IRouter IRoutes]}

    STATIC_METHODS = %w[Static StaticFile]
    ROUTE_METHODS  = ["Handle"] + STATIC_METHODS

    def analyze
      package_groups, file_contents = collect_package_groups_ts(import_marker: IMPORT_MARKER)
      # Pre-pass for cross-file identifier-handler resolution (see Gin).
      package_function_bodies = collect_package_function_bodies(file_contents)
      import_path_function_bodies = collect_import_path_function_bodies(package_function_bodies)
      # `RegisterUsers(h.Group("/api/v1"))` + `func RegisterUsers(g *route.RouterGroup)`:
      # the prefix lives at the call site (see `resolve_router_builder_prefixes`).
      builder_prefixes_by_dir = resolve_router_builder_prefixes(file_contents, package_groups, BUILDER_TYPE)
      framework_dirs = framework_package_dirs(file_contents, IMPORT_MARKER)
      named_scope = named_handler_scope(file_contents)
      router_fields = package_router_fields(file_contents, ROUTER_TYPES, named_scope.import_dirs, package_groups)
      # Per-file results merged below in input order, not appended to
      # `result` from the workers: worker completion order varies run to
      # run (see `Analyzer#ordered_scan_files`).
      per_file = ordered_parallel_analyze(get_files_by_extension(".go")) do |path|
        next if go_test_path?(path)
        content = file_contents[path]?
        next unless content
        dir = File.dirname(path)
        next unless framework_route_source_candidate?(content, dir, framework_dirs, ROUTE_METHODS)
        file_endpoints = [] of Endpoint
        file_public_dirs = [] of Hash(String, String)
        lines = GoEngine.strip_comments(content).lines
        last_endpoint = Endpoint.new("", "")

        # Tree-sitter pre-pass. Hertz's `.Any("/path", ...)`
        # comes through as verb="ANY" and we fan it out to
        # every HTTP method below — matching the legacy
        # behaviour.
        receivers, cross_file_groups = file_router_receivers(router_fields, path, content, ts_groups_for_directory(package_groups, dir))
        ts_routes = Noir::TreeSitterGoRouteExtractor.extract_routes(content, cross_file_groups, handle_method: "Handle",
          router_fields: receivers, static_methods: STATIC_METHODS)
        # A helper's routes on a group no call site gave a readable prefix (#3567).
        unread = unread_builder_routes(content, BUILDER_TYPE, builder_prefixes_by_dir[dir]?, cross_file_groups, "Handle", static_methods: STATIC_METHODS)
        ts_routes.map! { |r| unread.includes?({r.line, r.path}) ? r.unresolve_prefix! : r } unless unread.empty?
        expand_builders = router_builder_expansions(content, BUILDER_TYPE, builder_prefixes_by_dir[dir]?, cross_file_groups)
        suppress_ranges = expand_builders.map { |_, rb, _| rb.start_row..rb.end_row }
        take_static_mounts(ts_routes, path, file_public_dirs, suppress_ranges, into: file_endpoints)
        ts_routes.select! { |route| HTTP_METHODS_ALLOWED.includes?(route.verb) }
        routes_by_line = Hash(Int32, Array(Noir::TreeSitterGoRouteExtractor::Route)).new
        ts_routes.each do |r|
          routes_by_line[r.line] ||= [] of Noir::TreeSitterGoRouteExtractor::Route
          routes_by_line[r.line] << r
        end

        named = go_named_handler(content, path, ts_routes, named_scope)

        # Resolve 1-hop callees for every route (see Gin).
        route_offsets = ts_routes.map(&.offset).to_set
        external_fns = ts_function_bodies_for_directory(package_function_bodies, dir)
        callees_by_route = Noir::GoCalleeExtractor.callees_for_routes_if(
          callees_needed?,
          content,
          path,
          route_offsets,
          external_fns,
          imported_functions: import_path_function_bodies
        )

        each_route_line(lines, routes_by_line) do |line, index, ts_hits|
          # Expanded router-builder bodies are emitted below with their
          # call-site prefix.
          next if suppress_ranges.any?(&.includes?(index))
          next if named.claim?(index, line)

          if ts_hits
            ts_hits.each do |route|
              details = go_route_details(route, path, content)
              callee_entries = callees_by_route[route.offset]?
              if route.verb == "ANY"
                HTTP_METHODS_EXPANDED.each do |m|
                  new_endpoint = Endpoint.new(route.path, m, details)
                  callee_entries.try &.each do |entry|
                    name, callee_path, callee_line = entry
                    new_endpoint.push_callee(Callee.new(name, path: callee_path, line: callee_line))
                  end
                  new_endpoint.handler = named.handler_for(route)
                  new_endpoint.resolution = named.resolution_for(route)
                  file_endpoints << new_endpoint
                  named.bind(route, new_endpoint)
                  last_endpoint = new_endpoint
                end
              else
                new_endpoint = Endpoint.new(route.path, route.verb, details)
                callee_entries.try &.each do |entry|
                  name, callee_path, callee_line = entry
                  new_endpoint.push_callee(Callee.new(name, path: callee_path, line: callee_line))
                end
                new_endpoint.handler = named.handler_for(route)
                new_endpoint.resolution = named.resolution_for(route)
                named.bind(route, new_endpoint)
                file_endpoints << new_endpoint
                last_endpoint = new_endpoint
              end
            end
          end

          add_hertz_param_patterns(line, last_endpoint)
        end

        expand_router_builders(content, path, expand_builders, callees_by_route, named, "Handle", file_endpoints,
          static_methods: STATIC_METHODS, public_dirs: file_public_dirs) do |line, ep|
          add_hertz_param_patterns(line, ep)
        end

        named.each_attribution { |line, ep| add_hertz_param_patterns(line, ep) }
        {file_endpoints, file_public_dirs}
      end

      per_file.each { |file_endpoints, _| result.concat(file_endpoints) }
      resolve_public_dirs(per_file.flat_map(&.[1]), STATIC_GET_HEAD)

      result
    end

    private def add_hertz_param_patterns(line : String, ep : Endpoint)
      # Bind* helpers already contribute a single generic body
      # param below. Skip the accessor loop on those lines so
      # `BindQuery(&input)` does not also fabricate a bogus
      # query param named "&input" via the `Query(` substring.
      is_bind_line = line.matches?(/\.Bind(?:JSON|Query|Header|Form|Protobuf|And\w+)?\s*\(/)

      unless is_bind_line
        ["Query", "PostForm", "GetHeader", "Param", "FormValue"].each do |pattern|
          if line.includes?("#{pattern}(")
            add_param_to_endpoint(get_param(line), ep)
          end
        end
      end

      # Read cookies via `ctx.Cookie("name")`. The leading `\.` avoids matching
      # `SetCookie(...)` (which is for *writing* cookies, not extracting params).
      if line.includes?("Cookie(")
        if cookie_match = line.match(/\.Cookie\s*\(\s*"([^"]+)"/)
          add_param_to_endpoint(Param.new(cookie_match[1], "", "cookie"), ep)
        end
      end

      # Hertz body-binding helpers populate the request
      # body from JSON/form/etc. Surface a single "body"
      # indicator — the bound struct's fields are not
      # statically resolvable here. `And\w+` catches
      # `BindAndValidate`.
      if is_bind_line
        add_param_to_endpoint(Param.new("body", "", "json"), ep)
      end
    end

    # Regex-based extraction so nested calls (e.g. `fmt.Println(ctx.Query("x"))`)
    # and whitespace variants still yield the right param name, and so the
    # param-type derivation stays in one place.
    PARAM_ACCESSOR_RE = /(?:DefaultQuery|DefaultPostForm|Query|PostForm|GetHeader|Param|FormValue)\s*\(\s*"?([^",\s\)]+)"?/

    def get_param(line : String) : Param
      param_type = "json"
      param_type = "query" if line.includes?("Query(")
      param_type = "form" if line.includes?("PostForm(") || line.includes?("FormValue(")
      param_type = "header" if line.includes?("GetHeader(")
      param_type = "path" if line.includes?("Param(")

      if match = line.match(PARAM_ACCESSOR_RE)
        return Param.new(match[1], "", param_type)
      end

      Param.new("", "", "")
    end
  end
end
