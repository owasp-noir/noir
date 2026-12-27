require "../../../models/analyzer"
require "../../engines/java_engine"
require "../../../miniparsers/java_callee_extractor"
require "../../../miniparsers/java_route_extractor_ts"
require "../../../miniparsers/java_vertx_scoped_routes_ts"
require "wait_group"
require "../../../utils/url_path"
require "../../../utils/top_level_split"

module Analyzer::Java
  class Vertx < Analyzer
    analyzer_for "java_vertx"

    # Regex patterns for Vert.x route detection
    REGEX_ROUTER_ROUTE         = /(\w+)\.(get|post|put|delete|patch|head|options|connect|trace|query)\s*\(([^)]*)\)/i
    REGEX_ROUTE_METHOD         = /(\w+)\.route\s*\(([^)]*)\)\s*\.\s*(get|post|put|delete|patch|head|options|connect|trace|query)\s*\(/i
    REGEX_ROUTE_HTTP_METHOD    = /(\w+)\.route\s*\(([^)]*)\)/i
    REGEX_ROUTER_ROUTE_HANDLER = /router\.(get|post|put|delete|patch|head|options|connect|trace|query)\s*\(\s*["\']([^"\']*)["\']\s*\)\s*\.handler\s*\(\s*this::([\w$]+)\s*\)/i
    REGEX_ROUTE_METHOD_HANDLER = /\.route\s*\(\s*["\']([^"\']*)["\']\s*\)\s*\.\s*(get|post|put|delete|patch|head|options|connect|trace|query)\s*\(\s*this::([\w$]+)\s*\)/i
    REGEX_ROUTE_ANY_HANDLER    = /(\w+)\.route\s*\(([^)]*)\)\s*\.handler\s*\(\s*this::([\w$]+)\s*\)/i
    # Bare `route(path).handler(...)` — candidate set for lambda/terminal
    # handlers; method-ref form is handled by REGEX_ROUTE_ANY_HANDLER.
    REGEX_ROUTE_HANDLER_OPEN   = /(\w+)\.route\s*\(([^)]*)\)\s*\.handler\s*\(/i
    REGEX_ROUTE_SUB_ROUTER     = /(\w+)\.route\s*\(([^)]*)\)\s*\.subRouter\s*\(\s*(\w+)\s*\)/i
    REGEX_MOUNTSUBPATH         = /(\w+)\.mountSubRouter\s*\(([^)]*)\)/i
    REGEX_STATIC_HANDLER_ROUTE = /(\w+)\.route\s*\(([^)]*)\)\s*\.handler\s*\([^;]*StaticHandler\.create\s*\(/im
    # Outbound client types — same verb names as Router, never server routes.
    REGEX_CLIENT_TYPE_DECL  = /\b(?:WebClient|HttpClient|WebClientSession)\s+(\w+)\b/
    REGEX_WEBCLIENT_ASSIGN  = /\b(\w+)\s*=\s*WebClient\s*\.\s*(?:create|wrap)\s*\(/
    REGEX_HTTPCLIENT_ASSIGN = /\b(\w+)\s*=\s*\w+\s*\.\s*createHttpClient\s*\(/
    # Unambiguous query accessors on RoutingContext (not getParam/pathParam).
    REGEX_QUERY_PARAM      = /\.\s*queryParam\s*\(\s*["']([^"']+)["']\s*\)/
    REGEX_QUERY_PARAMS_GET = /\.\s*queryParams\s*\(\s*\)\s*\.\s*get\s*\(\s*["']([^"']+)["']\s*\)/
    METHOD_REFERENCE       = /\Athis::([\w$]+)\s*\z/
    HTTP_METHODS           = %w[GET POST PUT DELETE PATCH HEAD OPTIONS CONNECT TRACE QUERY]
    # `"/a/" + ID + "/b"` starts and ends with a quote but is no literal.
    CONCATENATED = /\A(?:"(?:\\.|[^"\\])*"|'(?:\\.|[^'\\])*')\s*\+/
    # Response-terminating RoutingContext/response calls used to distinguish
    # real route handlers from pass-through middleware lambdas (`.next()`).
    TERMINAL_HANDLER_MARKERS = [".end(", ".json(", ".redirect(", ".sendFile(", ".fail("]

    private struct RouteCandidate
      getter router_name : String
      getter method : String
      getter endpoint : String
      # 1-based line of the call that declares the route. Part of the
      # struct's identity on purpose: the same path registered twice is
      # two declarations, and the optimizer merges them into one endpoint
      # carrying both lines.
      getter line : Int32

      def initialize(@router_name, @method, @endpoint, @line = 0)
      end
    end

    private struct FluentRouteChain
      getter router_name : String
      getter route_arg : String
      getter chain : String
      getter offset : Int32

      def initialize(@router_name, @route_arg, @chain, @offset = 0)
      end
    end

    private struct MountCandidate
      getter parent_router : String
      getter endpoint : String
      getter child_router : String
      # `route("/admin/*").subRouter(child)`: the raw pattern, surfaced as
      # one ANY route when the child declares no routes of its own here.
      getter catch_all : String?
      getter line : Int32

      def initialize(@parent_router, @endpoint, @child_router, @catch_all = nil, @line = 0)
      end
    end

    def analyze
      include_callee = callees_needed?

      # Source Analysis — driven by the shared pool on `Analyzer`. See the
      # note in `java/armeria.cr`: the inlined pool this replaces closed the
      # channel outside an `ensure` and caught only `IO::Error`, so a
      # non-IO failure in a worker (a tree-sitter parse timeout, for one)
      # killed the worker and hung the whole scan on a full channel.
      files = get_files_by_extensions([".java", ".kt"])
      # A router built in one file may be mounted, under a prefix, in another.
      mounting = files.select { |path| !JavaEngine.test_path?(base_relative_path(path)) && (read_file_content(path) rescue "").matches?(/\b(?:mountS|s)ubRouter\s*\(/) }
      scan_files(files) do |path|
        next if JavaEngine.test_path?(base_relative_path(path))

        content = read_file_content(path)

        # Every Vert.x route file names an `io.vertx` type. The looser
        # `Router`/`vertx` substrings also passed Micronaut's
        # `io.micronaut.web.router.Router`, whose `HttpRequest.GET("/x")`
        # client calls and `Map.put("/x", ..)` then read as routes.
        next unless content.includes?("io.vertx")

        # Every scan below is textual. On the raw source a commented-out
        # `router.get(...)` became an endpoint, and an apostrophe in a
        # comment (`// don't`) opened a phantom char literal that swallowed
        # the next route's handler. Offsets and line numbers are kept.
        content = path.ends_with?(".kt") ? Noir::KotlinSourceMask.code_only(content) : JavaEngine.strip_comments(content)

        constants = path.ends_with?(".java") ? Noir::TreeSitterJavaRouteExtractor.extract_string_constants(content) : Hash(String, String).new
        if path.ends_with?(".java")
          scoped = Noir::JavaVertxScopedRoutes.extract(content, constants, mounting.any? { |file| file != path }) do |handler|
            handler.matches?(METHOD_REFERENCE) || !!lambda_body_of(handler).try { |body| terminal_handler_body?(body) }
          end
          content = scoped.source
        end
        callees_by_route = include_callee ? extract_method_reference_callees(content, path, constants, scoped) : {} of String => Array(Callee)
        client_names = client_receivers(content)
        route_candidates = extract_route_candidates(content, constants, client_names)
        method_bodies = {} of String => String
        # Only resolve handler bodies when unambiguous query accessors appear.
        query_params_by_route = if content.includes?("queryParam")
                                  method_bodies = extract_method_bodies(content)
                                  extract_query_params_by_route(content, constants, method_bodies, client_names)
                                else
                                  {} of String => Array(String)
                                end
        mounts = extract_mounts(content, constants)
        if scoped
          scoped.templates.each do |parent, pattern, child, line|
            next if mounts.any? { |mount| mount.child_router == child && mount.line == line }
            mounts << MountCandidate.new(parent, pattern.rchop("*").rchop("/"), child, line: line)
          end
        end
        mounts_by_child = mounts.group_by(&.child_router)

        if scoped
          route_candidates.reject! { |route| scoped.superseded.includes?({route.router_name, route.line, route.endpoint}) }
          scoped.routes.each { |route| @result << scoped_endpoint(route, path, method_bodies, callees_by_route) }
        end

        route_candidates.each do |route|
          # A router of the same name in another method is not the mounted one.
          next if mounts_by_child[route.router_name]?.try &.any? { |mount| !scoped || !scoped.strangers.includes?({mount.line, route.line}) }
          next if scoped && {route.line, 0}.any? { |line| scoped.hidden.includes?({route.router_name, line}) }

          found = build_endpoint(route.endpoint, route.method, Details.new(PathInfo.new(path, route.line)))
          attach_query_params(found, query_params_by_route, route.method, route.endpoint)
          attach_callees(found, callees_by_route, route.method, route.endpoint)
          @result << found
        end

        routes_by_router = route_candidates.group_by(&.router_name)
        mounts.each do |mount|
          next if scoped && scoped.displaced.includes?({mount.child_router, mount.line})
          child_routes = routes_by_router[mount.child_router]?
          child_routes = child_routes.reject { |child| scoped.strangers.includes?({mount.line, child.line}) } if child_routes && scoped
          if child_routes.nil? || child_routes.empty?
            # A sub-router built elsewhere (an event-bus bridge, another
            # file) still exposes its mount pattern.
            if (catch_all = mount.catch_all) && !scoped.try(&.superseded.includes?({mount.child_router, mount.line, ""}))
              @result << build_endpoint(catch_all, "ANY", Details.new(PathInfo.new(path, mount.line)))
            end
            next
          end

          child_routes.each do |child|
            endpoint = Noir::URLPath.join_trimmed(mount.endpoint, child.endpoint)
            # The mounted route is declared on the child router's own line;
            # the `mountSubRouter` only says where it hangs.
            found = build_endpoint(endpoint, child.method, Details.new(PathInfo.new(path, child.line)))
            attach_query_params(found, query_params_by_route, child.method, child.endpoint)
            attach_callees(found, callees_by_route, child.method, child.endpoint)
            @result << found
          end
        end
      end
      Fiber.yield

      @result
    end

    private def scoped_endpoint(route : Noir::JavaVertxScopedRoutes::Route, path : String, method_bodies : Hash(String, String),
                                callees_by_route : Hash(String, Array(Callee))) : Endpoint
      found = build_endpoint(route.path, route.method, Details.new(PathInfo.new(path, route.line)))
      if handler = route.handler
        resolve_handler_arg(handler, method_bodies).try { |body| scan_query_params(body).each { |name| found.push_param(Param.new(name, "", "query")) } }
        attach_callees(found, callees_by_route, "", handler)
      end
      found
    end

    private def extract_route_candidates(content : String, constants : Hash(String, String), client_names : Set(String)) : Array(RouteCandidate)
      candidates = [] of RouteCandidate

      # Find direct router method calls like router.get("/path", handler).
      # Skip receivers known to be outbound HTTP clients (WebClient etc.).
      content.scan(REGEX_ROUTER_ROUTE) do |match|
        next if match.size < 4
        router_name = match[1]
        next if client_names.includes?(router_name)

        method = match[2].upcase
        endpoint = resolve_route_path_arg(first_top_level_arg(match[3]), constants)

        next if !method.in?(HTTP_METHODS)
        next if endpoint.nil? || endpoint.empty?

        candidates << RouteCandidate.new(router_name, method, endpoint, route_line(content, match))
      end

      # Find route().method() pattern calls
      content.scan(REGEX_ROUTE_METHOD) do |match|
        next if match.size < 4
        router_name = match[1]
        next if client_names.includes?(router_name)

        endpoint = resolve_route_path_arg(first_top_level_arg(match[2]), constants)
        method = match[3].upcase

        next if !method.in?(HTTP_METHODS)
        next if endpoint.nil? || endpoint.empty?

        candidates << RouteCandidate.new(router_name, method, endpoint, route_line(content, match))
      end

      # Find route(HttpMethod.METHOD, "/path") pattern calls
      content.scan(REGEX_ROUTE_HTTP_METHOD) do |match|
        next if match.size < 3
        router_name = match[1]
        next if client_names.includes?(router_name)

        args = split_top_level_args(match[2])
        next unless args.size >= 2

        method = resolve_http_method_arg(args[0])
        endpoint = resolve_route_path_arg(args[1], constants)

        next if method.nil? || !method.in?(HTTP_METHODS)
        next if endpoint.nil? || endpoint.empty?

        candidates << RouteCandidate.new(router_name, method, endpoint, route_line(content, match))
      end

      # A Vert.x Route without `.method(...)` or `route(HttpMethod, ...)`
      # matches all HTTP methods. Method-reference handlers are always
      # treated as real endpoints; inline lambdas are promoted only when
      # the body terminates the response and is not pass-through middleware
      # (see terminal_handler_body?).
      content.scan(REGEX_ROUTE_ANY_HANDLER) do |match|
        next if match.size < 3
        router_name = match[1]
        next if client_names.includes?(router_name)

        args = split_top_level_args(match[2])
        next unless args.size == 1

        endpoint = resolve_route_path_arg(args[0], constants)
        next if endpoint.nil? || endpoint.empty?

        candidates << RouteCandidate.new(router_name, "ANY", endpoint, route_line(content, match))
      end

      content.scan(REGEX_ROUTE_HANDLER_OPEN) do |match|
        next if match.size < 3
        router_name = match[1]
        next if client_names.includes?(router_name)

        args = split_top_level_args(match[2])
        next unless args.size == 1

        endpoint = resolve_route_path_arg(args[0], constants)
        next if endpoint.nil? || endpoint.empty?

        open_idx = (match.end || 1) - 1
        close_idx = JavaEngine.find_matching_delimiter(content, open_idx, '(', ')')
        next unless close_idx

        handler_arg = content[(open_idx + 1)...close_idx].strip
        # Method refs are already captured by REGEX_ROUTE_ANY_HANDLER.
        next if handler_arg.matches?(/\Athis::[\w$]+\s*\z/)
        # BodyHandler/StaticHandler/etc. — no lambda arrow.
        next unless handler_arg.includes?("->")

        body = lambda_body_of(handler_arg)
        next unless body && terminal_handler_body?(body)

        candidates << RouteCandidate.new(router_name, "ANY", endpoint, route_line(content, match))
      end

      # Find fluent Route API chains like
      # `router.route().method(HttpMethod.GET).path("/path")` or
      # `router.route("/search").method(HttpMethod.QUERY)`.
      extract_fluent_route_chains(content).each do |chain_info|
        router_name = chain_info.router_name
        next if client_names.includes?(router_name)

        methods = fluent_route_methods(chain_info.chain)
        next if methods.empty?

        endpoints = [] of String
        unless chain_info.route_arg.empty?
          args = split_top_level_args(chain_info.route_arg)
          if args.size == 1
            if initial_path = resolve_route_path_arg(args[0], constants)
              endpoints << initial_path unless initial_path.empty?
            end
          end
        end
        endpoints.concat(fluent_route_paths(chain_info.chain, constants))
        endpoints.uniq!
        next if endpoints.empty?

        chain_line = line_at_byte_offset(content, chain_info.offset)
        methods.each do |method|
          endpoints.each do |endpoint|
            candidates << RouteCandidate.new(router_name, method, endpoint, chain_line)
          end
        end
      end

      # Vert.x static file serving is commonly declared as
      # `router.route("/static/*").handler(StaticHandler.create())`.
      # The route itself has no explicit HTTP method, but this exposes
      # static resources over GET in practice and should be part of the
      # attack surface.
      content.scan(REGEX_STATIC_HANDLER_ROUTE) do |match|
        next if match.size < 3
        router_name = match[1]
        endpoint = resolve_route_path_arg(first_top_level_arg(match[2]), constants)
        next if endpoint.nil? || endpoint.empty?

        candidates << RouteCandidate.new(router_name, "GET", endpoint, route_line(content, match))
      end

      # A Vert.x Web route path is always anchored at the router root, so
      # the path string passed to `router.get(...)`, `route(...)`,
      # `mountSubRouter(...)`, etc. must start with `/`. Generic
      # `<ident>.get/put/...` calls on collections (`map.put("ez", ...)`,
      # `cache.get("key")`, `headers.get("X")`) share the verb-method
      # spelling but never carry a slash-prefixed first argument, so the
      # leading-slash gate filters them out without a type-tracking pass.
      candidates.select { |candidate| vertx_route_path?(candidate.endpoint) }.uniq!
    end

    # Identifiers declared/assigned as outbound Vert.x HTTP clients. Their
    # `.get/.post/...` calls share Router's method spelling but are not
    # server-side routes. Default remains "treat as router" for any name
    # not proven to be a client (preserves factory-returned routers).
    private def client_receivers(content : String) : Set(String)
      names = Set(String).new
      content.scan(REGEX_CLIENT_TYPE_DECL) { |match| names << match[1] }
      content.scan(REGEX_WEBCLIENT_ASSIGN) { |match| names << match[1] }
      content.scan(REGEX_HTTPCLIENT_ASSIGN) { |match| names << match[1] }
      names
    end

    private def extract_method_bodies(content : String) : Hash(String, String)
      bodies = {} of String => String
      begin
        Noir::TreeSitter.parse_java(content) do |root|
          walk_method_declarations(root) do |method|
            name_node = Noir::TreeSitter.field(method, "name")
            next unless name_node

            method_name = Noir::TreeSitter.node_text(name_node, content)
            next if bodies.has_key?(method_name)

            body = Noir::TreeSitter.field(method, "body")
            next unless body

            bodies[method_name] = Noir::TreeSitter.node_text(body, content)
          end
        end
      rescue
        # Kotlin / non-Java sources fall back to empty; inline lambdas still work.
      end
      bodies
    end

    # Map route_key(method, path) -> query param names from the route's handler.
    private def extract_query_params_by_route(content : String,
                                              constants : Hash(String, String),
                                              method_bodies : Hash(String, String),
                                              client_names : Set(String)) : Hash(String, Array(String))
      result = {} of String => Array(String)

      content.scan(REGEX_ROUTER_ROUTE) do |match|
        next if match.size < 4
        next if client_names.includes?(match[1])

        method = match[2].upcase
        endpoint = resolve_route_path_arg(first_top_level_arg(match[3]), constants)
        next if !method.in?(HTTP_METHODS)
        next if endpoint.nil? || endpoint.empty? || !vertx_route_path?(endpoint)

        if body = resolve_handler_after(content, match.end || 0, method_bodies)
          params = scan_query_params(body)
          result[route_key(method, endpoint)] = params unless params.empty?
        end
      end

      content.scan(REGEX_ROUTER_ROUTE_HANDLER) do |match|
        next if match.size < 4
        method = match[1].upcase
        endpoint = match[2]
        handler_name = match[3]
        next if endpoint.empty? || handler_name.empty?
        next unless vertx_route_path?(endpoint)

        if body = method_bodies[handler_name]?
          params = scan_query_params(body)
          result[route_key(method, endpoint)] = params unless params.empty?
        end
      end

      content.scan(REGEX_ROUTE_METHOD) do |match|
        next if match.size < 4
        next if client_names.includes?(match[1])

        endpoint = resolve_route_path_arg(first_top_level_arg(match[2]), constants)
        method = match[3].upcase
        next if !method.in?(HTTP_METHODS)
        next if endpoint.nil? || endpoint.empty? || !vertx_route_path?(endpoint)

        open_idx = (match.end || 1) - 1
        close_idx = JavaEngine.find_matching_delimiter(content, open_idx, '(', ')')
        next unless close_idx

        handler_arg = content[(open_idx + 1)...close_idx]
        if body = resolve_handler_arg(handler_arg, method_bodies)
          params = scan_query_params(body)
          result[route_key(method, endpoint)] = params unless params.empty?
        end
      end

      content.scan(REGEX_ROUTE_HTTP_METHOD) do |match|
        next if match.size < 3
        next if client_names.includes?(match[1])

        args = split_top_level_args(match[2])
        next unless args.size >= 2

        method = resolve_http_method_arg(args[0])
        endpoint = resolve_route_path_arg(args[1], constants)
        next if method.nil? || !method.in?(HTTP_METHODS)
        next if endpoint.nil? || endpoint.empty? || !vertx_route_path?(endpoint)

        if body = resolve_handler_after(content, match.end || 0, method_bodies)
          params = scan_query_params(body)
          result[route_key(method, endpoint)] = params unless params.empty?
        end
      end

      content.scan(REGEX_ROUTE_ANY_HANDLER) do |match|
        next if match.size < 4
        args = split_top_level_args(match[2])
        next unless args.size == 1

        endpoint = resolve_route_path_arg(args[0], constants)
        handler_name = match[3]
        next if endpoint.nil? || endpoint.empty? || handler_name.empty?
        next unless vertx_route_path?(endpoint)

        if body = method_bodies[handler_name]?
          params = scan_query_params(body)
          result[route_key("ANY", endpoint)] = params unless params.empty?
        end
      end

      content.scan(REGEX_ROUTE_HANDLER_OPEN) do |match|
        next if match.size < 3
        next if client_names.includes?(match[1])

        args = split_top_level_args(match[2])
        next unless args.size == 1

        endpoint = resolve_route_path_arg(args[0], constants)
        next if endpoint.nil? || endpoint.empty? || !vertx_route_path?(endpoint)

        open_idx = (match.end || 1) - 1
        close_idx = JavaEngine.find_matching_delimiter(content, open_idx, '(', ')')
        next unless close_idx

        handler_arg = content[(open_idx + 1)...close_idx]
        if body = resolve_handler_arg(handler_arg, method_bodies)
          # Only associate query params with ANY routes we would emit
          # (terminal lambda) or method-ref bodies already handled above.
          next if handler_arg.strip.matches?(/\Athis::[\w$]+\s*\z/)
          next unless handler_arg.includes?("->")
          next unless terminal_handler_body?(body)

          params = scan_query_params(body)
          result[route_key("ANY", endpoint)] = params unless params.empty?
        end
      end

      extract_fluent_route_chains(content).each do |chain_info|
        next if client_names.includes?(chain_info.router_name)

        methods = fluent_route_methods(chain_info.chain)
        next if methods.empty?

        endpoints = [] of String
        unless chain_info.route_arg.empty?
          args = split_top_level_args(chain_info.route_arg)
          if args.size == 1
            if initial_path = resolve_route_path_arg(args[0], constants)
              endpoints << initial_path if !initial_path.empty? && vertx_route_path?(initial_path)
            end
          end
        end
        endpoints.concat(fluent_route_paths(chain_info.chain, constants).select { |p| vertx_route_path?(p) })
        endpoints.uniq!
        next if endpoints.empty?

        if handler_match = chain_info.chain.match(/\.\s*handler\s*\(/i)
          open_idx = (handler_match.end || 1) - 1
          close_idx = JavaEngine.find_matching_delimiter(chain_info.chain, open_idx, '(', ')')
          if close_idx
            handler_arg = chain_info.chain[(open_idx + 1)...close_idx]
            if body = resolve_handler_arg(handler_arg, method_bodies)
              params = scan_query_params(body)
              unless params.empty?
                methods.each do |method|
                  endpoints.each do |endpoint|
                    result[route_key(method, endpoint)] = params
                  end
                end
              end
            end
          end
        end
      end

      result
    end

    private def resolve_handler_after(content : String, start : Int32, method_bodies : Hash(String, String)) : String?
      i = start
      while i < content.size && content[i].ascii_whitespace?
        i += 1
      end
      rest = content[i..]
      return unless m = rest.match(/\A\.\s*handler\s*\(/i)

      open_idx = i + (m.end || 1) - 1
      close_idx = JavaEngine.find_matching_delimiter(content, open_idx, '(', ')')
      return unless close_idx

      resolve_handler_arg(content[(open_idx + 1)...close_idx], method_bodies)
    end

    private def resolve_handler_arg(handler_arg : String, method_bodies : Hash(String, String)) : String?
      arg = handler_arg.strip
      if m = arg.match(/\Athis::([\w$]+)\s*\z/)
        return method_bodies[m[1]]?
      end
      lambda_body_of(arg)
    end

    private def lambda_body_of(handler_arg : String) : String?
      return unless arrow = handler_arg.index("->")

      handler_arg[(arrow + 2)..].strip
    end

    private def scan_query_params(body : String) : Array(String)
      params = [] of String
      body.scan(REGEX_QUERY_PARAM) do |match|
        name = match[1]
        params << name unless params.includes?(name)
      end
      body.scan(REGEX_QUERY_PARAMS_GET) do |match|
        name = match[1]
        params << name unless params.includes?(name)
      end
      params
    end

    private def terminal_handler_body?(body : String) : Bool
      return false if body.includes?(".next(")

      TERMINAL_HANDLER_MARKERS.any? { |marker| body.includes?(marker) }
    end

    private def attach_query_params(endpoint : Endpoint, query_params_by_route : Hash(String, Array(String)), method : String, route : String)
      names = query_params_by_route[route_key(method, route)]?
      return unless names

      names.each do |name|
        endpoint.push_param(Param.new(name, "", "query"))
      end
    end

    # Vert.x Web requires path-string routes to begin with `/` (regex
    # routes go through `routeWithRegex`, which this analyzer doesn't
    # model). Anything else is a collection/`Map` method that merely
    # shares the `get`/`put`/`delete`/... spelling.
    private def vertx_route_path?(endpoint : String) : Bool
      endpoint.starts_with?('/')
    end

    private def extract_mounts(content : String, constants : Hash(String, String)) : Array(MountCandidate)
      mounts = [] of MountCandidate

      content.scan(REGEX_MOUNTSUBPATH) do |match|
        next if match.size < 3
        parent_router = match[1]
        args = split_top_level_args(match[2])
        next unless args.size >= 2

        endpoint = resolve_route_path_arg(args[0], constants)
        child_router = args[1].strip[/\A\w+\z/]?

        next if endpoint.nil? || endpoint.empty? || child_router.nil? || child_router.empty?
        next unless vertx_route_path?(endpoint)

        mounts << MountCandidate.new(parent_router, endpoint, child_router, line: route_line(content, match))
      end

      # Vert.x 4's `router.route("/prefix/*").subRouter(child)` is the same
      # mount, spelled with the wildcard the sub-router consumes.
      content.scan(REGEX_ROUTE_SUB_ROUTER) do |match|
        args = split_top_level_args(match[2])
        next unless args.size == 1

        pattern = resolve_route_path_arg(args[0], constants)
        next if pattern.nil? || pattern.empty?
        next unless vertx_route_path?(pattern)

        prefix = pattern.rchop("*").rchop("/")
        mounts << MountCandidate.new(match[1], prefix, match[3], pattern, route_line(content, match))
      end

      mounts.uniq
    end

    private def first_top_level_arg(args : String) : String
      split_top_level_args(args).first? || ""
    end

    private def split_top_level_args(args : String) : Array(String)
      split_top_level(args, ',')
    end

    # Delegates to the shared splitter; `Rules::JAVA` reproduces this file's
    # previous hand-rolled loop exactly (both quote styles, backslash escapes
    # inside quotes, one clamped depth shared by `()`/`[]`/`{}`, each part
    # stripped, interior empties kept and a trailing empty dropped). Called
    # with `,` through the wrapper above and with `+` from
    # `resolve_route_path_arg`; the old `case`-on-`separator` put the separator
    # branch last, so neither of those values could ever shadow a quote or
    # bracket branch and the parameterization is faithful.
    private def split_top_level(expr : String, separator : Char) : Array(String)
      Noir::TopLevelSplit.split(expr, separator, Noir::TopLevelSplit::Rules::JAVA)
    end

    private def resolve_route_path_arg(raw_arg : String, constants : Hash(String, String), depth = 0) : String?
      return if depth > 16

      arg = raw_arg.strip
      return if arg.empty?

      if arg.starts_with?("(") && arg.ends_with?(")")
        return resolve_route_path_arg(arg[1...-1], constants, depth + 1)
      end

      if quoted_string?(arg) && !arg.matches?(CONCATENATED)
        return arg[1...-1]
      end

      if arg.includes?("+")
        parts = split_top_level(arg, '+')
        return if parts.empty?

        values = parts.map { |part| resolve_route_path_arg(part, constants, depth + 1) }
        return if values.any?(Nil)
        return values.compact.join
      end

      resolve_constant_reference(arg, constants)
    end

    private def resolve_http_method_arg(raw_arg : String) : String?
      arg = raw_arg.strip
      if match = arg.match(/(?:HttpMethod\.)?([A-Z]+)/)
        return match[1].upcase
      end

      nil
    end

    private def extract_fluent_route_chains(content : String) : Array(FluentRouteChain)
      chains = [] of FluentRouteChain
      content.scan(/(\w+)\.route\s*\(([^)]*)\)/) do |match|
        router_name = match[1]
        route_arg = match[2].strip
        start = match.byte_end(0)
        statement_end = find_statement_end(content, start)
        chains << FluentRouteChain.new(router_name, route_arg, content.byte_slice(start, statement_end - start),
          match.byte_begin(0))
      end
      chains
    end

    # Byte-wise scan for the `;` that ends a fluent chain's statement.
    # Every tracked delimiter is ASCII and UTF-8 continuation bytes never
    # collide with ASCII values, so scanning bytes from `start` is safe for
    # multibyte content and avoids re-walking the file head per chain.
    # `start` and the return value are byte offsets.
    private def find_statement_end(content : String, start : Int32) : Int32
      slice = content.to_slice
      paren_depth = 0
      brace_depth = 0
      quote = 0_u8
      escape = false
      idx = start

      while idx < slice.size
        byte = slice[idx]

        if quote != 0_u8
          if escape
            escape = false
          elsif byte === '\\'
            escape = true
          elsif byte == quote
            quote = 0_u8
          end
        else
          case byte.unsafe_chr
          when '"', '\''
            quote = byte
          when '/'
            # Comments may carry unbalanced quotes or braces (`// don't`),
            # which would otherwise derail the depth tracking.
            nxt = idx + 1 < slice.size ? slice[idx + 1].unsafe_chr : '\0'
            if nxt == '/'
              while idx < slice.size && !(slice[idx] === '\n')
                idx += 1
              end
            elsif nxt == '*'
              idx += 2
              until idx + 1 >= slice.size || (slice[idx] === '*' && slice[idx + 1] === '/')
                idx += 1
              end
              idx += 1
            end
          when '('
            paren_depth += 1
          when ')'
            paren_depth -= 1 if paren_depth > 0
          when '{'
            brace_depth += 1
          when '}'
            brace_depth -= 1 if brace_depth > 0
          when ';'
            return idx if paren_depth == 0 && brace_depth == 0
          end
        end

        idx += 1
      end

      slice.size
    end

    private def fluent_route_paths(chain : String, constants : Hash(String, String)) : Array(String)
      paths = [] of String
      chain.scan(/\.\s*path\s*\(([^)]*)\)/m) do |match|
        if path = resolve_route_path_arg(first_top_level_arg(match[1]), constants)
          paths << path unless path.empty?
        end
      end
      paths.uniq
    end

    private def fluent_route_methods(chain : String) : Array(String)
      methods = [] of String
      chain.scan(/\.\s*method\s*\(([^)]*)\)/m) do |match|
        if method = resolve_http_method_arg(match[1])
          methods << method if method.in?(HTTP_METHODS)
        end
      end
      methods.uniq
    end

    private def resolve_constant_reference(name : String, constants : Hash(String, String)) : String?
      if resolved = constants[name]?
        return resolved
      end

      suffix = ".#{name}"
      matches = constants.compact_map do |key, value|
        key.ends_with?(suffix) ? value : nil
      end.uniq!
      matches.size == 1 ? matches.first : nil
    end

    private def quoted_string?(value : String) : Bool
      value.size >= 2 &&
        ((value.starts_with?('"') && value.ends_with?('"')) ||
          (value.starts_with?("'") && value.ends_with?("'")))
    end

    # 1-based line of a scanned route call.
    private def route_line(content : String, match : Regex::MatchData) : Int32
      line_at_byte_offset(content, match.byte_begin(0) || 0)
    end

    private def build_endpoint(path : String, method : String, details : Details) : Endpoint
      endpoint = Endpoint.new(path, method, details)
      Noir::URLPath.add_params(endpoint, path, Noir::URLPath::COLON_WORD)
      endpoint
    end

    private def extract_method_reference_callees(content : String, path : String, constants : Hash(String, String), scoped = nil) : Hash(String, Array(Callee))
      handlers_by_route = {} of String => String
      scoped.try &.routes.each { |route| route.handler.try(&.[METHOD_REFERENCE, 1]?).try { |name| handlers_by_route[route_key("", "#{route.handler}")] = name } }

      content.scan(REGEX_ROUTER_ROUTE_HANDLER) do |match|
        next if match.size < 4
        method = match[1].upcase
        endpoint = match[2]
        handler_name = match[3]
        next if endpoint.empty? || handler_name.empty?

        handlers_by_route[route_key(method, endpoint)] = handler_name
      end

      content.scan(REGEX_ROUTE_METHOD_HANDLER) do |match|
        next if match.size < 4
        endpoint = match[1]
        method = match[2].upcase
        handler_name = match[3]
        next if endpoint.empty? || handler_name.empty?

        handlers_by_route[route_key(method, endpoint)] = handler_name
      end

      content.scan(/(\w+)\.route\s*\(([^)]*)\)\s*\.handler\s*\(\s*this::([\w$]+)\s*\)/i) do |match|
        next if match.size < 4
        args = split_top_level_args(match[2])
        next unless args.size >= 2

        method = resolve_http_method_arg(args[0])
        endpoint = resolve_route_path_arg(args[1], constants)
        handler_name = match[3]
        next if method.nil? || !method.in?(HTTP_METHODS)
        next if endpoint.nil? || endpoint.empty? || handler_name.empty?

        handlers_by_route[route_key(method, endpoint)] = handler_name
      end

      extract_fluent_route_chains(content).each do |chain_info|
        methods = fluent_route_methods(chain_info.chain)
        next if methods.empty?

        endpoints = [] of String
        unless chain_info.route_arg.empty?
          args = split_top_level_args(chain_info.route_arg)
          if args.size == 1
            if initial_path = resolve_route_path_arg(args[0], constants)
              endpoints << initial_path unless initial_path.empty?
            end
          end
        end
        endpoints.concat(fluent_route_paths(chain_info.chain, constants))
        endpoints.uniq!
        next if endpoints.empty?

        if m = chain_info.chain.match(/\.\s*handler\s*\(\s*this::([\w$]+)\s*\)/i)
          handler_name = m[1]
          methods.each do |method|
            endpoints.each do |endpoint|
              handlers_by_route[route_key(method, endpoint)] = handler_name
            end
          end
        end
      end

      return {} of String => Array(Callee) if handlers_by_route.empty?

      wanted_handlers = handlers_by_route.values.uniq!
      callees_by_handler = {} of String => Array(Callee)

      Noir::TreeSitter.parse_java(content) do |root|
        walk_method_declarations(root) do |method|
          name_node = Noir::TreeSitter.field(method, "name")
          next unless name_node

          method_name = Noir::TreeSitter.node_text(name_node, content)
          next unless wanted_handlers.includes?(method_name)
          next if callees_by_handler.has_key?(method_name)

          body = Noir::TreeSitter.field(method, "body")
          next unless body

          callees_by_handler[method_name] = Noir::JavaCalleeExtractor.callees_in_body(body, content, path).map do |(name, callee_path, callee_line)|
            Callee.new(name, path: callee_path, line: callee_line)
          end
        end
      end

      callees_by_route = {} of String => Array(Callee)
      handlers_by_route.each do |key, handler_name|
        if callees = callees_by_handler[handler_name]?
          callees_by_route[key] = callees
        end
      end
      callees_by_route
    end

    private def attach_callees(endpoint : Endpoint, callees_by_route : Hash(String, Array(Callee)), method : String, route : String)
      callees = callees_by_route[route_key(method, route)]?
      return unless callees

      callees.each do |callee|
        endpoint.push_callee(callee)
      end
    end

    private def route_key(method : String, route : String) : String
      "#{method.upcase}::#{route}"
    end

    private def walk_method_declarations(node : LibTreeSitter::TSNode, &block : LibTreeSitter::TSNode ->)
      if Noir::TreeSitter.node_type(node) == "method_declaration"
        block.call(node)
        return
      end

      Noir::TreeSitter.each_named_child(node) do |child|
        walk_method_declarations(child, &block)
      end
    end
  end
end
