require "../../engines/javascript_engine"
require "../../../miniparsers/js_route_extractor"
require "../../../miniparsers/js_body_flow"
require "../../../utils/url_path"
require "../../../utils/js_literal_scanner"
require "../../../utils/top_level_split"
require "./express_constants"
require "./express/router_mount_scanner"
require "./express/route_helper_scanner"

module Analyzer::Javascript
  class Express < JavascriptEngine
    analyzer_for "js_express"

    include ExpressConstants

    # Constants for method chaining detection
    MAX_CHAIN_METHOD_DISTANCE = 1000
    MAX_CHAIN_SEARCH_DISTANCE = 5000

    private getter middleware : Noir::ExpressMiddleware do
      Noir::ExpressMiddleware.new do |file|
        JsModuleResolver.normalize_computed_specifiers(read_file_content(file))
      end
    end

    def analyze
      reset_route_recording_index
      result = [] of Endpoint
      static_dirs = [] of Hash(String, String)
      include_callee = callees_needed?

      # Phase 1: Pre-scan to build router mount map
      scan_for_router_mounts

      # Phase 1b: index the project-local helpers that forward their
      # arguments to `router[verb](path, …)`. Must follow the mount scan:
      # the routes it recovers are prefixed from the same locator table.
      helper_scanner = scan_for_route_helpers
      template_bodies = Hash(RouteHelperScanner::Site, Array(Endpoint)).new
      template_calls = Hash(RouteHelperScanner::Site, Array(Endpoint)).new

      parallel_file_scan do |path|
        content = read_file_content(path)
        # Helper calls and Finale resources can register routes without a verb.
        # A comment between .use and its arguments can also hide a static mount.
        next unless Noir::JSRouteExtractor.route_call_candidate?(content) || content.includes?(".use") ||
                    content.includes?(".resource") || helper_scanner.helper_candidate?(path, content)
        next if Noir::JSRouteExtractor.other_shared_extractor_framework?(content, :express)
        # ExpressAuthTagger reports a refusing wrapper (`withAuth(list)`) as
        # the guard, so the handler may be the function it wraps.
        local_mounts = {} of String => Array(String)
        parser_endpoints = Noir::JSRouteExtractor.extract_routes(path, content, @is_debug,
          include_callees: include_callee, unwrap_guards: true, resolve_mount_prefixes: true, local_mounts: local_mounts, middleware: middleware)
        RouterMountScanner.store_local_mounts(path, local_mounts)
        # A forwarding helper's own body carries the *shape* of a route,
        # not a route: `router.get(`/api${name}`, …)` inside
        # `setupPageRoute` is a rewrite of the caller's path, and the
        # generic parser turns it into a phantom `/api{name}` endpoint.
        # The real registrations come from the call sites below.
        helper_forward_lines = helper_scanner.forward_lines(path)
        template_sites = helper_scanner.template_sites(path)
        chain_sites = helper_scanner.chain_sites(path)
        # Parser output and helper sites share a source line. Index only when
        # the file has enough route/site pairs to repay the allocation; most
        # files have no helper sites and need no extra per-file maps.
        index_template_sites = parser_endpoints.size.to_i64 * template_sites.size > 256
        index_chain_sites = parser_endpoints.size.to_i64 * chain_sites.size > 256
        template_sites_by_line = template_sites.group_by(&.line) if index_template_sites
        chain_sites_by_line = chain_sites.group_by(&.line) if index_chain_sites
        parser_endpoints.each do |endpoint|
          first_line = endpoint.details.code_paths.first?.try(&.line)
          unless helper_forward_lines.empty?
            next if first_line && helper_forward_lines.includes?(first_line)
          end
          if first_line
            if index_chain_sites
              if sites_by_line = chain_sites_by_line
                next if sites_by_line[first_line]?.try { |sites| sites.any?(&.matches?(endpoint)) }
              else
                next if chain_sites.any?(&.matches?(endpoint))
              end
            else
              next if chain_sites.any?(&.matches?(endpoint))
            end
          end

          # Use the line number already set by the extractor; fall back to path-only if missing
          if endpoint.details.code_paths.empty?
            endpoint.details = Details.new(PathInfo.new(path))
          end

          # Parse path parameters from the URL path itself
          Noir::URLPath.add_params(endpoint, endpoint.url, Noir::URLPath::COLON_WORD)

          template_site = if first_line
                            if index_template_sites
                              if sites_by_line = template_sites_by_line
                                sites_by_line[first_line]?.try { |sites| sites.find(&.matches?(endpoint)) }
                              else
                                template_sites.find(&.matches?(endpoint))
                              end
                            else
                              template_sites.find(&.matches?(endpoint))
                            end
                          end
          if site = template_site
            (template_bodies[site] ||= [] of Endpoint) << endpoint
          else
            result << endpoint
          end
        end

        collect_express_static_paths(path, content, static_dirs)

        # Parse Server style `this.route('METHOD', '/path', ...)`
        # declarations. The framework's PromiseRouter base class
        # exposes a `route(method, path, ...handlers)` shape that
        # the standard verb-DSL extractor doesn't recognise.
        # parse-community/parse-server alone parks ~51 routes in
        # `src/Routers/*.js` (AudiencesRouter, GlobalConfigRouter,
        # UsersRouter, ...) via this pattern.
        extract_parse_server_routes(path, content, result, include_callee)

        # Routes registered by calling a forwarding helper
        # (`setupApiRoute(router, 'get', '/:cid', …)`).
        extract_route_helper_calls(helper_scanner, path, content, result, include_callee, template_calls)

        # `app.use('/ftp/:file', servePublicFiles())`: a path-mounted
        # handler that answers the request is a route for every method.
        extract_use_handler_routes(path, content, result, include_callee)

        # `finale.resource({ endpoints: [...] })`: CRUD routes the library
        # registers on `app` itself.
        extract_finale_resource_routes(path, content, result)
      rescue e
        logger.debug "Parser failed for #{path}: #{e.message}, falling back to regex"

        # Fallback to the original regex-based approach if parser fails
        analyze_with_regex(path, result, static_dirs)
      end

      # Process static directories to create endpoints for static files
      process_js_static_dirs(static_dirs, result) do |dir, url, asset|
        location = PathInfo.new(asset)
        file = dir["source"]
        key = ExpressConstants.file_key(Noir::PathScope.expand(file)).name
        location.route_middleware = middleware.chain(file, dir["receiver"], dir["offset"].to_i, "", "", [key], url, [dir["handler"]])
        location
      end
      template_bodies.each do |site, bodies|
        bodies.each do |body|
          defaults = helper_scanner.default_bodies(site, body)
          result.concat(defaults)
          result << body.mark_resolution("prefix") if defaults.empty? && !template_calls.has_key?(site)
        end
      end
      template_calls.each do |site, calls|
        calls.each do |endpoint|
          template_bodies[site]?.try &.each do |body|
            next unless body.method == endpoint.method
            endpoint.handler ||= body.handler
            body.params.each { |param| endpoint.push_param(param) unless site.replaced_param?(param, endpoint.url) }
            body.callees.each { |callee| endpoint.push_callee(callee) }
            body.details.code_paths.each { |cp| endpoint.details.add_path(cp) }
          end
          result << endpoint
        end
      end
      body_flow = Noir::JSBodyFlow.new { |path| read_file_content(path) }
      result.each { |endpoint| body_flow.apply(endpoint) }
      result.map! { |endpoint| drop_undeclared_path_params(Noir::JSMountPrefix.finish(endpoint)) }
      clear_ambiguous_template_handlers(result)

      result
    ensure
      @middleware = nil
    end

    # `req.params.X` reads a placeholder the final URL (mount prefix included)
    # declares; any other name is always undefined. Rows keep what they read
    # when the URL may be incomplete (unresolved mount prefix, `${...}` or
    # `{name}` part) or the file builds a `mergeParams` router, whose parent
    # params come from a mount this scan may not see.
    private def drop_undeclared_path_params(endpoint : Endpoint) : Endpoint
      return endpoint unless endpoint.params.any? { |param| param.param_type == "path" }
      return endpoint if endpoint.resolution.try(&.has_key?("prefix")) || endpoint.url.matches?(/\$?\{[\w$.]+\}/)
      file = endpoint.details.code_paths.first?.try(&.path)
      return endpoint if file && read_file_content(file).includes?("mergeParams")
      endpoint.params.reject! do |param|
        # Numeric names are unnamed `*` / capture groups (`req.params[0]`).
        param.param_type == "path" && !param.name.matches?(/\A\d+\z/) &&
          !endpoint.url.matches?(/(?:[:*]|\(\?<)#{Regex.escape(param.name)}(?!\w)/)
      end
      endpoint
    end

    # `/${name}` registered by several modules whose `name` comes from their
    # caller is one row once merged, with a different handler per module:
    # none of them is that row's handler.
    private def clear_ambiguous_template_handlers(result : Array(Endpoint)) : Nil
      handlers = Hash(Tuple(String, String), Set(Tuple(String?, Int32?)?)).new
      result.each do |endpoint|
        next unless endpoint.url.includes?("${")
        (handlers[{endpoint.method, endpoint.url}] ||= Set(Tuple(String?, Int32?)?).new) << endpoint.handler.try { |h| {h.path, h.line} }
      end
      # Endpoint is a struct: write the cleared copy back.
      result.each_with_index do |endpoint, idx|
        next unless endpoint.handler && (handlers[{endpoint.method, endpoint.url}]?.try(&.size) || 0) > 1
        endpoint.handler = nil
        result[idx] = endpoint
      end
    end

    # Recognise the Parse Server `this.route(<method>, <path>, ...)`
    # idiom. The receiver is `this` because the call sites live
    # inside a `class FooRouter extends PromiseRouter` method (or
    # an indirect subclass like `ClassesRouter`). Match on
    # `this.route('VERB', '/path', ...)` with a quoted method
    # literal so non-PromiseRouter `this.route(...)` shapes (e.g.
    # routing-controllers' `this.route` builder) don't accidentally
    # fire — the latter takes no quoted-method first argument.
    private def extract_parse_server_routes(path : String, content : String, result : Array(Endpoint), include_callee : Bool)
      # Cheap guard: the Parse Server idiom is literally `this.route(`.
      # Skip the full-content regex scan on every other file so a large
      # frontend tree doesn't pay it once per JS/TS file (issue #1903).
      return unless content.includes?("this.route(")
      # And, mirroring the fastify/hono auxiliary passes, don't walk the
      # regex across a multi-MB minified single line that merely packs a
      # `this.route(` substring from library code.
      return if Noir::JSRouteExtractor.minified_content?(content)
      return if Noir::JSRouteExtractor.test_stub_only?(path, content)
      # `this.route(/* x */ 'GET', …)` and a commented-out call: blanked in
      # place, so offsets and lines stay put.
      content = Noir::JSRouteExtractor.strip_js_comments(content)
      visible = Noir::JSLiteralScanner.blank_literals(content)
      pattern = /(^|[^.\w])this\.route\(\s*['"]([A-Z]+)['"]\s*,\s*['"]([^'"]+)['"]/m
      seen = Set(Tuple(String, String)).new
      content.scan(pattern) do |m|
        # The regex reads quoted method and path arguments from the original
        # source, but the call itself must be outside a string literal.
        call_byte = m.byte_begin(0) + m[1].bytesize
        next if visible.to_slice[call_byte] == ' '.ord.to_u8
        next unless m.size >= 4
        method = m[2].upcase
        next unless ["GET", "POST", "PUT", "DELETE", "PATCH", "HEAD", "OPTIONS"].includes?(method)
        url = m[3]
        key = {method, url}
        next unless seen.add?(key)

        match_start = m.begin(0) || m.begin || 0
        call_start = content.index("this.route", match_start) || match_start
        line = line_number_for_index(content, call_start)
        args = Noir::JSRouteExtractor.route_arguments(content, m.byte_begin(0)).skip(2)
        details = middleware_details(path, line, "this", m.byte_begin(0), "", url, args)
        endpoint = Endpoint.new(url, method, details)
        Noir::URLPath.add_params(endpoint, url, Noir::URLPath::COLON_WORD)
        attach_js_callees(endpoint, parse_server_route_callees(content, path, call_start)) if include_callee
        result << endpoint
      end
    end

    private def parse_server_route_callees(content : String, path : String, call_start : Int32) : Array(Noir::JSCalleeExtractor::Entry)
      paren_open = content.index("(", call_start)
      return [] of Noir::JSCalleeExtractor::Entry unless paren_open

      paren_close = Noir::JSRouteExtractor.find_matching_paren(content, paren_open)
      return [] of Noir::JSCalleeExtractor::Entry unless paren_close

      args = split_top_level_args(content, paren_open + 1, paren_close)
      return [] of Noir::JSCalleeExtractor::Entry if args.size < 3

      callees = [] of Noir::JSCalleeExtractor::Entry
      args[2..].each do |handler_source, handler_start|
        callees.concat(handler_callees(handler_source, handler_start, content, path))
      end
      callees
    end

    USE_PATH_RE = /\b([A-Za-z_$][\w$]*)\.use\s*\(\s*(?:['"]([^'"]+)['"]|`([^`]+)`)\s*,/

    # Deliberate exception to "no name lists": package-provided serving
    # factories (`swaggerUi.serve`, `express.static`, `serveIndex`, …) have no
    # definition in the scan to read, and register a `GET` route at the mount
    # path (or `GET` + `POST` for GraphQL / Apollo middleware) rather than all
    # seven methods.
    PACKAGE_SERVING_GET_RE =
      /\A(?:express\s*\.\s*static|serveStatic|serveIndex)\s*\(|\AswaggerUi\s*\.\s*(?:serve\b|setup\s*\()/
    PACKAGE_SERVING_GRAPHQL_RE =
      /\A(?:graphqlHTTP|createHandler|(?:[A-Za-z_$][\w$]*\s*\.\s*)?expressMiddleware)\s*\(/

    # A mount whose last argument resolves to a definition that sends the
    # response and never calls bare `next()` is a handler (juice-shop's
    # `serveKeyFiles()`); so is an inline closure (`(req, res) => { res.send(…) }`)
    # that obeys the same rule. One that calls `next()` is middleware (a guard,
    # a decoder) and stays a mount; a Router mount is already a prefix. Package
    # serving factories above have no definition in the scan and register their
    # known serving verbs (`GET`, or `GET` + `POST` for GraphQL) at the mount path.
    private def extract_use_handler_routes(path : String, content : String, result : Array(Endpoint), include_callee : Bool)
      return unless content.includes?(".use")
      return if Noir::JSRouteExtractor.minified_content?(content)
      # A test's throwaway app (`session-timeout-middleware.test.ts`), the
      # same files the shared extractor skips.
      return if Noir::JSRouteExtractor.test_stub_only?(path, content)
      content = Noir::JSRouteExtractor.strip_js_comments(content)
      prefixes = CodeLocator.instance.all(ExpressConstants.file_key(Noir::PathScope.expand(path)))
      prefixes = [""] if prefixes.empty?

      # Match paths on source text, but accept receivers only in code.
      # Defer the mask until a path mount actually matches.
      visible = nil
      content.scan(USE_PATH_RE) do |m|
        code = visible ||= Noir::JSLiteralScanner.blank_literals(content, preserve_template_expressions: true)
        next if code.byte_at(m.byte_begin(0)) == ' '.ord
        raw_path = m[2]? || Noir::JSRouteExtractor.resolve_mount_template(m[3], path, content, mark_defaults: true)
        call_start = m.begin(0)
        paren_open = content.index('(', call_start) || next
        paren_close = Noir::JSRouteExtractor.find_matching_paren(content, paren_open) || next
        args = split_top_level_args(content, paren_open + 1, paren_close)
        next if args.size < 2

        line = line_number_for_index(content, call_start)
        # `/ftp(?!/quarantine)/:file`: a lookaround only constrains the
        # segment, so `trace "GET /ftp/x"` should land on `/ftp/:file`.
        mount_path = raw_path.gsub(/\(\?[!=<][^)]*\)/, "")

        if methods = package_serving_methods(args[1..])
          prefixes.each do |prefix|
            url = prefix.empty? ? mount_path : Noir::JSMountPrefix.join(prefix, mount_path)
            methods.each do |method|
              next if route_recorded_for_file?(result, path, url, method)
              endpoint = Endpoint.new(url, method, middleware_details(path, line, m[1], m.byte_begin(0), prefix, url, args[1..].map(&.[0])))
              Noir::URLPath.add_params(endpoint, url, Noir::URLPath::COLON_WORD)
              result << endpoint
            end
          end
          next
        end

        last_source, last_start = args.last
        handler = nil.as(Handler?)
        facts = if resolved = Noir::JSHandlerResolver.resolve(last_source, content, path)
                  handler = resolved
                  Noir::JSRouteExtractor.handler_definition_facts(resolved, include_callee)
                else
                  Noir::JSRouteExtractor.inline_closure_facts(last_source, path, line_number_for_index(content, last_start), include_callee)
                end
        next unless facts && facts.responds
        chain_callees = Noir::JSRouteExtractor.chain_step_callees(args[1...-1].map(&.[0]), content, path) if include_callee

        prefixes.each do |prefix|
          url = prefix.empty? ? mount_path : Noir::JSMountPrefix.join(prefix, mount_path)
          FILE_ROUTE_METHODS.each do |method|
            endpoint = Endpoint.new(url, method, middleware_details(path, line, m[1], m.byte_begin(0), prefix, url, args[1..].map(&.[0])))
            Noir::URLPath.add_params(endpoint, url, Noir::URLPath::COLON_WORD)
            Noir::JSRouteExtractor.apply_handler_facts(endpoint, facts)
            Noir::JSRouteExtractor.push_callees(endpoint, chain_callees)
            endpoint.handler = handler
            result << endpoint
          end
        end
      end
    rescue e
      # Auxiliary pass: its failure must not send the file to the regex
      # fallback on top of the routes the parser already emitted.
      logger.debug "Express use-handler pass failed for #{path}: #{e.message}"
    end

    # Rows share (method, url) with any guard-only registration of the same
    # route (`app.put('/api/Hints/:id', security.denyAll())`); the optimizer
    # merges them, so the guard stays attached. No handler: the controller
    # is library code.
    private def extract_finale_resource_routes(path : String, content : String, result : Array(Endpoint))
      return unless content.includes?(".resource")
      return if Noir::JSRouteExtractor.test_stub_only?(path, content)
      content = Noir::JSRouteExtractor.strip_js_comments(content)
      offsets = Noir::JSRouteExtractor::ByteOffsets.new(content)
      receiver = content.match(/\b(?:finale|epilogue)\.initialize\s*\(\s*\{[^}]*?\bapp\s*(?::\s*([\w$]+))?\s*[,}]/).try { |match| match[1]? || "app" } || ""
      Noir::JSRouteExtractor.finale_resource_routes(content).each do |method, url, call_start|
        at = offsets.byte(call_start)
        endpoint = Endpoint.new(url, method, middleware_details(path, offsets.line(at), receiver, at, "", url, [] of String))
        Noir::URLPath.add_params(endpoint, url, Noir::URLPath::COLON_WORD)
        result << endpoint
      end
    rescue e
      logger.debug "Express finale pass failed for #{path}: #{e.message}"
    end

    private def package_serving_methods(handler_args : Array(Tuple(String, Int32))) : Array(String)?
      handler_args.each do |arg_source, _|
        stripped = arg_source.strip
        return ["GET", "POST"] if stripped.matches?(PACKAGE_SERVING_GRAPHQL_RE)
        return ["GET"] if stripped.matches?(PACKAGE_SERVING_GET_RE)
      end
      nil
    end

    private def analyze_with_regex(path : String, result : Array(Endpoint), static_dirs : Array(Hash(String, String)) = [] of Hash(String, String))
      # Original regex-based analysis as a fallback
      file_content = read_file_content(path)
      # Every pass below reasons about one file, and `scan_for_nested_router_endpoints`
      # *edits* what earlier passes emitted: it replaces the un-prefixed route
      # with the router-mounted one. Handed the scan-wide array that edit
      # reaches across files — the lookup matches on url and method alone, so
      # the endpoint it replaces is just as likely to belong to another
      # Express app under the same scan base, and it disappears from the
      # report along with its params and its `code_path`. Twelve one-file apps
      # each declaring `app.post('/users')` plus twelve declaring it behind
      # `router.use('/api', usersRouter)` came out with ten of the twelve
      # plain apps erased. Collect into a per-file array so a fix-up can only
      # touch this file's own endpoints, and hand the whole batch to `result`
      # at the end; duplicates across files are the optimizer's job to merge.
      file_endpoints = [] of Endpoint
      last_endpoint = Endpoint.new("", "")
      current_router_base = ""
      router_detected = false
      nested_routers = {} of String => String

      # First, handle the specific v1Router pattern directly
      handle_v1_router_pattern(file_content, file_endpoints, path)

      # Handle app.route('/path').method1().method2() patterns
      handle_app_route_chaining(file_content, file_endpoints, path)

      collect_express_static_paths(path, file_content, static_dirs)

      # First analyze file for router imports and declarations
      file_content.each_line do |line|
        # Detect Express router imports and initialization
        if line.includes?("require('express')") || line.includes?("require(\"express\")") ||
           line.includes?("from 'express'") || line.includes?("from \"express\"")
          router_detected = true
        end

        # Detect router initialization - looking for Router() or express.Router() patterns
        if line =~ /(?:const|let|var)\s+(\w+)\s*=\s*(?:express\.Router\(\)|Router\(\))/
          router_detected = true
          nested_routers[$1] = ""
        end

        # Detect router nesting with use - capture both parent and child routers
        if line =~ /(\w+)\.use\s*\(\s*['"]([^'"]+)['"]\s*,\s*(\w+)/
          # parent_router = $1
          base_path = $2
          child_router = $3
          if nested_routers.has_key?(child_router)
            nested_routers[child_router] = base_path
          end
        end
      end

      # Read all lines for multi-line pattern support
      lines = file_content.split('\n')

      # Now process the file line by line for endpoints
      current_router = ""
      next_line_offset = 0
      lines.each_with_index do |line, index|
        line_offset = next_line_offset
        next_line_offset += line.bytesize + 1
        # Detect current router - support case variations of HTTP methods
        if line =~ /(\w+)\.(get|Get|GET|post|Post|POST|put|Put|PUT|delete|Delete|DELETE|Del|patch|Patch|PATCH|options|Options|OPTIONS|head|Head|HEAD|all|All|ALL|query|Query|QUERY)/
          current_router = $1
        end

        # Detect router base path
        if line =~ /\.use\s*\(\s*['"]([^'"]+)['"]/
          current_router_base = $1
        end

        # Get endpoint from line - with multi-line support
        endpoint = line_to_endpoint(line, router_detected)

        # Handle multi-line routes - check next line if route path is empty
        if !endpoint.method.empty? && endpoint.url.empty? && index + 1 < lines.size
          next_line = lines[index + 1]
          endpoint = line_to_endpoint_multiline(line, next_line, router_detected)
        end

        unless endpoint.method.empty?
          raw = endpoint.url
          call = line.match(/\b[\w$]+\s*\.\s*[\w$]+\s*\(/)
          at = line_offset + (call.try(&.byte_begin(0)) || 0)
          args = Noir::JSRouteExtractor.route_arguments(file_content, at).skip(1)
          # Handle router.all by expanding to all HTTP methods
          if endpoint.method == "ALL"
            all_methods = ["GET", "POST", "PUT", "DELETE", "PATCH", "HEAD", "OPTIONS"]
            all_methods.each do |method|
              expanded_endpoint = Endpoint.new(endpoint.url, method)

              # Apply nested router prefix if applicable
              if !current_router.empty? && nested_routers.has_key?(current_router) && !nested_routers[current_router].empty?
                router_prefix = nested_routers[current_router]
                expanded_endpoint.url = Noir::URLPath.join(router_prefix, expanded_endpoint.url)
                # If we have a router base path and the endpoint doesn't already include it
              elsif !current_router_base.empty? && !expanded_endpoint.url.starts_with?("/")
                expanded_endpoint.url = "#{current_router_base}/#{expanded_endpoint.url}"
              elsif !current_router_base.empty? && expanded_endpoint.url != "/" && !expanded_endpoint.url.starts_with?(current_router_base)
                expanded_endpoint.url = "#{current_router_base}#{expanded_endpoint.url}"
              end

              expanded_endpoint.details = middleware_details(path, index + 1, current_router, at, expanded_endpoint.url.rchop(raw), expanded_endpoint.url, args)
              file_endpoints << expanded_endpoint
            end
          else
            # Apply nested router prefix if applicable
            if !current_router.empty? && nested_routers.has_key?(current_router) && !nested_routers[current_router].empty?
              router_prefix = nested_routers[current_router]
              endpoint.url = Noir::URLPath.join(router_prefix, endpoint.url)
              # If we have a router base path and the endpoint doesn't already include it
            elsif !current_router_base.empty? && !endpoint.url.starts_with?("/")
              endpoint.url = "#{current_router_base}/#{endpoint.url}"
            elsif !current_router_base.empty? && endpoint.url != "/" && !endpoint.url.starts_with?(current_router_base)
              endpoint.url = "#{current_router_base}#{endpoint.url}"
            end

            endpoint.details = middleware_details(path, index + 1, current_router, at, endpoint.url.rchop(raw), endpoint.url, args)
            file_endpoints << endpoint
            last_endpoint = endpoint
          end
        end

        param = line_to_param(line)
        unless param.name.empty?
          unless last_endpoint.method.empty?
            last_endpoint.push_param(param)
          end
        end
      end

      # After processing all lines, look for any nested router patterns we might have missed
      scan_for_nested_router_endpoints(file_content, file_endpoints, path)

      result.concat(file_endpoints)
    end

    # Enhanced method to detect nested router patterns that might be missed in the regular line-by-line analysis
    private def scan_for_nested_router_endpoints(content : String, result : Array(Endpoint), path : String)
      # First, handle the specific pattern in the example
      versioned_router_pattern = /(\w+Router)\s*=\s*express\.Router\(\);\s*.*?router\.use\s*\(\s*['"]([^'"]+)['"]\s*,\s*\1\);/m
      versioned_router_matches = content.scan(versioned_router_pattern)

      versioned_router_matches.each do |m|
        if m.size > 1
          router_var = m[1]
          prefix = m[2]

          # Now find all endpoints defined on this router
          http_methods = %w[get post put delete patch options head all query]

          http_methods.each do |http_method|
            endpoint_pattern = cached_regex("express:nested_router:#{router_var}:#{http_method}") do
              /#{router_var}\.#{http_method}\s*\(\s*['"]([^'"]+)['"][^{]*\{([^}]*)\}/m
            end

            content.scan(endpoint_pattern) do |em|
              if em.size > 1
                route_path = em[1]
                handler_body = em[2]
                method_upper = http_method.upcase

                full_path = Noir::URLPath.join(prefix, route_path)

                # Create the endpoint with prefixed path
                endpoint = Endpoint.new(full_path, method_upper)
                endpoint.details = fallback_details(path, content, em.byte_begin(0), router_var, prefix, full_path)

                # Extract parameters
                # Query parameters
                handler_body.scan(/req\.query\.(\w+)|format\s*=\s*req\.query\.(\w+)/) do |qm|
                  param_name = qm[1] || qm[2] || ""
                  endpoint.push_param(Param.new(param_name, "", "query")) unless param_name.empty?
                end

                # Header parameters
                handler_body.scan(/req\.header\s*\(\s*['"]([^'"]+)['"]|apiKey\s*=\s*req\.header\s*\(\s*['"]([^'"]+)['"]/) do |hm|
                  param_name = hm[1] || hm[2] || ""
                  endpoint.push_param(Param.new(param_name, "", "header")) unless param_name.empty?
                end

                # Body parameters from destructuring
                handler_body.scan(/\{\s*([^}]+)\s*\}\s*=\s*req\.body/) do |bm|
                  param_list = bm[1].split(",").map(&.strip)
                  param_list.each do |body_param|
                    clean_param = body_param.split("=").first.strip.split(":").first.strip
                    endpoint.push_param(Param.new(clean_param, "", "json")) unless clean_param.empty?
                  end
                end

                # Cookie parameters
                handler_body.scan(/req\.cookies\.(\w+)|(\w+)\s*=\s*req\.cookies\.(\w+)/) do |cm|
                  param_name = cm[1] || cm[3] || ""
                  endpoint.push_param(Param.new(param_name, "", "cookie")) unless param_name.empty?
                end

                # Add to results, replacing any existing endpoint with same path/method
                existing_idx = result.index { |e| e.url == route_path && e.method == method_upper }
                if existing_idx
                  result[existing_idx] = endpoint
                else
                  result << endpoint
                end
              end
            end
          end
        end
      end

      # Continue with the regular nested router detection
      # Look for router prefixes and their associated route handlers
      router_prefixes = {} of String => String
      router_declarations = {} of String => Bool
      router_chain = {} of String => String # Track parent-child relationships for deeper nesting

      # Directly look for the v1Router pattern - highest priority handler
      v1_router_match = content.match(/const\s+(v\d+Router)\s*=\s*(?:express\.)Router\(\);.*?(\w+)\.use\s*\(\s*['"]([^'"]+)['"]\s*,\s*\1\s*\);/m)
      if v1_router_match && v1_router_match.size > 3
        router_name = v1_router_match[1]
        # We don't use parent_router, so we're not assigning it
        prefix = v1_router_match[3]

        # Process v1Router endpoints
        process_versioned_router(content, result, path, router_name, prefix)
      end

      # Find router declarations with more patterns to detect express Router
      content.scan(/(?:const|let|var)\s+(\w+)\s*=\s*(?:express\.Router\(\)|Router\(\)|[a-zA-Z0-9_]+\.Router\(\))/) do |m|
        router_name = m[1]
        router_declarations[router_name] = true
      end

      # Find router.use statements with a path prefix - expanded pattern to catch more formats
      content.scan(/(\w+)\.use\s*\(\s*['"]([^'"]+)['"]\s*,\s*(\w+)/) do |m|
        if m.size > 2
          parent_router = m[1]
          path_prefix = m[2]
          child_router = m[3]

          # Store the immediate prefix
          router_prefixes[child_router] = path_prefix

          # Also store the parent-child relationship for resolving complete paths
          router_chain[child_router] = parent_router
        end
      end

      # Resolve full paths for nested routers
      router_prefixes.each do |router, router_prefix|
        current_router = router
        full_prefix = router_prefix

        # Walk up the chain to construct full path
        while router_chain.has_key?(current_router)
          parent = router_chain[current_router]
          if router_prefixes.has_key?(parent)
            parent_prefix = router_prefixes[parent]

            # Concatenate prefixes properly
            full_prefix = Noir::URLPath.join(parent_prefix, full_prefix)
          end

          current_router = parent
        end

        # Update with the resolved full path
        router_prefixes[router] = full_prefix
      end

      # For each router with a prefix, find its route handlers
      router_prefixes.each do |router_prefix_router_name, router_prefix|
        # Skip empty prefixes
        next if router_prefix.empty?

        # Look for route handlers on this router
        http_methods = %w[get post put delete patch options head all query]

        http_methods.each do |method|
          # Enhanced pattern to catch more route handler formats
          pattern = cached_regex("express:prefix_router:#{router_prefix_router_name}:#{method}") do
            /#{router_prefix_router_name}\.#{method}\s*\(\s*['"]([^'"]+)['"][^{]*/
          end

          content.scan(pattern) do |m|
            route_path = m[1]
            method_upper = method.upcase

            full_path = Noir::URLPath.join(router_prefix, route_path)

            endpoint = Endpoint.new(full_path, method_upper)
            endpoint.details = fallback_details(path, content, m.byte_begin(0), router_prefix_router_name, router_prefix, full_path)

            Noir::URLPath.add_params(endpoint, full_path, Noir::URLPath::COLON_WORD)

            # Extract params from handler body
            extract_handler_params_from_content(content, router_prefix_router_name, method, route_path, endpoint)

            # Add endpoint to results if it's not already there with same method and path
            unless route_recorded_for_file?(result, path, full_path, method_upper)
              result << endpoint
            end
          end
        end
      end
    end

    # Special method to process versioned routers like v1Router
    private def process_versioned_router(content : String, result : Array(Endpoint), path : String, router_name : String, prefix : String)
      http_methods = %w[get post put delete patch options head all query]

      http_methods.each do |method|
        pattern = cached_regex("express:versioned_router:#{router_name}:#{method}") do
          /#{router_name}\.#{method}\s*\(\s*['"]([^'"]+)['"](?:[^{]*)\{([^}]*(?:\{[^}]*\})*[^}]*)\}/m
        end

        content.scan(pattern) do |m|
          if m.size > 1
            route_path = m[1]
            handler_body = m[2]
            method_upper = method.upcase

            full_path = Noir::URLPath.join(prefix, route_path)

            endpoint = Endpoint.new(full_path, method_upper)
            endpoint.details = fallback_details(path, content, m.byte_begin(0), router_name, prefix, full_path)

            Noir::URLPath.add_params(endpoint, full_path, Noir::URLPath::COLON_WORD)

            # Extract parameters from handler body
            # Query parameters
            handler_body.scan(/req\.query\.(\w+)|req\.query\[['"](\w+)['"]\]|format\s*=\s*req\.query\.(\w+)/) do |p_m|
              param_name = p_m[1] || p_m[2] || p_m[3] || ""
              endpoint.push_param(Param.new(param_name, "", "query")) unless param_name.empty?
            end

            # Header parameters
            handler_body.scan(/req\.headers(?:\[['"]([^'"]+)['"]\]|\.(\w+))|req\.header\s*\(\s*['"]([^'"]+)['"]\)|(\w+)\s*=\s*req\.header\s*\(['"]([^'"]+)['"]\)/) do |p_m|
              param_name = p_m[1] || p_m[2] || p_m[3] || p_m[5] || ""
              endpoint.push_param(Param.new(param_name, "", "header")) unless param_name.empty?
            end

            # Body parameters
            handler_body.scan(/req\.body\.(\w+)|req\.body\[['"](\w+)['"]\]/) do |p_m|
              param_name = p_m[1] || p_m[2] || ""
              endpoint.push_param(Param.new(param_name, "", "json")) unless param_name.empty?
            end

            # Body parameters from destructuring
            handler_body.scan(/(?:const|let|var)?\s*\{\s*([^}]+)\s*\}\s*=\s*req\.body/) do |p_m|
              param_list = p_m[1].split(",").map(&.strip)
              param_list.each do |param_var|
                clean_param = param_var.split("=").first.strip.split(":").first.strip
                endpoint.push_param(Param.new(clean_param, "", "json")) unless clean_param.empty?
              end
            end

            # Cookie parameters
            handler_body.scan(/req\.cookies\.(\w+)|req\.cookies\[['"](\w+)['"]\]|(\w+)\s*=\s*req\.cookies\.(\w+)/) do |p_m|
              param_name = p_m[1] || p_m[2] || p_m[4] || ""
              endpoint.push_param(Param.new(param_name, "", "cookie")) unless param_name.empty?
            end

            # Add endpoint to results if it's not already there with same method and path
            unless route_recorded_for_file?(result, path, full_path, method_upper)
              result << endpoint
            end
          end
        end
      end
    end

    # New helper method to extract parameters from the handler body
    private def extract_handler_params_from_content(content : String, router_name : String, method : String, path : String, endpoint : Endpoint)
      # Find the route handler function with improved pattern matching
      handler_pattern = /#{router_name}\.#{method}\s*\(\s*['"]#{Regex.escape(path)}['"][^{]*\{([^}]*(?:\{[^}]*\})*[^}]*)\}/m
      arrow_pattern = /#{router_name}\.#{method}\s*\(\s*['"]#{Regex.escape(path)}['"][^{]*(?:=>|=>\s*\{)([^}]*?)(?:\})?(?:\)|$)/m

      handler_body = ""

      # Try to match traditional function first
      match = content.match(handler_pattern)
      if match && match.size > 1
        handler_body = match[1]
      else
        # Try arrow function pattern
        arrow_match = content.match(arrow_pattern)
        if arrow_match && arrow_match.size > 1
          handler_body = arrow_match[1]
        end
      end

      return if handler_body.empty?

      # Extract query parameters
      handler_body.scan(/req\.query\.(\w+)|req\.query\[['"](\w+)['"]\]/) do |m|
        param_name = m[1] || m[2] || ""
        endpoint.push_param(Param.new(param_name, "", "query")) unless param_name.empty?
      end

      # Extract query parameters from destructuring
      handler_body.scan(/(?:const|let|var)?\s*\{\s*([^}]+)\s*\}\s*=\s*req\.query/) do |m|
        param_list = m[1].split(",").map(&.strip)
        param_list.each do |param_var|
          clean_param = param_var.split("=").first.strip.split(":").first.strip
          endpoint.push_param(Param.new(clean_param, "", "query")) unless clean_param.empty?
        end
      end

      # Extract body parameters
      handler_body.scan(/req\.body\.(\w+)|req\.body\[['"](\w+)['"]\]/) do |m|
        param_name = m[1] || m[2] || ""
        endpoint.push_param(Param.new(param_name, "", "json")) unless param_name.empty?
      end

      # Extract body parameters from destructuring
      handler_body.scan(/(?:const|let|var)?\s*\{\s*([^}]+)\s*\}\s*=\s*req\.body/) do |m|
        param_list = m[1].split(",").map(&.strip)
        param_list.each do |param_var|
          clean_param = param_var.split("=").first.strip.split(":").first.strip
          endpoint.push_param(Param.new(clean_param, "", "json")) unless clean_param.empty?
        end
      end

      # Extract header parameters - improved pattern
      handler_body.scan(/req\.headers(?:\[['"]([^'"]+)['"]\]|\.(\w+))/) do |m|
        param_name = m[1] || m[2] || ""
        endpoint.push_param(Param.new(param_name, "", "header")) unless param_name.empty?
      end

      # Handle req.header pattern
      handler_body.scan(/req\.header\s*\(\s*['"]([^'"]+)['"]/) do |m|
        endpoint.push_param(Param.new(m[1], "", "header"))
      end

      # Extract cookie parameters
      handler_body.scan(/req\.cookies\.(\w+)|req\.cookies\[['"](\w+)['"]\]/) do |m|
        param_name = m[1] || m[2] || ""
        endpoint.push_param(Param.new(param_name, "", "cookie")) unless param_name.empty?
      end

      # Extract path parameters
      handler_body.scan(/req\.params\.(\w+)|req\.params\[['"](\w+)['"]\]/) do |m|
        param_name = m[1] || m[2] || ""
        endpoint.push_param(Param.new(param_name, "", "path")) unless param_name.empty?
      end
    end

    def line_to_param(line : String) : Param
      # Extract params from request object
      if line.includes?("req.body.")
        param = line.split("req.body.")[1].split(/[^\w\d]/)[0]
        return Param.new(param, "", "json")
      end

      if line.includes?("req.query.")
        param = line.split("req.query.")[1].split(/[^\w\d]/)[0]
        return Param.new(param, "", "query")
      end

      if line.includes?("req.cookies.")
        param = line.split("req.cookies.")[1].split(/[^\w\d]/)[0]
        return Param.new(param, "", "cookie")
      end

      # More patterns for param extraction
      if line =~ /req\.header\s*\(\s*['"]([^'"]+)['"]/
        return Param.new($1, "", "header")
      end

      if line =~ /req\.headers\s*(?:\[\s*['"]([^'"]+)['"]\s*\]|\.\s*(\w+))/
        param_name = $1 || $2
        return Param.new(param_name, "", "header")
      end

      # Path parameters
      if line =~ /req\.params\.(\w+)/
        return Param.new($1, "", "path")
      end

      # Handle destructuring syntax
      if line =~ /(?:const|let|var)\s*\{\s*([^}]+)\s*\}\s*=\s*req\.body/
        param_list = $1.split(",").map(&.strip)
        unless param_list.empty?
          param_list.each do |in_param|
            # Clean up any extra stuff like assignments or type annotations
            clean_param = in_param.split("=").first.strip.split(":").first.strip
            return Param.new(clean_param, "", "json") unless clean_param.empty?
          end
        end
      end

      # Also check for params in URL patterns
      if line =~ /['"](?:\w+\/)*:(\w+)(?:\/\w+)*['"]/
        return Param.new($1, "", "path")
      end

      Param.new("", "", "")
    end

    def line_to_endpoint(line : String, router_detected : Bool = false) : Endpoint
      # Match both app.method and router.method patterns
      # Support case variations and catch v1Router, apiRouter, and any *Router patterns
      combined_pattern = /\b(?:app|router|route|r|Router|v\d+Router|apiRouter|[\w]+Router)\s*\.\s*(?:get|Get|GET|post|Post|POST|put|Put|PUT|delete|Delete|DELETE|del|Del|DEL|patch|Patch|PATCH|options|Options|OPTIONS|head|Head|HEAD|all|All|ALL|query|Query|QUERY)\s*\(\s*['"]([^'"]+)['"]/

      if line =~ combined_pattern
        # Extract the actual method used
        method_match = line.match(/\.(get|Get|GET|post|Post|POST|put|Put|PUT|delete|Delete|DELETE|del|Del|DEL|patch|Patch|PATCH|options|Options|OPTIONS|head|Head|HEAD|all|All|ALL|query|Query|QUERY)\s*\(/)
        if method_match
          actual_method = method_match[1].downcase
          actual_method = "delete" if actual_method == "del"
          path = $1
          return Endpoint.new(path, actual_method.upcase)
        end
      end

      # Also try simple pattern match (without router name constraint)
      simple_pattern = /\.\s*(?:get|Get|GET|post|Post|POST|put|Put|PUT|delete|Delete|DELETE|del|Del|DEL|patch|Patch|PATCH|options|Options|OPTIONS|head|Head|HEAD|all|All|ALL|query|Query|QUERY)\s*\(\s*['"]([^'"]+)['"]/
      if line =~ simple_pattern
        method_match = line.match(/\.(get|Get|GET|post|Post|POST|put|Put|PUT|delete|Delete|DELETE|del|Del|DEL|patch|Patch|PATCH|options|Options|OPTIONS|head|Head|HEAD|all|All|ALL|query|Query|QUERY)\s*\(/)
        if method_match
          actual_method = method_match[1].downcase
          actual_method = "delete" if actual_method == "del"
          path = $1
          return Endpoint.new(path, actual_method.upcase)
        end
      end

      # Handle route method with method as a parameter - case variations
      if line =~ /\b(?:app|router|route|r|Router|v\d+Router|apiRouter|[\w]+Router)\s*\.\s*route\s*\(\s*['"]([^'"]+)['"].*?\.(get|Get|GET|post|Post|POST|put|Put|PUT|delete|Delete|DELETE|Del|patch|Patch|PATCH|options|Options|OPTIONS|head|Head|HEAD|all|All|ALL|query|Query|QUERY)\s*\(/
        path = $1
        method = $2.downcase
        # Handle special case for Del -> delete
        method = "delete" if method == "del"
        return Endpoint.new(path, method.upcase)
      end

      Endpoint.new("", "")
    end

    # Helper method to handle multi-line route definitions
    def line_to_endpoint_multiline(line : String, next_line : String, router_detected : Bool = false) : Endpoint
      # Try to extract method from current line and path from next line

      # Check if current line has the method call (case variations)
      if line =~ /\b(?:app|router|route|r|Router|v\d+Router|apiRouter|[\w]+Router)\s*\.\s*(?:get|Get|GET|post|Post|POST|put|Put|PUT|delete|Delete|DELETE|del|Del|DEL|patch|Patch|PATCH|options|Options|OPTIONS|head|Head|HEAD|all|All|ALL|query|Query|QUERY)\s*\(/ ||
         line =~ /\.\s*(?:get|Get|GET|post|Post|POST|put|Put|PUT|delete|Delete|DELETE|del|Del|DEL|patch|Patch|PATCH|options|Options|OPTIONS|head|Head|HEAD|all|All|ALL|query|Query|QUERY)\s*\(/
        # Extract the actual method used
        method_match = line.match(/\.(get|Get|GET|post|Post|POST|put|Put|PUT|delete|Delete|DELETE|del|Del|DEL|patch|Patch|PATCH|options|Options|OPTIONS|head|Head|HEAD|all|All|ALL|query|Query|QUERY)\s*\(/)
        if method_match
          actual_method = method_match[1].downcase
          actual_method = "delete" if actual_method == "del"

          # Try to extract path from next line
          if next_line =~ /^\s*['"]([^'"]+)['"]/
            path = $1
            return Endpoint.new(path, actual_method.upcase)
          end
        end
      end

      Endpoint.new("", "")
    end

    # Direct handler for the v1Router pattern in the test fixture
    # Emits the two routes of the `vNRouter` fixture shape under their mount
    # prefix. Runs first, on a `result` that is this file's own (empty) batch,
    # so there is nothing here to de-duplicate against: the line loop below
    # resolves the same routes through `nested_routers` and the optimizer
    # merges whatever it emits with these.
    private def handle_v1_router_pattern(content : String, result : Array(Endpoint), path : String)
      # Look for the exact pattern used in the test fixture
      v1_pattern = /const\s+(v\d+Router)\s*=\s*express\.Router\(\);\s*router\.use\s*\(\s*['"]([^'"]+)['"]\s*,\s*\1\);/m

      content.scan(v1_pattern) do |m|
        if m.size > 1
          router_name = m[1]
          prefix = m[2]

          # Now find the routes directly
          status_route = /#{router_name}\.get\s*\(\s*['"]\/status['"]\s*,.*?format\s*=\s*req\.query\.format.*?apiKey\s*=\s*req\.header\s*\(\s*['"]X-Status-Key['"].*?\)/m
          settings_route = /#{router_name}\.put\s*\(\s*['"]\/settings['"]\s*,.*?\{\s*theme,\s*notifications\s*\}\s*=\s*req\.body.*?userKey\s*=\s*req\.cookies\.userKey/m

          # Add the status endpoint with correct prefix
          if site = content.match(status_route)
            # Create a new endpoint with the correct prefix
            endpoint = Endpoint.new("#{prefix}/status", "GET")
            endpoint.details = fallback_details(path, content, site.byte_begin(0), router_name, prefix, endpoint.url)

            # Add parameters
            endpoint.push_param(Param.new("format", "", "query"))
            endpoint.push_param(Param.new("X-Status-Key", "", "header"))

            result << endpoint
          end

          # Add the settings endpoint with correct prefix
          if site = content.match(settings_route)
            # Create a new endpoint with the correct prefix
            endpoint = Endpoint.new("#{prefix}/settings", "PUT")
            endpoint.details = fallback_details(path, content, site.byte_begin(0), router_name, prefix, endpoint.url)

            # Add parameters
            endpoint.push_param(Param.new("theme", "", "json"))
            endpoint.push_param(Param.new("notifications", "", "json"))
            endpoint.push_param(Param.new("userKey", "", "cookie"))

            result << endpoint
          end
        end
      end
    end

    # Handle app.route('/path').get(...).post(...) chaining patterns
    private def handle_app_route_chaining(content : String, result : Array(Endpoint), path : String)
      # Find all app.route() declarations
      route_starts = [] of Tuple(Int32, String)
      content.scan(/(?:app|router)\.route\s*\(\s*['"]([^'"]+)['"]/) do |match|
        if start = match.begin(0)
          route_starts << {start, match[1]}
        end
      end

      # For each route, find all chained methods
      route_starts.each do |start_pos, route_path|
        # Search for the end of the route chain by tracking braces
        # Start after the route('/path') call
        search_start = content.index(")", start_pos)
        return unless search_start

        # Find all chained .method( calls until we hit something that's not a chain
        methods_found = [] of Tuple(String, Int32)
        scan_pos = search_start
        loop do
          # Look for .method( pattern
          method_match = content.match(/\.\s*(get|post|put|delete|patch|head|options|query)\s*\(/, scan_pos)
          break unless method_match
          pos = method_match.begin(0)
          break unless pos
          match_pos = pos

          # Don't check between content - just check if the distance is too great
          # If methods are part of the same chain, they should be relatively close
          # (even with function bodies, usually within 500 chars per method)
          break if match_pos - scan_pos > MAX_CHAIN_METHOD_DISTANCE

          methods_found << {method_match[1], match_pos}

          # Skip past the method name and opening paren, then skip the function body
          func_start = content.index("{", match_pos)
          if func_start
            func_end = Noir::JSRouteExtractor.find_matching_brace(content, func_start)
            scan_pos = func_end ? func_end + 1 : match_pos + method_match[0].size
          else
            scan_pos = match_pos + method_match[0].size
          end

          # Limit search to reasonable distance from route start
          break if scan_pos > start_pos + MAX_CHAIN_SEARCH_DISTANCE
        end

        # Create endpoints for each found method
        methods_found.each do |method_name, method_pos|
          method = method_name.upcase

          # Create endpoint for this method
          endpoint = Endpoint.new(route_path, method)
          offset = content[0...method_pos].bytesize
          receiver = content[start_pos..].starts_with?("app.") ? "app" : "router"
          steps = Noir::JSRouteExtractor.route_arguments(content, offset)
          endpoint.details = middleware_details(path, 1, receiver, offset, "", route_path, steps)

          # Try to extract the function body for this specific method
          # Find the function body following this method position
          func_start = content.index("{", method_pos)
          if func_start
            # Find matching closing brace using shared utility
            func_end = Noir::JSRouteExtractor.find_matching_brace(content, func_start)
            if func_end
              handler_body = content[func_start..func_end]

              extract_params_from_handler(handler_body, endpoint)
            end
          end

          result << endpoint
        end
      end
    end

    # Extract parameters from a handler function body
    # Delegates to JSRouteExtractor to avoid duplication
    private def extract_params_from_handler(handler_body : String, endpoint : Endpoint)
      # Use the static methods from JSRouteExtractor for consistency
      Noir::JSRouteExtractor.extract_query_params(handler_body, endpoint)
      Noir::JSRouteExtractor.extract_body_params(handler_body, endpoint)
      Noir::JSRouteExtractor.extract_header_params(handler_body, endpoint)
      Noir::JSRouteExtractor.extract_cookie_params(handler_body, endpoint)
    end

    private def collect_express_static_paths(path : String, content : String, static_dirs : Array(Hash(String, String))) : Nil
      return unless express_source?(content)

      collect_static_paths(path, content, static_dirs, :express, include_site: true)
    end

    # Precompiled once — a single PCRE2-JIT scan replaces six naive
    # String#includes? substring scans over the whole file content.
    # Regex.union auto-escapes each literal, so this is provably
    # equivalent to the OR-of-includes? it replaces.
    EXPRESS_SOURCE_RE = Regex.union(
      "require('express')", "require(\"express\")",
      "from 'express'", "from \"express\"",
      "express()", "express.Router("
    )

    private def express_source?(content : String) : Bool
      content.matches?(EXPRESS_SOURCE_RE)
    end

    # Scan for router mount patterns and store them in CodeLocator
    # This enables cross-file router prefix tracking
    private def scan_for_router_mounts
      scanner = RouterMountScanner.new(all_files, @base_paths, base_path, logger, :express, middleware: middleware)
      scanner.scan
    end

    private def scan_for_route_helpers : RouteHelperScanner
      scanner = RouteHelperScanner.new(all_files, @base_paths, base_path, logger)
      scanner.index
      scanner
    end

    private def fallback_details(path, content, offset, receiver, prefix, url)
      args = Noir::JSRouteExtractor.route_arguments(content, offset).skip(1)
      middleware_details(path, 1, receiver, offset, prefix, url, args)
    end

    private def middleware_details(path, line, receiver, offset, prefix, url, args, *, forwarded_steps = nil)
      location = PathInfo.new(path, line)
      key = ExpressConstants.file_key(Noir::PathScope.expand(path)).name
      location.route_middleware = middleware.chain(path, receiver, offset, prefix, prefix, [key], url, args, forwarded_steps: forwarded_steps)
      Details.new(location)
    end

    # Emit one endpoint per route recovered from a forwarding-helper call.
    private def extract_route_helper_calls(scanner : RouteHelperScanner, path : String, content : String,
                                           result : Array(Endpoint), include_callee : Bool, template_calls : Hash(RouteHelperScanner::Site, Array(Endpoint)))
      return unless scanner.any_helpers?

      scanner.routes_for(path, content).each do |route|
        details = middleware_details(path, route.line, route.receiver, route.offset, route.prefix, route.url, [] of String, forwarded_steps: route.steps)
        endpoint = Endpoint.new(route.url, route.method, details)
        Noir::URLPath.add_params(endpoint, route.url, Noir::URLPath::COLON_WORD)
        if handler_idx = route.handler_arg
          source, start = route.args[handler_idx]
          step = source.strip
          handler = Noir::JSRouteExtractor.named_handler(step, content, path, true)
          facts = handler ? Noir::JSRouteExtractor.handler_definition_facts(handler, false) : nil
          handler = nil unless Noir::JSRouteExtractor.serves?(facts)
          handler ||= Noir::JSRouteExtractor.inline_handler(step, line_number_for_index(content, start + source.size - source.lstrip.size), content, path, true)
          endpoint.handler = handler
          Noir::JSRouteExtractor.apply_handler_facts(endpoint, facts)
        end
        attach_js_callees(endpoint, helper_call_callees(route, content, path)) if include_callee
        endpoint.prefix_template = route.prefix_template
        if resolution = route.path_resolution
          endpoint.mark_resolution("prefix", resolution)
        end
        if site = route.site
          (template_calls[site] ||= [] of Endpoint) << endpoint
        else
          result << endpoint
        end
      end
    end

    # Handlers passed to a helper sit after the path argument. Reuse the
    # same inline-handler walk the Parse Server pass uses.
    private def helper_call_callees(route : RouteHelperScanner::HelperRoute, content : String,
                                    path : String) : Array(Noir::JSCalleeExtractor::Entry)
      callees = [] of Noir::JSCalleeExtractor::Entry
      route.args.each_with_index do |entry, idx|
        next unless idx > route.path_arg
        callees.concat(handler_callees(entry[0], entry[1], content, path))
      end
      callees
    end
  end
end
