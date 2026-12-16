require "../../engines/javascript_engine"
require "../../../miniparsers/js_route_extractor"
require "../../../miniparsers/import_graph"
require "../../../miniparsers/js_loop_mount_table"
require "../../../miniparsers/js_router_bindings"
require "../../../models/code_locator"
require "../../../utils/js_literal_scanner"
require "../../../utils/top_level_split"
require "../../../utils/url_path"

module Analyzer::Javascript
  class Koa < JavascriptEngine
    analyzer_for "js_koa"

    def analyze
      reset_route_recording_index
      result = [] of Endpoint
      static_dirs = [] of Hash(String, String)
      include_callee = callees_needed?

      # koa-router mounts sub-routers through a `.routes()` middleware
      # chain that the Express-oriented mount scanner can't model:
      #   const api = new Router()
      #   api.use(usersRouter)                 // usersRouter = require('./users-router')
      #   router.use('/api', api.routes())     // api aggregated under /api
      # Resolve those chains up front and seed each imported child file's
      # prefix into CodeLocator so the per-file pass emits `/api/users`
      # instead of a bare `/users`.
      resolve_koa_mount_prefixes

      # A package that names `@strapi/*` is Strapi's own: the strapi tech owns
      # its route objects and serves them under `/api`, `/admin` or
      # `/<plugin>`, so the raw path read below would be a second, unprefixed
      # copy that nothing serves.
      strapi_owners = js_package_owners(["@strapi/"])

      parallel_file_scan([".js", ".ts", ".mts", ".cts", ".mjs", ".cjs"]) do |path|
        content = read_file_content(path)
        next if Noir::JSRouteExtractor.other_shared_extractor_framework?(content, :koa)
        parser_endpoints = Noir::JSRouteExtractor.extract_routes(path, content, @is_debug,
          include_callees: include_callee, koa_bindings: true)
        parser_endpoints.each do |endpoint|
          if endpoint.details.code_paths.empty?
            endpoint.details = Details.new(PathInfo.new(path))
          end

          Noir::URLPath.add_params(endpoint, endpoint.url, Noir::URLPath::COLON_WORD)
          result << endpoint
        end

        collect_static_paths(path, content, static_dirs, :koa)

        # Strapi-style declarative routes: `{ method: 'GET',
        # path: '/foo', handler: '...' }` object literals,
        # typically exported as an array from
        # `<plugin>/server/routes/**/*.js`. The verb DSL (`app.get`,
        # `router.post`) doesn't fire on these — strapi/strapi
        # parks ~38 such routes per plugin that the shared
        # JSRouteExtractor would otherwise miss.
        extract_strapi_routes(path, content, result) unless owned_by_js_package?(path, strapi_owners)
      rescue e
        logger.debug "Parser failed for #{path}: #{e.message}, falling back to regex"
        analyze_with_regex(path, result, static_dirs)
      end

      # Process static directories to create endpoints for static files
      process_js_static_dirs(static_dirs, result)

      result
    end

    KOA_USE_CALL_RE     = /([A-Za-z_$][\w$]*)\s*\.\s*use\s*\(/
    KOA_PREFIX_ARG_RE   = /\A['"]([^'"]+)['"]\z/
    KOA_ROUTES_ARG_RE   = /\A([A-Za-z_$][\w$]*)\s*\.\s*routes\s*\(\s*\)\z/
    KOA_BARE_ARG_RE     = /\A(\w+)\z/
    KOA_FACTORY_CALL_RE = /\b(?:const|let|var)\s+(\w+)\s*=\s*(?:await\s+)?(\w+)\s*\(/
    # koa-mount: `app.use(mount('/api', api))`, `app.use(mount(routes))`.
    KOA_MOUNT_ARG_RE = /\A\w*[mM]ount\s*\(\s*(?:['"]([^'"]*)['"]\s*,\s*)?(\w+)\s*\)\z/
    # `const api = new Router({ prefix: '/api' })`
    KOA_CTOR_PREFIX_RE = /(\w+)\s*=\s*new\s+\w*Router\s*\(\s*\{[^}]*?\bprefix\s*:\s*['"]([^'"]+)['"]/
    # A barrel that forwards its default: `export { default } from './x'`,
    # `module.exports = require('./x')`.
    KOA_DEFAULT_REEXPORT_RE = /\bexport\s*\{\s*default(?:\s+as\s+default)?\s*\}\s*from\s*['"]([^'"]+)['"]|\bmodule\.exports\s*=\s*require\s*\(\s*['"]([^'"]+)['"]\s*\)/
    MAX_KOA_REEXPORT_DEPTH  = 5

    # Resolve koa-router / koa-mount cross-file mount prefixes and seed them
    # into CodeLocator under each mounted file's key. The mounts form one
    # graph across files: `web.ts` mounts the `api` app at `/api`, `api.ts`
    # hands its router the app's prefix (`api.use(router.routes())`), and
    # that router mounts `documents.routes()` at `/`. Nodes are a file (what
    # its default import names), a named export, or a binding local to one
    # file; a file's bindings that no in-file mount targets start at the
    # file's own prefix.
    private def resolve_koa_mount_prefixes
      locator = CodeLocator.instance
      edges = [] of Tuple(String, String, String)
      keys = Hash(String, Noir::LocatorKey(Array(String))).new

      # Functions that take a router parameter (`registerBilling(r)`), by
      # file: a call handing them a router binds the parameter.
      sources = Hash(String, String).new
      functions = Hash(String, Array(Noir::JSRouterBindings::FunctionDef)).new
      all_files.each do |path|
        next unless [".js", ".ts", ".mts", ".cts", ".mjs", ".cjs"].any? { |ext| path.ends_with?(ext) }
        content = read_file_content(path)
        next if Noir::JSRouteExtractor.test_file?(path, content)
        next if Noir::JSRouteExtractor.minified_content?(content)
        sources[path] = content = Noir::JSRouteExtractor.strip_js_comments(content)
        defs = Noir::JSRouterBindings.functions(content).reject(&.params.empty?)
        functions[path] = defs unless defs.empty?
      rescue e
        logger.debug "koa router helper scan failed for #{path}: #{e.message}"
      end
      # A helper that only hands its router on (`registerAdmin(r)` calling
      # `registerAudit(r)`) is one once its callee is.
      helpers = Hash(String, Array(Noir::JSRouterBindings::FunctionDef)).new
      helper_names = Set(String).new
      MAX_KOA_REEXPORT_DEPTH.times do
        found = functions.to_h do |path, defs|
          {path, defs.select { |func| func.params.any? { |param| Noir::JSRouterBindings.router_param?(sources[path], func, param, helper_names) } }}
        end.reject { |_, defs| defs.empty? }.transform_keys { |path| Noir::PathScope.expand(path) }
        names = found.values.flat_map(&.map(&.name)).to_set
        helpers = found
        break if names == helper_names
        helper_names = names
      end

      sources.each do |path, content|
        # Cheap text gate before the compiled call pattern; JS permits spaces
        # around `.` and before `(` in both `.use()` and `.routes()` calls.
        mounts = content.includes?("use") && (content.includes?("routes") || content.includes?("ount")) && content.matches?(KOA_USE_CALL_RE)
        next unless mounts || helper_names.any? { |name| content.includes?(name) }

        # Map local identifiers to the router file they import.
        imports = Hash(String, String).new
        boundary = import_boundary_for(path)
        record_import = ->(var : String, spec : String) do
          resolved = Noir::ImportGraph.resolve_relative_import(path, spec, boundary: boundary)
          imports[var] = default_export_file(resolved, boundary) if resolved
        end
        content.scan(/(?:const|let|var)\s+(\w+)\s*=\s*require\s*\(\s*['"]([^'"]+)['"]\s*\)/) do |m|
          record_import.call(m[1], m[2]) if m.size >= 3
        end
        content.scan(/import\s+(\w+)\s+from\s+['"]([^'"]+)['"]/) do |m|
          record_import.call(m[1], m[2]) if m.size >= 3
        end
        # Routers imported by name (`const { usersRouter } = require(…)`,
        # `import { router as users } from …`) keep the exported name: the
        # route extractor maps it back to the binding the routes are on.
        named_imports = Hash(String, Tuple(String, String)).new
        content.scan(/(?:(?:const|let|var)\s*\{([^}]*)\}\s*=\s*require\s*\(|import\s*\{([^}]*)\}\s*from)\s*['"]([^'"]+)['"]/) do |m|
          resolved = Noir::ImportGraph.resolve_relative_import(path, m[3], boundary: boundary)
          next unless resolved
          (m[1]? || m[2]).split(',').each do |item|
            parts = item.strip.split(/\s*:\s*|\s+as\s+/)
            named_imports[parts.last] = named_export_target(resolved, parts.first, boundary) if parts.all?(&.matches?(/\A[A-Za-z_$][\w$]*\z/))
          end
        end
        # A router returned by an imported factory (`const items =
        # initItemsRouter()`) is that factory's router.
        content.scan(KOA_FACTORY_CALL_RE) do |m|
          if file = imports[m[2]]?
            imports[m[1]] = file
          elsif named = named_imports[m[2]]?
            named_imports[m[1]] = named
          end
        end

        node_for = ->(var : String) do
          if file = imports[var]?
            node = "file:#{Noir::PathScope.expand(file)}"
            keys[node] ||= Analyzer::Javascript::ExpressConstants.file_key(Noir::PathScope.expand(file))
            node
          elsif named = named_imports[var]?
            node = "export:#{named[0]}##{named[1]}"
            keys[node] ||= Analyzer::Javascript::ExpressConstants.function_key(Noir::PathScope.expand(named[0]), named[1])
            node
          else
            "local:#{path}##{var}"
          end
        end

        # Collect mount edges: parent.use('/prefix', child[.routes()]),
        # parent.use(mount('/prefix', child)) and the no-prefix forms. Every
        # `child.routes()` argument is a router (`use('/u', auth,
        # users.routes(), users.allowedMethods())`); a bare `child` only as
        # the sole router argument. A `factory()` call (e.g. `bodyParser()`)
        # is middleware. The parent's own `new Router({ prefix })` precedes
        # the mount path.
        ctor_prefixes = Hash(String, String).new
        content.scan(KOA_CTOR_PREFIX_RE) { |m| ctor_prefixes[m[1]] = m[2] }
        file_edges = [] of Tuple(String, String, String)
        # `for (const [p, r] of [['/users', users], …]) tbl.use(p, r.routes())`
        if mounts
          Noir::JSLoopMountTable.expand(content, Set(String).new, koa: true).each do |at, loop_mounts|
            parent = content[at..].match(/\A[A-Za-z_$][\w$]*/).try(&.[0]) || next
            loop_mounts.each do |mount|
              file_edges << {parent, Noir::URLPath.join(ctor_prefixes[parent]? || "", mount.prefix), mount.router}
            end
          end
        end
        content.scan(KOA_USE_CALL_RE) do |m|
          next unless mounts
          args = Noir::JSLiteralScanner.extract_paren_content_at_byte(content, m.byte_end(0)).try(&.content)
          next unless args
          parts = Noir::TopLevelSplit.split(args, ',', Noir::TopLevelSplit::Rules::JS_POSITIONAL_ARGS).map(&.strip)
          mount = ""
          if literal = parts.first?.try(&.match(KOA_PREFIX_ARG_RE))
            mount = literal[1]
            parts.shift
          end
          mount = Noir::URLPath.join(ctor_prefixes[m[1]]? || "", mount)
          parts.each do |part|
            if mounted = part.match(KOA_MOUNT_ARG_RE)
              file_edges << {m[1], Noir::URLPath.join(mount, mounted[1]? || ""), mounted[2]}
            elsif child = part.match(KOA_ROUTES_ARG_RE) || (parts.size == 1 ? part.match(KOA_BARE_ARG_RE) : nil)
              file_edges << {m[1], mount, child[1]}
            end
          end
        end
        call_edges = helper_call_edges(path, content, boundary, helpers, imports, named_imports, node_for, keys)
        next if file_edges.empty? && call_edges.empty?

        in_file_children = file_edges.map(&.[2]).to_set
        file_node = "file:#{Noir::PathScope.expand(path)}"
        file_edges.each do |parent, mount, child|
          # `a.use('/x', b.routes())` with `a` imported mounts onto a's file.
          parent_node = node_for.call(parent)
          edges << {file_node, "", parent_node} if parent_node.starts_with?("local:") && !in_file_children.includes?(parent)
          edges << {parent_node, mount, node_for.call(child)}
        end
        call_edges.each do |name, parent_node, mount, child_node|
          edges << {file_node, "", parent_node} if parent_node.starts_with?("local:") && !in_file_children.includes?(name)
          edges << {parent_node, mount, child_node}
        end
      rescue e
        logger.debug "koa mount prefix resolution failed for #{path}: #{e.message}"
      end
      return if edges.empty?

      prefixes = resolve_mount_edge_prefixes(edges.uniq)
      keys.each do |node, key|
        prefixes[node]?.try &.each do |prefix|
          next if prefix.empty?
          locator.push(key, prefix) unless locator.all(key).includes?(prefix)
        end
      end
    end

    # Edges binding a helper's router parameter to each call's argument:
    # `registerBilling(bill)` mounts `bill`'s own prefix onto the parameter
    # `r` of `registerBilling`, wherever that function is defined. An
    # argument that is the caller's own router parameter chains the helpers.
    # Each edge is {argument name, argument node, mount, parameter node}.
    private def helper_call_edges(path : String, content : String, boundary : String?,
                                  helpers : Hash(String, Array(Noir::JSRouterBindings::FunctionDef)),
                                  imports : Hash(String, String), named_imports : Hash(String, Tuple(String, String)),
                                  node_for : Proc(String, String), keys : Hash(String, Noir::LocatorKey(Array(String)))) : Array(Tuple(String, String, String, String))
      result = [] of Tuple(String, String, String, String)
      # Callee name in this file => {defining file, helper}.
      targets = Hash(String, Tuple(String, Noir::JSRouterBindings::FunctionDef)).new
      helpers[Noir::PathScope.expand(path)]?.try &.each { |func| targets[func.name] ||= {path, func} }
      named_imports.each do |local, (file, name)|
        func = helpers[Noir::PathScope.expand(file)]?.try(&.find(&.name.==(name))) || next
        targets[local] = {file, func}
      end
      imports.each do |local, file|
        func = helpers[Noir::PathScope.expand(file)]?.try do |defs|
          name = sources_default_function(file)
          defs.find(&.name.==(name))
        end || next
        targets[local] = {file, func}
      end
      return result if targets.empty?

      defs = Noir::JSRouterBindings.functions(content)
      decls = Noir::JSRouterBindings.router_decls(content, defs)
      repeated = decls.map(&.name).tally.select { |_, count| count > 1 }.keys.to_set
      Noir::JSRouterBindings.calls(content, targets.keys.to_set).each do |call|
        file, func = targets[call.callee]
        caller = Noir::JSRouterBindings.enclosing(defs, call.pos)
        call.args.each_with_index do |arg, i|
          next unless arg && (param = func.params[i]?)
          next if param.empty?
          param_node = "param:#{Noir::PathScope.expand(file)}##{func.name}##{param}"
          keys[param_node] ||= Analyzer::Javascript::ExpressConstants.param_key(Noir::PathScope.expand(file), func.name, param)
          if caller && caller.params.includes?(arg)
            caller_node = "param:#{Noir::PathScope.expand(path)}##{caller.name}##{arg}"
            keys[caller_node] ||= Analyzer::Javascript::ExpressConstants.param_key(Noir::PathScope.expand(path), caller.name, arg)
            result << {arg, caller_node, "", param_node}
          elsif decl = Noir::JSRouterBindings.decl_at(decls, arg, call.pos)
            # Same-named routers in different functions are different
            # bindings.
            node = repeated.includes?(arg) ? "local:#{path}##{arg}@#{decl.pos}" : node_for.call(arg)
            result << {arg, node, decl.prefix, param_node}
          elsif imports.has_key?(arg) || named_imports.has_key?(arg)
            result << {arg, node_for.call(arg), "", param_node}
          end
        end
      end
      result
    end

    private def sources_default_function(file : String) : String?
      Noir::JSRouterBindings.default_function(read_file_content(file))
    rescue
      nil
    end

    # The {file, name} a named import of `name` from `file` resolves to,
    # followed through `export { a as b } from './x'` barrels.
    private def named_export_target(file : String, name : String, boundary : String?, depth : Int32 = 0) : Tuple(String, String)
      return {file, name} if depth >= MAX_KOA_REEXPORT_DEPTH
      content = Noir::JSRouteExtractor.strip_js_comments(read_file_content(file))
      specifier, original = Noir::JSRouterBindings.reexport(content, name) || return {file, name}
      target = Noir::ImportGraph.resolve_relative_import(file, specifier, boundary: boundary) || return {file, name}
      named_export_target(target, original, boundary, depth + 1)
    rescue
      {file, name}
    end

    # The file whose routes a default import of `file` names, followed
    # through default re-export barrels.
    private def default_export_file(file : String, boundary : String?, depth : Int32 = 0) : String
      return file if depth >= MAX_KOA_REEXPORT_DEPTH
      content = read_file_content(file)
      return file unless content.includes?("default") || content.includes?("module.exports")
      m = Noir::JSRouteExtractor.strip_js_comments(content).match(KOA_DEFAULT_REEXPORT_RE) || return file
      target = Noir::ImportGraph.resolve_relative_import(file, m[1]? || m[2], boundary: boundary) || return file
      default_export_file(target, boundary, depth + 1)
    rescue
      file
    end

    # Match Strapi's declarative route entries: object literals
    # whose `method:` and `path:` keys sit on adjacent lines. Both
    # keys are bare identifiers (Strapi never quotes them) and the
    # values are single-quoted strings (the convention across every
    # `@strapi/plugin-*` route file).
    private def extract_strapi_routes(path : String, content : String, result : Array(Endpoint))
      return unless strapi_route_candidate?(content)
      # The verb-DSL pass above already refuses test files; this one read them.
      return if Noir::JSRouteExtractor.test_stub_only?(path, content)

      seen = Set(Tuple(String, String, Int32)).new
      # `path: /* x */ '/p'` and commented-out entries; lines are kept.
      lines = Noir::JSRouteExtractor.strip_js_comments(content).lines
      lines.each_with_index do |line, index|
        next unless m = line.match(/^\s*method:\s*['"]([A-Z]+)['"]\s*,?/)
        method = m[1].upcase
        next unless ["GET", "POST", "PUT", "DELETE", "PATCH", "HEAD", "OPTIONS"].includes?(method)
        # Strapi route objects carry `method`, `path`, and `handler`.
        # Requiring the handler keeps generic HTTP client/config objects
        # like `{ method: 'GET', path: '/health' }` from becoming Koa
        # endpoints just because the project imports Koa elsewhere.
        path_str = nil.as(String?)
        handler_seen = false
        object_depth = 1
        (0..16).each do |off|
          next unless idx = index + off
          next unless idx < lines.size
          candidate = lines[idx]
          if pm = candidate.match(/(?:^\s*|[,{]\s*)path:\s*['"]([^'"]+)['"]/)
            path_str = pm[1]
          end
          handler_seen = true if candidate.match(/(?:^\s*|[,{]\s*)handler:\s*['"][^'"]+['"]/)
          if off > 0
            object_depth += candidate.count('{') - candidate.count('}')
            break if object_depth <= 0
          end
        end
        next unless route_path = path_str
        next unless handler_seen
        # Skip duplicate (same triple already emitted for this file).
        key = {method, route_path, index + 1}
        next unless seen.add?(key)

        details = Details.new(PathInfo.new(path, index + 1))
        endpoint = Endpoint.new(route_path, method, details)
        Noir::URLPath.add_params(endpoint, route_path, Noir::URLPath::COLON_WORD)
        result << endpoint
      end
    end

    private def strapi_route_candidate?(content : String) : Bool
      content.includes?("method:") &&
        content.includes?("path:") &&
        content.includes?("handler:")
    end

    private def analyze_with_regex(path : String, result : Array(Endpoint), static_dirs : Array(Hash(String, String)) = [] of Hash(String, String))
      file_content = read_file_content(path)
      # Regex for Koa router: router.get('/path', ...) or app.get('/path', ...)
      # Covers .get, .post, .put, .del, .patch, .all
      # Also captures router prefixes like router.use('/prefix', subRouter.routes())

      router_prefixes = {} of String => String # To store router variable name and its prefix

      collect_static_paths(path, file_content, static_dirs, :koa)

      # Detect router prefixes
      # Example: const adminRouter = new Router({ prefix: '/admin' });
      # Example: router.use('/api/v1', apiV1Router.routes());
      file_content.scan(/const\s+(\w+)\s*=\s*new\s+Router\(\s*{\s*prefix:\s*['"]([^'"]+)['"]\s*}\s*\)/) do |match|
        router_name = match[1]
        prefix = match[2]
        router_prefixes[router_name] = prefix
      end

      file_content.scan(/(\w+)\.use\s*\(\s*['"]([^'"]+)['"]\s*,\s*(\w+)\.routes\(\s*\)/) do |match|
        parent_router = match[1] # This could be app or another router
        prefix = match[2]
        child_router_name = match[3]

        base_prefix = router_prefixes.fetch(parent_router, "")
        full_prefix = File.join(base_prefix, prefix)
        router_prefixes[child_router_name] = full_prefix
      end

      # Detect routes
      # Example: router.get('/users', ctx => { ... });
      # Example: app.get('/status', async (ctx) => { ... });
      file_content.scan(/(?:(\w+)\.|app\.)(get|post|put|delete|del|patch|all)\s*\(\s*['"]([^'"]+)['"]/) do |match|
        router_var = match[1] # Can be nil if it's app.get directly
        http_method = Noir::JSRouteExtractor.normalize_http_method(match[2])
        route_path = match[3]

        current_prefix = ""
        if router_var && router_prefixes.has_key?(router_var)
          current_prefix = router_prefixes[router_var]
        end

        full_path = File.join(current_prefix, route_path)
        full_path = "/" if full_path.empty? # Handle empty path case
        full_path = "/#{full_path}" unless full_path.starts_with?('/')

        endpoint = Endpoint.new(full_path, http_method)
        details = Details.new(PathInfo.new(path, 1)) # Approximate line number
        endpoint.details = details

        # Extract path parameters from the route_path itself
        Noir::URLPath.add_params(endpoint, route_path, Noir::URLPath::COLON_WORD)

        extract_koa_params_from_content(file_content, router_var || "app", match[2], route_path, endpoint)

        unless route_recorded_for_file?(result, path, full_path, http_method)
          result << endpoint
        end
      end
    end

    # Extract parameters from Koa handler body
    private def extract_koa_params_from_content(content : String, router_name : String, method : String, path : String, endpoint : Endpoint)
      # Find the route handler function
      handler_pattern = /#{Regex.escape(router_name)}\.#{method}\s*\(\s*['"]#{Regex.escape(path)}['"][^{]*\{([^}]*(?:\{[^}]*\})*[^}]*)\}/m

      match = content.match(handler_pattern)
      return unless match && match.size > 1

      handler_body = match[1]
      return if handler_body.empty?

      # Extract query parameters - Koa style: ctx.query.X, ctx.query['X'], ctx.request.query.X
      handler_body.scan(/ctx\.query\.(\w+)/) do |m|
        endpoint.push_param(Param.new(m[1], "", "query"))
      end

      handler_body.scan(/ctx\.query\s*\[\s*['"]([^'"]+)['"]\s*\]/) do |m|
        endpoint.push_param(Param.new(m[1], "", "query"))
      end

      handler_body.scan(/ctx\.request\.query\.(\w+)/) do |m|
        endpoint.push_param(Param.new(m[1], "", "query"))
      end

      # Extract body parameters - Koa style: ctx.request.body.X, const { X } = ctx.request.body
      handler_body.scan(/ctx\.request\.body\.(\w+)/) do |m|
        endpoint.push_param(Param.new(m[1], "", "json"))
      end

      handler_body.scan(/(?:const|let|var)\s*\{\s*([^}]+)\s*\}\s*=\s*ctx\.request\.body/) do |m|
        params = m[1].split(",").map(&.strip)
        params.each do |param|
          clean_param = param.split("=").first.strip.split(":").first.strip
          endpoint.push_param(Param.new(clean_param, "", "json")) unless clean_param.empty?
        end
      end

      # Extract header parameters - Koa style: ctx.headers['X'], ctx.header['X'], ctx.get('X')
      handler_body.scan(/ctx\.headers\s*\[\s*['"]([^'"]+)['"]\s*\]/) do |m|
        endpoint.push_param(Param.new(m[1], "", "header"))
      end

      handler_body.scan(/ctx\.header\s*\[\s*['"]([^'"]+)['"]\s*\]/) do |m|
        endpoint.push_param(Param.new(m[1], "", "header"))
      end

      handler_body.scan(/ctx\.get\s*\(\s*['"]([^'"]+)['"]\s*\)/) do |m|
        endpoint.push_param(Param.new(m[1], "", "header"))
      end

      # Extract cookie parameters - Koa style: ctx.cookies.get('X')
      handler_body.scan(/ctx\.cookies\.get\s*\(\s*['"]([^'"]+)['"]\s*\)/) do |m|
        endpoint.push_param(Param.new(m[1], "", "cookie"))
      end

      # Extract path parameters from ctx.params.X
      handler_body.scan(/ctx\.params\.(\w+)/) do |m|
        endpoint.push_param(Param.new(m[1], "", "path"))
      end
    end
  end
end
