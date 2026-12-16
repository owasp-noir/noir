require "../models/endpoint"
require "../minilexers/js_lexer"
require "../utils/url_path/params"
require "./js_mount_prefix"
require "./js_registrar_defaults"
require "./js_loop_mount_table"
require "../utils/top_level_split"
require "../utils/js_literal_scanner"
require "set"

module Noir
  # JSRoutePattern represents a JavaScript framework route pattern
  class JSRoutePattern
    getter method : String
    property path : String
    getter raw_path : String
    # CHAR index of the route's receiver token — or, for a link of a
    # `route('/x').get(...).post(...)` chain, of that link's own verb, so
    # each verb reports its own line and handler.
    getter start_pos : Int32
    property receiver : String = ""
    property? pathless : Bool = false
    getter params : Array(Param)
    # A RegExp literal route (`router.get(/^\/item\/(\d+)$/, ...)`); its
    # path is the pattern, which the extractor marks `kind: "regex"`.
    property? regex : Bool = false

    def initialize(@method : String, @path : String, raw_path : String? = nil, @start_pos : Int32 = -1)
      @raw_path = raw_path || @path
      @params = [] of Param
    end

    def push_param(param : Param)
      @params << param
    end
  end

  # JSParser is a simple parser for JavaScript route-related patterns
  class JSParser
    @tokens : Array(JSToken) = [] of JSToken
    @position : Int32 = 0
    @framework : Symbol = :unknown
    @constants : Hash(String, String) = {} of String => String
    @current_route_path : String? = nil
    @current_route_paths : Array(String)? = nil # For multi-prefix support in route chains
    @current_route_start_idx : Int32? = nil
    @current_route_raw_path : String? = nil
    getter router_prefixes : Hash(String, Array(String)) = Hash(String, Array(String)).new { |h, k| h[k] = [] of String }
    @express_routers = Set(String).new
    @loop_calls : Hash(Int32, JSRegistrarDefaults::Loop)?
    @named_route_receivers = Set(String).new
    # Slash-less koa-router paths accepted by `route_path_entries_from_args`;
    # the final `valid_route_path?` filter would otherwise drop them.
    @bare_route_paths = Set(String).new
    # Receivers this file explicitly builds a router from (`x =
    # express.Router()`, `x = new Router()`, `x = express()`), as opposed
    # to the ones inferred from a verb call — every `request.get(...)`
    # would otherwise vouch for itself as a router.
    @explicit_router_vars = Set(String).new
    # Unlike a receiver's name, a client constructor identifies its HTTP
    # calls even when the file also imports a server framework.
    @explicit_client_vars = Set(String).new
    # child => parents of this file's `parent.use('/p', child)` mounts, kept
    # after `parse_routes` so a caller can walk a sub-router up to the
    # router the file exports.
    @router_parents = {} of String => Array(String)
    # For consumers of registration evidence, retain the call site chosen
    # for each same-file prefix as it is composed by resolve_full_prefixes.
    record LocalMount, receiver : String, child : String, prefix : String, start_pos : Int32, parent_prefix : String = ""
    @local_sites = {} of Tuple(String, String, String) => LocalMount
    getter local_chains = {} of Tuple(String, String) => Array(LocalMount)

    @supports_named_routes : Bool = false
    # koa-router only (`koa_bindings`): each `const|let|var r = new …Router(…)`
    # of a name declared more than once, with its own prefix and block, so a
    # route takes the prefix of the binding in scope rather than of every
    # same-named router in the file.
    record RouterDecl, prefix : String, scope_start : Int32, scope_end : Int32
    @router_decls = {} of String => Array(RouterDecl)
    @prefix_called = Set(String).new
    # Paths `format_regex_path` made from a RegExp literal that is still a
    # pattern, so `parse_routes` can mark the routes built on them.
    @regex_paths = Set(String).new

    private struct PathEntry
      getter path : String
      getter? is_regex : Bool

      def initialize(@path : String, @is_regex : Bool)
      end
    end

    private def http_method_name?(value : String) : Bool
      case value.downcase
      when "get", "post", "put", "delete", "options", "head", "patch", "del", "all", "query"
        true
      else
        false
      end
    end

    private def http_method?(token : JSToken) : Bool
      token.type == :http_method || (token.type == :keyword && token.value == "delete")
    end

    # A route verb: an HTTP method, or Restify's `opts` (OPTIONS) called on
    # a server or router in a Restify file — `opts` is far too common a name
    # to read as one anywhere else.
    private def route_verb?(token : JSToken, receiver : String) : Bool
      http_method?(token) ||
        (@framework == :restify && token.value == "opts" && routing_receiver?(receiver))
    end

    # `this_receiver_ok` is false for a file with no server-framework import:
    # there a bare `this.post('/x', data)` is the outbound call of an API
    # client class (`class ProjectService extends APIService`), not a route,
    # unless it passes an inline function or a method reference
    # (`this_handler_arg?`: Unleash's controllers `this.get('/', this.getTags)`
    # import only a local base class).
    # `constants` seeds what the file's own declarations cannot give, such as
    # a constant imported from another module.
    # `on_routes` reads Hono's `app.on(method, path, handler)` as a route;
    # in any other framework's file `.on(` is an event listener.
    def initialize(@source : String, @this_receiver_ok : Bool = true, constants : Hash(String, String)? = nil,
                   @resolve_mount_prefixes : Bool = false, @mount_middleware : Proc(String, Bool)? = nil,
                   mount_constants : Hash(String, String)? = nil, @source_path : String = "source.tsx", @on_routes : Bool = false, @record_middleware : Bool = false,
                   @koa_bindings : Bool = false)
      source = @source
      lexer = JSLexer.new(source)
      @tokens = drop_type_arguments(lexer.tokenize)
      @supports_named_routes = source.includes?("koa-router") || source.includes?("@koa/router")
      @mount_constants = mount_constants || constants || {} of String => String
      @constants.merge!(constants) if constants
      # Extract constants from the source
      extract_constants
    end

    # `app.post<{ Body: T }>('/x', …)`: a TypeScript type-argument list
    # between a member call's name and its `(` hides the call from every
    # route shape, so it is dropped. Only a `<` right after `.name` whose
    # matching `>` is directly followed by `(` qualifies; a comparison
    # (`a.length < n) { … } if (b > (c))`) unbalances a bracket first.
    private def drop_type_arguments(tokens : Array(JSToken)) : Array(JSToken)
      return tokens unless tokens.any? { |token| token.type == :unknown && token.value == "<" }
      kept = Array(JSToken).new(tokens.size)
      idx = 0
      while idx < tokens.size
        token = tokens[idx]
        if token.type == :unknown && token.value == "<" && idx >= 2 && tokens[idx - 2].type == :dot &&
           tokens[idx - 1].value.matches?(/\A[A-Za-z_$][\w$]*\z/) && (close = type_argument_end(tokens, idx))
          idx = close + 1
          next
        end
        kept << token
        idx += 1
      end
      kept
    end

    MAX_TYPE_ARGUMENT_TOKENS = 512

    # Tokens that cannot sit at the top level of a type-argument list but do
    # follow a comparison (`a.b < 2` + newline + `app.get(…)` under ASI).
    STATEMENT_KEYWORDS = Set{"const", "let", "var", "return", "if", "else", "for", "while", "switch", "try", "catch",
                             "finally", "throw", "function", "class", "import", "export", "break", "continue", "do",
                             "case", "default", "yield", "await", "async"}

    private def type_argument_end(tokens : Array(JSToken), open : Int32) : Int32?
      angle = 0
      nesting = 0
      conditional = false
      limit = Math.min(tokens.size - 1, open + MAX_TYPE_ARGUMENT_TOKENS)
      idx = open
      while idx < limit
        token = tokens[idx]
        case token.type
        when :lparen, :lbrace, :lbracket
          # A call (`now(`, `app.get(`, `router.delete(`) at the top level: types never call.
          if nesting == 0 && token.type == :lparen &&
             ({:identifier, :http_method}.includes?(tokens[idx - 1].type) || tokens[idx - 2].type == :dot)
            return
          end
          nesting += 1
        when :rparen, :rbrace, :rbracket
          nesting -= 1
          return if nesting < 0
        when :semicolon
          # `{ Params: P; Body: B }` separates members; outside a bracket it ends a statement.
          return if nesting == 0
        when :keyword
          if nesting == 0
            return if STATEMENT_KEYWORDS.includes?(token.value)
            conditional = true if token.value == "extends"
          end
        when :assign
          # `() => T` is a type; `=`, `==` at the top level are not.
          next_token = tokens[idx + 1]
          arrow = next_token.value == ">" && next_token.position == token.position + 1
          return if nesting == 0 && !arrow
        when :unknown
          if token.value == "<"
            angle += 1
          elsif token.value == ">" && !(tokens[idx - 1].type == :assign && tokens[idx - 1].position == token.position - 1)
            angle -= 1
            if angle == 0
              return nesting == 0 && tokens[idx + 1].type == :lparen ? idx : nil
            end
          elsif nesting == 0
            # A ternary (`T extends U ? A : B` is the only typed `?`), `&&`, `||`.
            return if token.value == "?" && !conditional
            previous = tokens[idx - 1]
            if (token.value == "&" || token.value == "|") && previous.value == token.value &&
               previous.position == token.position - 1
              return
            end
          end
        end
        idx += 1
      end
      nil
    end

    # The router nearest to `router` (itself first, then the routers it is
    # mounted on, breadth-first) for which the block holds. Only meaningful
    # after `parse_routes`.
    def nearest_ancestor(router : String, &) : String?
      seen = Set{router}
      queue = [router]
      until queue.empty?
        name = queue.shift
        return name if yield name
        @router_parents[name]?.try do |parents|
          parents.each { |parent| queue << parent if seen.add?(parent) }
        end
      end
      nil
    end

    # A file mount belongs to its default export when that binding is
    # known. Another router in the same module may have no mount at all.
    def unmounted_express_router?(receiver : String, file_mounted : Bool, default_export : String?) : Bool
      return false unless @express_routers.includes?(receiver)
      nearest_ancestor(receiver) do |owner|
        !@express_routers.includes?(owner) || (file_mounted && (!default_export || default_export == owner))
      end.nil?
    end

    def detect_framework : Symbol
      # Check if any tokens match framework patterns
      @tokens.each do |token|
        case token.value
        when "express"
          return :express
        when "fastify"
          return :fastify
        when "restify"
          return :restify
        end
      end
      :unknown
    end

    @hit_max_iterations : Bool = false

    def hit_max_iterations?
      @hit_max_iterations
    end

    def parse_routes : Array(JSRoutePattern)
      routes = [] of JSRoutePattern
      @framework = detect_framework

      # Add a maximum iteration count to prevent infinite loops
      # Every iteration advances at least one token, so this is only a
      # safety net. A fixed 10000 silently dropped the second-pass routes
      # (Restify `{ path }` specs) of any file past ~10k tokens.
      max_iterations = @tokens.size + 10_000
      iterations = 0

      # Track router mount paths: router_variable_name => array of prefix_paths (supports multi-mount)
      router_prefixes = Hash(String, Array(String)).new { |h, k| h[k] = [] of String }
      router_parents = Hash(String, Array(String)).new { |h, k| h[k] = [] of String } # For nested routers (child => parents)
      router_variables = Set(String).new                                              # Track which identifiers are routers

      # Pre-scan: identify router variables by looking for:
      # 1. Variables assigned from express.Router()
      # 2. Variables that have route methods called on them (.get, .post, etc.)
      @named_route_receivers.clear
      @explicit_router_vars.clear
      @explicit_client_vars.clear
      identify_router_variables(router_variables)
      identify_named_route_receivers(router_variables)
      scan_router_constructor_prefixes(router_prefixes, router_variables, router_parents)

      # First pass: scan for router.use("/prefix", ..., routerVariable) patterns
      # Handles middleware chains like app.use('/api', auth, router)
      # Express only: `for (const [p, r] of Object.entries(table)) app.use(p, r)`
      # mounts each entry of a certain literal table (see JSLoopMountTable).
      loop_mounts = if @resolve_mount_prefixes
                      JSLoopMountTable.expand(@source, @express_routers)
                    elsif @koa_bindings
                      JSLoopMountTable.expand(@source, Set(String).new, koa: true)
                    end
      idx = 0
      while idx < @tokens.size - 5
        if loop_mounts && @tokens[idx].type == :identifier && (mounts = loop_mounts[@tokens[idx].position]?)
          parent_router = @tokens[idx].value
          mounts.each do |mount|
            prefix = JSMountPrefix.read("'#{mount.prefix}'", @mount_constants, @source, mount.prefix, legacy_constants: @constants)
            if @record_middleware
              @local_sites[{parent_router, mount.router, prefix}] ||= LocalMount.new(parent_router, mount.router, prefix, @tokens[idx + 2].position)
            end
            router_prefixes[mount.router] << prefix unless router_prefixes[mount.router].includes?(prefix)
            router_parents[mount.router] << parent_router unless router_parents[mount.router].includes?(parent_router)
            router_variables.add(mount.router)
          end
          idx += 1
          next
        end
        # Pattern: identifier.use('/prefix', ...), or a chain link
        # `new Hono().basePath('/api').route('/books', books)`.
        if (@tokens[idx].type == :identifier ||
           (@tokens[idx].type == :rparen && @tokens[idx + 1].type == :dot &&
           @tokens[idx + 2].value.in?("use", "register", "route") && !chain_owner(idx + 1).try(&.[0]).to_s.empty?)) &&
           (idx + 1 < @tokens.size) && (@tokens[idx + 1].type == :dot) &&
           (idx + 2 < @tokens.size) && (@tokens[idx + 2].value == "use" || @tokens[idx + 2].value == "register" || @tokens[idx + 2].value == "route") &&
           (idx + 3 < @tokens.size) && (@tokens[idx + 3].type == :lparen) &&
           (idx + 4 < @tokens.size) &&
           (@tokens[idx + 4].type == :string ||
           @tokens[idx + 4].type == :template_literal ||
           @tokens[idx + 4].type == :identifier ||
           @tokens[idx + 4].type == :lbracket)
          parent_router = @tokens[idx].type == :rparen ? chain_owner(idx + 1).try(&.[0]).to_s : @tokens[idx].value
          prefixes = route_path_entries_from_args(idx + 4).map(&.path)
          resolve_prefix = (@resolve_mount_prefixes && @tokens[idx + 2].value == "use") || (@on_routes && @tokens[idx + 2].value == "route")
          if resolve_prefix && next_top_level_arg_index(idx + 4)
            args = JSLiteralScanner.extract_paren_content(@source, @tokens[idx + 3].position + 2)
            first = args.try { |a| TopLevelSplit.split(a.content, ',', TopLevelSplit::Rules::JS_POSITIONAL_ARGS).first? }
            if first && !first.starts_with?('[') && !(@mount_middleware.try(&.call(first)) || JSMountPrefix.middleware?(first, @source))
              # Unresolved mounts retain the prefix the lexer used to see
              # and mark it as partial. Verb paths require the full expression.
              token = @tokens[idx + 4]
              legacy_prefix = if token.type == :string
                                token.value if valid_route_path?(token.value)
                              else
                                prefixes.first?
                              end
              prefixes = [JSMountPrefix.read(first, @mount_constants, @source, legacy_prefix, legacy_constants: @constants)]
            end
          end
          if prefixes.empty?
            # A pathless same-file use(child) is also a registration edge.
            child = @tokens[idx + 4].value
            if @tokens[idx + 2].value == "use" && @express_routers.includes?(child) && @tokens[idx + 5].type == :rparen
              router_parents[child] << parent_router
            elsif @koa_bindings && @tokens[idx + 2].value == "use" && child != parent_router && koa_pathless_child?(idx + 5)
              # koa-router: `parent.use(child.routes())` serves the child
              # under the parent's prefix.
              router_parents[child] << parent_router unless router_parents[child].includes?(parent_router)
              router_prefixes[child] << "" if router_prefixes[child].empty?
              router_variables.add(child)
            end
            idx += 1
            next
          end

          # Collect all identifiers after the path to find the router
          # Routers can be before or after middleware in .use() calls
          scan_idx = (@resolve_mount_prefixes || resolve_prefix) ? (next_top_level_arg_index(idx + 4) || idx + 5) : idx + 5
          candidates = [] of String
          paren_depth = 1

          while scan_idx < @tokens.size && paren_depth > 0
            token = @tokens[scan_idx]
            if token.type == :lparen
              paren_depth += 1
            elsif token.type == :rparen
              paren_depth -= 1
            elsif token.type == :identifier && paren_depth == 1
              # Only consider identifiers at the top level (not inside nested calls)
              # Skip if next token is lparen (it's a function call like createRouter())
              if scan_idx + 1 < @tokens.size && @tokens[scan_idx + 1].type != :lparen
                candidates << token.value
              end
            end
            scan_idx += 1
          end

          # Every known router of `use('/p', a, b)` / `use('/p', [a, b])`
          # is mounted; otherwise the best candidate by heuristics.
          known = candidates.select { |candidate| router_variables.includes?(candidate) }.uniq!
          routers = known.size > 1 ? known : [find_router_candidate(candidates, router_variables)].compact

          routers.each do |router_identifier|
            prefixes.each do |prefix|
              if @record_middleware && @tokens[idx + 2].value == "use"
                @local_sites[{parent_router, router_identifier, prefix}] ||= LocalMount.new(parent_router, router_identifier, prefix, @tokens[idx + 2].position)
              end
              router_prefixes[router_identifier] << prefix unless router_prefixes[router_identifier].includes?(prefix)
            end
            router_parents[router_identifier] << parent_router unless router_parents[router_identifier].includes?(parent_router)
            router_variables.add(router_identifier)
          end
        end
        idx += 1
      end

      # Resolve full paths for nested routers by walking up the parent chain.
      # Resolve against a snapshot of the declared (own) prefixes: writing
      # each result back into the table being walked made a grandchild
      # re-apply an already-resolved parent's prefixes (`/a/a/b/c`).
      declared_prefixes = router_prefixes.transform_values(&.dup)
      resolved = {} of String => Array(String)
      router_prefixes.keys.each do |router_name|
        router_prefixes[router_name] = resolve_full_prefixes(router_name, declared_prefixes, router_parents, resolved, Set(String).new)[0]
      end

      @router_prefixes = router_prefixes
      @router_parents = router_parents

      # First, run a fast token scan to quickly capture common patterns
      routes.concat(fast_scan_routes(router_prefixes))

      # Second pass: process routes with other parsing methods
      while !at_end? && iterations < max_iterations
        start_position = @position

        # Try to parse route with current or no prefix
        parsed_routes = parse_route_pattern
        routes.concat(parsed_routes)

        # Try various route patterns for different frameworks
        routes.concat(parse_express_route_method)

        route = parse_restify_apply_routes
        if route
          routes << route
        end

        # If position didn't change, advance it manually to prevent infinite loops
        if start_position == @position
          @position += 1
        end

        iterations += 1
      end

      # Log a warning if we hit the iteration limit
      if iterations >= max_iterations
        @hit_max_iterations = true
      end

      # Filter out paths that are not valid HTTP route paths.
      # This is a single checkpoint that catches routes created by any code path
      # (fast_scan, parse_generic_route, parse_express_route, etc.).
      # Filter BEFORE the leading-slash normalization below — otherwise bare
      # identifiers like "Object" (leaked via `resolve_dynamic_path` from
      # `Promise.all(Object.values(...).map(...))`) get rewritten to
      # "/Object" and sneak past `valid_route_path?`'s "/" check.
      # An empty literal path survives only where `route_path_entries_from_args`
      # accepted it for a routing receiver (it is the mount point itself).
      # A RegExp route is a route whatever it looks like (`/.*fly$/`).
      routes.each { |r| r.regex = true if @regex_paths.includes?(r.raw_path) } unless @regex_paths.empty?
      routes.select! { |r| r.regex? || valid_route_path?(r.path) || r.raw_path.empty? || @bare_route_paths.includes?(r.raw_path) }

      # Strip Express param regex constraints (`:id(\d+)`, `:pk(${UUID_REGEX})`)
      # down to the bare param, then ensure a leading slash. The constraint
      # group is path-to-regexp syntax that narrows a param's match; it is
      # noise for the endpoint surface and, when it carries an interpolated
      # constant like `${UUID_REGEX}`, leaves an ugly literal `({UUID_REGEX})`
      # plus a phantom `UUID_REGEX` path param. Done once here so every
      # emission path (fast_scan, express, chained, array) is covered.
      routes.each do |route_item|
        stripped = route_item.regex? ? route_item.path : strip_param_regex_constraints(route_item.path)
        if stripped != route_item.path
          route_item.path = stripped
          # Drop path params that only existed inside the removed constraint.
          route_item.params.reject! do |p|
            p.param_type == "path" &&
              !stripped.includes?(":#{p.name}") &&
              !stripped.includes?("{#{p.name}}")
          end
        end
        # An empty path (`router.get('', …)`) stays empty so a mount or
        # `prefix` resolves it to the prefix itself (`/items`, not
        # `/items/`); `JSRouteExtractor` roots it to `/` when unprefixed.
        route_item.path = "/#{route_item.path}" unless route_item.path.empty? || JSMountPrefix.visible(route_item.path).starts_with?("/")
      end

      # Dedupe by method + path
      seen = Set(String).new
      unique = [] of JSRoutePattern
      routes.each do |r|
        key = r.method + "\u0000" + r.path + "\u0000" + r.start_pos.to_s
        next if seen.includes?(key)
        seen.add(key)
        unique << r
      end

      unique
    end

    # Ceiling on the full prefixes one router resolves to. A diamond lattice
    # of parallel mounts doubles the distinct paths per level; a shared
    # router mounted under many paths stays well below it.
    MAX_MOUNT_PREFIXES = 1024

    # Ceiling on resolver calls per file. Results cut short by a cycle are
    # not memoized, so a densely cyclic mount graph could otherwise enumerate
    # every path; past this budget they are memoized anyway.
    MAX_PREFIX_RESOLUTIONS = 100_000

    getter? mount_prefixes_capped : Bool = false
    @prefix_resolutions = 0

    # Resolve full prefix for a router by walking up all parent chains
    # Supports multiple parents (router mounted under different parent routers).
    # Memoized per router in `resolved` — re-walking every parent chain for
    # every router enumerated each path of a diamond lattice again and again.
    # Returns the prefixes and whether a cycle cut the walk short: such a
    # result is only right for the current path, so it is not memoized (a
    # mid-cycle `p` resolved as `/q` alone lost `/root/q/pp` for good).
    private def resolve_full_prefixes(router : String, router_prefixes : Hash(String, Array(String)),
                                      router_parents : Hash(String, Array(String)),
                                      resolved : Hash(String, Array(String)), on_path : Set(String)) : Tuple(Array(String), Bool)
      if memo = resolved[router]?
        return {memo, false}
      end
      prefixes = router_prefixes[router]? || [] of String
      return {prefixes, false} if prefixes.empty?

      @prefix_resolutions += 1
      on_path.add(router)
      # A parent already on this chain is a self-mount or a cycle; walking
      # it again joined the cycle's prefixes onto themselves (`/v1/v1`).
      all_parents = router_parents[router]? || [] of String
      parents = all_parents.reject { |parent| on_path.includes?(parent) }
      cut = parents.size < all_parents.size

      # Combine with all parent chains
      result = [] of String
      seen = Set(String).new
      parents.each do |parent|
        parent_full_prefixes, parent_cut = resolve_full_prefixes(parent, router_prefixes, router_parents, resolved, on_path)
        cut ||= parent_cut
        # No parent prefix: our own prefixes stand alone.
        parent_full_prefixes = [""] if parent_full_prefixes.empty?
        # Cartesian product: combine each parent prefix with each of our prefixes
        parent_full_prefixes.each do |parent_prefix|
          prefixes.each do |prefix|
            combined = parent_prefix.empty? ? prefix : JSMountPrefix.join(parent_prefix, prefix)
            next unless seen.add?(combined)
            if result.size >= MAX_MOUNT_PREFIXES
              @mount_prefixes_capped = true
              break
            end
            if @record_middleware && (site = @local_sites[{parent, router, prefix}]?)
              ancestors = @local_chains[{parent, parent_prefix}]? || [] of LocalMount
              @local_chains[{router, combined}] ||= ancestors + [site.copy_with(parent_prefix: parent_prefix)]
            end
            result << combined
          end
        end
      end
      on_path.delete(router)

      result = prefixes.dup if result.empty?
      if cut && @prefix_resolutions >= MAX_PREFIX_RESOLUTIONS
        @mount_prefixes_capped = true
        cut = false
      end
      resolved[router] = result unless cut
      {result, cut}
    end

    # Koa/@koa-router commonly attaches route prefixes in the constructor:
    #   const router = new Router({ prefix: '/api/v1' })
    # Seed those prefixes before the generic route scan so later
    # `router.get(...)` calls emit their full paths.
    private def scan_router_constructor_prefixes(router_prefixes : Hash(String, Array(String)), router_variables : Set(String),
                                                 router_parents : Hash(String, Array(String)))
      scan_koa_router_decls if @koa_bindings
      idx = 0
      while idx < @tokens.size - 6
        if @tokens[idx].type == :identifier &&
           idx + 1 < @tokens.size &&
           @tokens[idx + 1].value == "="
          router_var = @tokens[idx].value
          scan_idx = idx + 2
          scan_idx += 1 if scan_idx < @tokens.size && @tokens[scan_idx].value == "new"
          next unless scan_idx < @tokens.size

          constructor = @tokens[scan_idx]
          if (constructor.type == :identifier || constructor.type == :keyword) &&
             (constructor.value == "Router" || constructor.value.ends_with?("Router") || router_variables.includes?(router_var))
            while scan_idx < @tokens.size &&
                  @tokens[scan_idx].type != :lparen &&
                  @tokens[scan_idx].value != ";"
              scan_idx += 1
            end

            if scan_idx < @tokens.size && @tokens[scan_idx].type == :lparen
              paren_depth = 1
              inner_idx = scan_idx + 1
              prefix = ""

              while inner_idx < @tokens.size && paren_depth > 0
                token = @tokens[inner_idx]
                if token.type == :lparen
                  paren_depth += 1
                elsif token.type == :rparen
                  paren_depth -= 1
                elsif paren_depth == 1 &&
                      token.value == "prefix" &&
                      inner_idx + 2 < @tokens.size &&
                      @tokens[inner_idx + 1].type == :colon &&
                      @tokens[inner_idx + 2].type == :string
                  prefix = @tokens[inner_idx + 2].value
                  break
                end
                inner_idx += 1
              end

              unless prefix.empty?
                router_prefixes[router_var] << prefix unless router_prefixes[router_var].includes?(prefix)
                router_variables.add(router_var)
              end
            end
          end
        end
        idx += 1
      end

      # Koa/@koa-router also allows prefixes to be attached after
      # construction:
      #   const router = new Router()
      #   router.prefix('/api')
      idx = 0
      while idx < @tokens.size - 4
        if @tokens[idx].type == :identifier &&
           idx + 4 < @tokens.size &&
           @tokens[idx + 1].type == :dot &&
           # Koa/@koa-router `router.prefix('/api')` and Hono
           # `app.basePath('/api')` both attach a prefix to an existing
           # instance.
           (@tokens[idx + 2].value == "prefix" || @tokens[idx + 2].value == "basePath") &&
           @tokens[idx + 3].type == :lparen
          router_var = @tokens[idx].value
          @prefix_called << router_var
          # `const api = app.basePath('/api')` returns a new instance under
          # `app` and leaves `app` itself unprefixed.
          if @tokens[idx + 2].value == "basePath" && idx >= 2 && @tokens[idx - 1].value == "=" && @tokens[idx - 2].type == :identifier
            derived = @tokens[idx - 2].value
            router_parents[derived] << router_var unless router_parents[derived].includes?(router_var)
            router_var = derived
          end
          route_path_entries_from_args(idx + 4).each do |prefix_entry|
            prefix = prefix_entry.path
            router_prefixes[router_var] << prefix unless router_prefixes[router_var].includes?(prefix)
            router_variables.add(router_var)
          end
        end
        idx += 1
      end

      # Hono attaches its prefix via a `.basePath('/api')` chained directly
      # onto construction: `const app = new Hono().basePath('/api')`. The
      # `.basePath` receiver is the `new Hono()` expression (a `)` token),
      # so the post-construction scan above misses it — walk forward from
      # an `ident = new ...` assignment to the chained `.basePath(...)`
      # within the same statement.
      idx = 0
      while idx < @tokens.size - 3
        if @tokens[idx].type == :identifier &&
           @tokens[idx + 1].value == "=" &&
           @tokens[idx + 2].value == "new"
          router_var = @tokens[idx].value
          j = idx + 3
          while j + 1 < @tokens.size && @tokens[j].value != ";" && (j - idx) <= 16
            break if j > idx + 3 && @tokens[j].value == "=" # next statement (no semicolon)
            if @tokens[j].value == "basePath" && @tokens[j + 1].type == :lparen
              route_path_entries_from_args(j + 2).each do |prefix_entry|
                prefix = prefix_entry.path
                router_prefixes[router_var] << prefix unless router_prefixes[router_var].includes?(prefix)
                router_variables.add(router_var)
              end
              break
            end
            j += 1
          end
        end
        idx += 1
      end
    end

    # A RegExp literal route as the path it matches: the token value is
    # `pattern\x00flags`; delimiters and flags go, `\/` is unescaped and
    # the anchors are stripped (`/^\/item\/(\d+)$/i` -> `/item/(\d+)`), as
    # the infra analyzers write a regex location. One that is a plain path
    # then (`/^\/health$/`) is just that path.
    private def format_regex_path(value : String) : String
      path = URLPath.strip_regex_anchors(value.split("\x00", 2)[0].gsub("\\/", "/"))
      @regex_paths << path if URLPath.regex_route?(path)
      path
    end

    # Extract array paths from array syntax: ['/path1', '/path2', /regex/]
    private def extract_array_paths(start_idx : Int32) : Array(PathEntry)
      paths = [] of PathEntry
      return paths unless start_idx < @tokens.size && @tokens[start_idx].type == :lbracket

      idx = start_idx + 1
      depth = 0 # Track nesting depth of ( ) [ ] { } within the array

      while idx < @tokens.size
        token = @tokens[idx]

        # Track nesting depth; break when we reach the closing bracket of our array
        case token.type
        when :lparen, :lbrace
          depth += 1
        when :lbracket
          depth += 1
        when :rparen, :rbrace
          depth -= 1 if depth > 0
        when :rbracket
          break if depth == 0 # Closing bracket of our array
          depth -= 1
        end

        # Read each top-level element once. Operands after a `+` belong
        # to that element and do not register separate routes.
        if depth == 0 && (idx == start_idx + 1 || @tokens[idx - 1].type == :comma)
          if token.type == :string
            if entry = string_path_entry(idx)
              paths << entry
            end
          elsif token.type == :regex
            paths << PathEntry.new(format_regex_path(token.value), true)
          elsif token.type == :identifier || token.type == :template_literal
            resolved = resolve_dynamic_path(idx)
            # Only add if the resolved value looks like a URL path (not a bare variable name)
            paths << PathEntry.new(resolved, false) if resolved && resolved.starts_with?("/")
          end
        end

        idx += 1
        # Skip commas at the top level
        idx += 1 if depth == 0 && idx < @tokens.size && @tokens[idx].type == :comma
      end

      paths
    end

    private def string_path_entry(idx : Int32) : PathEntry?
      if @tokens[idx + 1]?.try(&.type) == :plus
        # A partial read such as `'/files/' + suffix()` cannot establish
        # that the literal on its own is served.
        resolve_dynamic_path(idx, strict: true).try { |path| PathEntry.new(path, false) }
      else
        PathEntry.new(@tokens[idx].value, false)
      end
    end

    # A verb on an unrelated receiver can look like a registration. Wait
    # until the parser actually needs this path before indexing loop scopes.
    private def loop_paths(index : Int32, arg : JSToken) : Array(PathEntry)?
      return unless index >= 3 && @tokens[index - 3].type == :dot && http_method?(@tokens[index - 2])
      open = @tokens[index - 1]
      return unless open.type == :lparen && @tokens[index + 1]?.try(&.type) == :comma
      return if nested_loop_expression?(index - 4)
      calls = @loop_calls ||= JSRegistrarDefaults.loop_calls(@source, @source_path)
      binding = calls[open.position + 1]? || return
      paths = binding.expand(arg.value) || return
      paths.map do |path|
        path = path.gsub(CONSTANT_PLACEHOLDER_RE) { |whole, m| @constants[m[1]]? || whole } if arg.type == :template_literal
        path = "/#{path}" if path.includes?(JSMountPrefix::UNREAD) && !path.includes?('/')
        PathEntry.new(path, false)
      end
    end

    # loop_calls binds direct call statements and expression-bodied callbacks.
    # A returned or assigned call, or one inside a nested control block, cannot
    # be one of those statements. Leave complex receivers and ASI to the AST.
    private def nested_loop_expression?(receiver_index : Int32) : Bool
      return false unless receiver_index > 0
      if @tokens[receiver_index].type == :rparen
        open = matching_lparen(receiver_index)
        return false unless open && open > 1
        receiver_index = open - 1
      end
      receiver = @tokens[receiver_index]
      return false unless receiver.type == :identifier
      previous = @tokens[receiver_index - 1]
      return true if previous.type == :assign
      if previous.value == "return" && previous.type == :keyword
        return @source[previous.position + previous.value.size...receiver.position].matches?(/\A[ \t]*\z/)
      end
      return false unless previous.type == :lbrace && receiver_index >= 3
      head = @tokens[receiver_index - 2]
      head.type == :keyword && head.value.in?("try", "finally", "else", "do") &&
        @tokens[receiver_index - 3].type.in?(:lbrace, :rbrace, :semicolon)
    end

    private def path_entries_from_token(start_idx : Int32) : Array(PathEntry)
      paths = [] of PathEntry
      return paths unless start_idx < @tokens.size

      token = @tokens[start_idx]
      if token.type == :lbracket
        paths = extract_array_paths(start_idx)
      elsif token.type == :string
        if entry = string_path_entry(start_idx)
          paths << entry
        end
      elsif token.type == :template_literal || token.type == :identifier || (token.value == "this" && @tokens[start_idx + 1]?.try(&.type) == :dot)
        if token.type.in?(:identifier, :template_literal) && (scoped = loop_paths(start_idx, token))
          return scoped
        end
        path = resolve_dynamic_path(start_idx)
        paths << PathEntry.new(path, false) if path
      elsif token.type == :regex
        paths << PathEntry.new(format_regex_path(token.value), true)
      end

      paths
    end

    private def route_path_entries_from_args(first_arg_idx : Int32, allow_named_route : Bool = false,
                                             receiver : String? = nil) : Array(PathEntry)
      # `router.get('', …)` routes the mount point itself (Express, Koa,
      # Fastify, Hono), but `cache.get('', cb)` / `client.post('', body)`
      # are not routes, so the empty path is kept only on a routing receiver.
      empty_ok = receiver ? routing_receiver?(receiver) : false
      paths = path_entries_from_token(first_arg_idx).select { |path| path.is_regex? || valid_route_path?(path.path) || (empty_ok && path.path.empty?) }
      return paths unless paths.empty? && allow_named_route

      # Koa/@koa-router supports named routes:
      #   router.get("route-name", "/real-path", handler)
      # If the first argument is not path-like, try the next top-level
      # argument before giving up.
      if second_arg_idx = next_top_level_arg_index(first_arg_idx)
        named = path_entries_from_token(second_arg_idx).select { |path| valid_route_path?(path.path) }
        return named unless named.empty?
      end

      # @koa/router takes the first argument as the path whenever the second
      # is not a string, slash or not: `router.post("documents.list", auth(),
      # handler)` mounted under `use("/", r.routes())` serves
      # `/documents.list`. Only a literal on a constructed koa Router, and
      # only a single bare segment, so `cache.get("key", cb)` stays out.
      if receiver && @named_route_receivers.includes?(receiver) &&
         (token = @tokens[first_arg_idx]?) && token.type == :string && token.value.matches?(KOA_BARE_PATH_RE)
        @bare_route_paths << token.value
        return [PathEntry.new(token.value, false)]
      end

      [] of PathEntry
    end

    KOA_BARE_PATH_RE = /\A[A-Za-z0-9_][\w.\-~]*\z/

    # True when the verb call whose `(` sits at `lparen_idx` carries an
    # argument that could be a request handler.
    #
    # Every JS HTTP framework this parser covers registers a route as
    # `verb(path, ...middleware, handler)` and the handler is mandatory —
    # Express, Koa, Fastify, Restify, Hono and Oak all ignore (or reject) a
    # verb call that passes nothing but a path. HTTP *client* calls have the
    # opposite shape: the URL is the whole call, optionally followed by a
    # plain options bag. That difference is the only structural thing
    # separating the two in a file the extractor cannot type-check:
    #
    #   request.get(`${nconf.get('url')}/api/config`)        // client call
    #   request.del(`${nconf.get('url')}/api/x`, { jar })    // client call
    #   container.get('./index')                             // webpack MF
    #   app.get('view engine')                               // Express getter
    #
    #   app.get(`${relativePath}/ping`, pingController.ping) // route
    #   fastify.get('/x', { schema }, async (rq, rp) => {})  // route
    #   fastify.get('/x', { schema, handler })               // route
    #
    # Both NodeBB shapes above live in the same repository — `app.use(
    # `${nconf.get('relative_path')}/debug`, router)` is a real mount while
    # `request.get(`${nconf.get('url')}/api/...`)` is a test client call — so
    # neither the receiver name nor the leading `${...}` placeholder can tell
    # them apart. The handler argument can.
    #
    # Bias is toward keeping routes: anything that is not a bare literal or a
    # handler-less object literal counts as a handler, and an argument list
    # this walk cannot finish (unbalanced tokens) is accepted.
    private def route_handler_arg?(lparen_idx : Int32) : Bool
      return true unless lparen_idx < @tokens.size && @tokens[lparen_idx].type == :lparen

      idx = lparen_idx + 1
      depth = 0
      arg_index = 0
      arg_start = idx

      while idx < @tokens.size
        case @tokens[idx].type
        when :lparen, :lbracket, :lbrace
          depth += 1
        when :rbracket, :rbrace
          return true if depth == 0 # unbalanced — do not drop the route
          depth -= 1
        when :rparen
          if depth == 0
            return arg_index > 0 && handler_shaped_arg?(arg_start, idx)
          end
          depth -= 1
        when :comma
          if depth == 0
            return true if arg_index > 0 && handler_shaped_arg?(arg_start, idx)
            arg_index += 1
            arg_start = idx + 1
            # A non-literal, non-object argument is handler-shaped on its
            # first token alone, so answer here instead of walking its body:
            # an arrow-function handler is routinely hundreds of tokens.
            if arg_start < @tokens.size
              case @tokens[arg_start].type
              when :lbrace, :string, :template_literal, :number, :regex, :literal, :rparen
                # Needs the full-argument check below.
              else
                return true
              end
            end
          end
        else
          # Not a delimiter.
        end
        idx += 1
      end

      true
    end

    # Token index of the start of every top-level argument after the first of
    # the call whose `(` sits at `lparen_idx`.
    private def trailing_arg_starts(lparen_idx : Int32) : Array(Int32)
      starts = [] of Int32
      depth = 0
      idx = lparen_idx + 1
      while idx < @tokens.size
        case @tokens[idx].type
        when :lparen, :lbracket, :lbrace
          depth += 1
        when :rparen, :rbracket, :rbrace
          break if depth == 0
          depth -= 1
        when :comma
          starts << idx + 1 if depth == 0
        else
          # Not a delimiter.
        end
        idx += 1
      end
      starts
    end

    # The first parameter's name when an inline function starts at `idx`
    # (`(req, res) => …`, `async req => …`, `function (req) {…}`); "" when it
    # has none or destructures it; nil when no inline function starts there.
    private def inline_function_first_param(idx : Int32) : String?
      token = @tokens[idx]? || return
      if token.type == :keyword && token.value == "async"
        idx += 1
        token = @tokens[idx]? || return
      end
      if token.type == :identifier && @tokens[idx + 1]?.try(&.type) == :assign && @tokens[idx + 2]?.try(&.value) == ">"
        return token.value
      end
      if token.type == :keyword && token.value == "function"
        idx += 1
        idx += 1 if @tokens[idx]?.try(&.type) == :identifier
        token = @tokens[idx]? || return
      end
      return unless token.type == :lparen
      param = @tokens[idx + 1]?
      param && param.type == :identifier ? param.value : ""
    end

    # Index just past the `name` / `a.b.c` / `this.a` chain starting at `idx`,
    # or `idx` itself when no identifier starts there.
    private def member_chain_end(idx : Int32) : Int32
      token = @tokens[idx]? || return idx
      return idx unless token.type == :identifier || token.value == "this"
      idx += 1
      while @tokens[idx]?.try(&.type) == :dot && @tokens[idx + 1]?.try { |t| t.type == :identifier || t.type == :keyword }
        idx += 2
      end
      idx
    end

    private def arg_end?(idx : Int32) : Bool
      type = @tokens[idx]?.try(&.type)
      type == :comma || type == :rparen
    end

    # Tokens right before a receiver that put the call's value to use:
    # `return this.get(…)`, `const r = await http.post(…)`, `a || this.get(…)`.
    # A route registration is a bare statement; a client call is consumed.
    VALUE_CONTEXT_TOKENS = Set{"return", "await", "yield", "=", ">", "(", ",", ":", "?", "[", "&", "|", "!"}

    private def value_context?(idx : Int32) : Bool
      prev = idx >= 0 ? @tokens[idx]? : nil
      !prev.nil? && prev.type != :string && VALUE_CONTEXT_TOKENS.includes?(prev.value)
    end

    # Whether a `this.<verb>(path, …)` call hands over a handler: an inline
    # function whose first parameter names the request (`(req, res)`,
    # `async (ctx)`) or a statement's method reference, `this.get('/',
    # this.getTags)`. A client names the error or the response first
    # (`(err, body) =>`), so a call passing only such callbacks gives
    # `false`; one passing no function at all gives `nil`, and the call's
    # context decides (`return this.post('/orders', body)` is a client's,
    # `return this.get('/x', this.defaults)` too). `this_idx` is the receiver.
    private def this_handler_arg?(this_idx : Int32, lparen_idx : Int32) : Bool?
      verdict = nil
      trailing_arg_starts(lparen_idx).each do |idx|
        if param = inline_function_first_param(idx)
          next if param.empty?
          return true if param.matches?(REQUEST_PARAM_RE)
          verdict = false
          next
        end
        chain_end = member_chain_end(idx)
        return true if @tokens[idx]?.try(&.value) == "this" && chain_end > idx + 1 && arg_end?(chain_end) && !value_context?(this_idx - 1)
      end
      verdict
    end

    # First parameter names of a request handler: `(req, res)`, `(request,
    # reply)`, `(ctx)`, `(c)`. A client callback names its first parameter
    # after the response or the error: `(res)`, `(err, res)`, `(data, jwr)`.
    REQUEST_PARAM_RE = /\A_?(?:req|request|ctx|context|c)\z/

    # Whether the call on receiver `recv_idx` (its `(` at `lparen_idx`) is a
    # route registration, for the receivers that are an HTTP client in some
    # files and an app parameter in others (`http.get('/ping', handler)`).
    # A bare statement on a plain variable (not `this.http.post(…)`, Angular's
    # injected client; not `await http.get(…)`) with a rooted literal path (a
    # k6/Node client call takes an absolute URL or a `${base}` template) that
    # hands over a handler: an inline function with a request-like first
    # parameter, or a bare reference as the LAST argument
    # (`socket.post('/x', payload, (res) => …)` ends in a callback, so its
    # `payload` is not one).
    private def request_handler_call?(recv_idx : Int32, lparen_idx : Int32) : Bool
      return false if recv_idx > 0 && (@tokens[recv_idx - 1].type == :dot || value_context?(recv_idx - 1))
      first = @tokens[lparen_idx + 1]?
      return false if first.nil? || first.type != :string || !first.value.starts_with?('/') || first.value.starts_with?("//")
      trailing_arg_starts(lparen_idx).any? do |idx|
        if param = inline_function_first_param(idx)
          param.matches?(REQUEST_PARAM_RE)
        else
          chain_end = member_chain_end(idx)
          chain_end > idx && @tokens[chain_end]?.try(&.type) == :rparen
        end
      end
    end

    # Classify one argument (tokens `start_idx...end_idx`) as handler-shaped.
    private def handler_shaped_arg?(start_idx : Int32, end_idx : Int32) : Bool
      return false if start_idx >= end_idx || start_idx >= @tokens.size

      case @tokens[start_idx].type
      when :string, :template_literal, :number, :regex, :literal
        # A bare literal is a route name (Koa's `router.get("users.show",
        # "/users/:id", handler)`) or a client payload — never a handler.
        # The Koa shape still registers because the handler is a later
        # argument and every argument after the path is inspected.
        false
      when :lbrace
        # Options object. Fastify's shorthand lets the handler live inside
        # it (`fastify.get('/x', { schema, handler })`); a plain options bag
        # (`request.del(url, { jar })`) registers nothing.
        object_declares_handler?(start_idx, end_idx)
      else
        true
      end
    end

    # True when the object literal spanning `start_idx...end_idx` names a
    # handler property (Fastify/Restify route-options shorthand).
    private def object_declares_handler?(start_idx : Int32, end_idx : Int32) : Bool
      idx = start_idx
      while idx < end_idx && idx < @tokens.size
        token = @tokens[idx]
        if token.type == :identifier &&
           (token.value == "handler" || token.value == "wsHandler" || token.value == "onRequest")
          return true
        end
        idx += 1
      end
      false
    end

    private def next_top_level_arg_index(start_idx : Int32) : Int32?
      idx = start_idx
      paren_depth = 0
      bracket_depth = 0
      brace_depth = 0

      while idx < @tokens.size
        token = @tokens[idx]
        case token.type
        when :lparen
          paren_depth += 1
        when :rparen
          break if paren_depth == 0 && bracket_depth == 0 && brace_depth == 0
          paren_depth -= 1 if paren_depth > 0
        when :lbracket
          bracket_depth += 1
        when :rbracket
          bracket_depth -= 1 if bracket_depth > 0
        when :lbrace
          brace_depth += 1
        when :rbrace
          brace_depth -= 1 if brace_depth > 0
        when :comma
          return idx + 1 if paren_depth == 0 && bracket_depth == 0 && brace_depth == 0
        end
        idx += 1
      end

      nil
    end

    private def skip_matching_paren(lparen_idx : Int32) : Int32?
      return unless lparen_idx < @tokens.size && @tokens[lparen_idx].type == :lparen
      idx = lparen_idx + 1
      paren_depth = 1
      bracket_depth = 0
      brace_depth = 0

      while idx < @tokens.size && paren_depth > 0
        token = @tokens[idx]
        case token.type
        when :lparen
          paren_depth += 1
        when :rparen
          paren_depth -= 1
          return idx if paren_depth == 0
        when :lbracket
          bracket_depth += 1
        when :rbracket
          bracket_depth -= 1 if bracket_depth > 0
        when :lbrace
          brace_depth += 1
        when :rbrace
          brace_depth -= 1 if brace_depth > 0
        end
        idx += 1
      end
      nil
    end

    # The backward scan bounds the work on an unmatched `)`.
    MAX_PAREN_WALK = 50_000

    private def matching_lparen(rparen_idx : Int32) : Int32?
      depth = 0
      idx = rparen_idx
      stop = Math.max(0, rparen_idx - MAX_PAREN_WALK)
      while idx >= stop
        case @tokens[idx].type
        when :rparen
          depth += 1
        when :lparen
          depth -= 1
          return idx if depth == 0
        end
        idx -= 1
      end
      nil
    end

    # Methods that return their own receiver, so a chain of them keeps
    # registering on it (`router.use(mw).get(...)`).
    CHAIN_SELF_METHODS = Set{"use", "route", "register", "on", "param", "prefix"}

    @chain_owners = {} of Int32 => Tuple(String, Int32)?

    # For the `.` of a link `).name(` of a method chain: the variable the
    # link registers on and the token the chain starts at. That is the
    # receiver of the chain's first call (`router.get(...).post(...)`), or,
    # when the chain starts by building an instance (`new Hono()`,
    # `express.Router()`, `app.basePath('/api')`), the variable it is
    # assigned to ("" for none).
    private def chain_owner(dot_idx : Int32) : Tuple(String, Int32)?
      visited = [] of Int32
      owner = nil
      dot = dot_idx
      steps = 0
      while steps < 1000
        steps += 1
        if @chain_owners.has_key?(dot)
          owner = @chain_owners[dot]
          break
        end
        visited << dot
        break unless dot > 0 && @tokens[dot - 1].type == :rparen
        open = matching_lparen(dot - 1)
        break unless open && open > 0
        name_idx = open - 1
        name = @tokens[name_idx]
        if name_idx >= 2 && @tokens[name_idx - 1].type == :dot
          receiver = @tokens[name_idx - 2]
          if receiver.type == :rparen
            dot = name_idx - 1
            next
          end
          if (receiver.type == :identifier || receiver.value == "this") && (http_method?(name) || CHAIN_SELF_METHODS.includes?(name.value))
            owner = {receiver.value, name_idx - 2}
            break
          end
        end
        break unless name.type == :identifier || name.type == :http_method
        start = name_idx
        while start >= 2 && @tokens[start - 1].type == :dot && @tokens[start - 2].type == :identifier
          start -= 2
        end
        start -= 1 if start >= 1 && @tokens[start - 1].value == "new"
        assigned = start >= 2 && @tokens[start - 1].value == "=" && @tokens[start - 2].type == :identifier
        owner = {assigned ? @tokens[start - 2].value : "", start}
        break
      end
      visited.each { |visited_dot| @chain_owners[visited_dot] = owner }
      owner
    end

    # The paths of the nearest earlier verb link with a path in the chain
    # whose link `.` sits at `dot_idx`, when that link is a route.
    private def chained_link_paths(dot_idx : Int32, receiver : String) : Array(PathEntry)
      dot = dot_idx
      100.times do
        break unless dot > 0 && @tokens[dot - 1].type == :rparen
        open = matching_lparen(dot - 1)
        break unless open && open >= 2 && @tokens[open - 2].type == :dot && http_method?(@tokens[open - 1])
        paths = route_path_entries_from_args(open + 1, receiver: receiver)
        unless paths.empty?
          return route_handler_arg?(open) ? paths : [] of PathEntry
        end
        dot = open - 2
      end
      [] of PathEntry
    end

    # Pre-scan tokens to identify router variables
    # Routers are identified by:
    # 1. Assignment from express.Router(): const router = express.Router()
    # 2. Having route methods called on them: router.get(...)
    # Receivers that are HTTP *clients*, never routers. `request.get(url,
    # opts)` in a test file has the same token shape as `router.get(path,
    # handler)` — an identifier, a verb, a path-ish first argument and a
    # second argument — so `route_handler_arg?` cannot separate them and
    # deliberately errs toward keeping the route. The receiver name can:
    # none of these is ever assigned an Express/Koa/Fastify router, and
    # NodeBB's `test/*.js` alone turns 385 such calls into routes that do
    # not exist. Keep the list to library names that would be perverse to
    # use for a router — a receiver named `api` or `client` may well be
    # one (mastodon's streaming server routes on `api`), so neither is
    # listed. `$`/`jQuery`/`$http`/`AJAX` are browser clients, `http`/`https`
    # the Node modules (`http.get(url, cb)`, k6's `http.post(url, data)`),
    # `socket` sails.io's, and `httpClient`/`axiosInstance`/`axiosClient`
    # the injected clients of generated SDKs (`this.httpClient.post(...)`).
    HTTP_CLIENT_RECEIVERS = Set{
      "request", "axios", "superagent", "supertest", "got",
      "needle", "unirest", "ky", "phin", "chai",
      "$", "jQuery", "$http", "AJAX", "ajax", "http", "https", "socket",
      "httpClient", "axiosInstance", "axiosClient",
    }

    # `http`, `https` and `socket` are also ordinary parameter names for an
    # app (`module.exports = function registerRoutes(http) { http.get('/ping',
    # handler) }`), so for them the call shape decides (`request_handler_call?`).
    CONTEXTUAL_CLIENT_RECEIVERS = Set{"http", "https", "socket"}
    HTTP_CLIENT_FACTORIES       = Set{"createJSONClient", "createStringClient", "createHttpClient"}

    # A receiver is a client only when the file never builds a router
    # from that name, so a project that genuinely names its router
    # `request` keeps its routes. `recv_idx` is the receiver token and
    # `lparen_idx` the call's `(`. A member chain counts by its root too
    # (`request.formData.post(…)`), and an awaited call is a client whatever
    # its receiver: a route registration is never awaited.
    private def http_client_receiver?(router_var : String, recv_idx : Int32, lparen_idx : Int32) : Bool
      return true if @explicit_client_vars.includes?(router_var) && !@explicit_router_vars.includes?(router_var)
      if HTTP_CLIENT_RECEIVERS.includes?(router_var) && !@explicit_router_vars.includes?(router_var)
        return true unless CONTEXTUAL_CLIENT_RECEIVERS.includes?(router_var) && request_handler_call?(recv_idx, lparen_idx)
      end

      root_idx = recv_idx
      while root_idx >= 2 && @tokens[root_idx - 1].type == :dot && @tokens[root_idx - 2].type.in?(:identifier, :keyword)
        root_idx -= 2
      end
      root = @tokens[root_idx]?.try(&.value) || ""
      # A request-handler argument still marks a router kept on such an
      # object (`request.api.get('/x', async (ctx) => …)`).
      if root_idx != recv_idx && HTTP_CLIENT_RECEIVERS.includes?(root) &&
         !CONTEXTUAL_CLIENT_RECEIVERS.includes?(root) && !@explicit_router_vars.includes?(root)
        return true unless trailing_arg_starts(lparen_idx).any? { |idx| inline_function_first_param(idx).try(&.matches?(REQUEST_PARAM_RE)) }
      end
      root_idx > 0 && @tokens[root_idx - 1].type == :keyword && @tokens[root_idx - 1].value == "await"
    end

    APP_FACTORIES = Set{"express", "fastify", "Fastify", "Koa", "Hono", "Application", "Router", "Elysia"}

    # Receivers conventionally holding an app or router.
    ROUTING_RECEIVER_NAME = /\A(?:app|router|server|fastify|instance)\z|(?:Router|router|App|Server)\z/

    # A receiver known to be an app or router: built from a framework
    # factory in this file, or conventionally named like one.
    private def routing_receiver?(name : String) : Bool
      @explicit_router_vars.includes?(name) || name.matches?(ROUTING_RECEIVER_NAME)
    end

    private def identify_router_variables(router_variables : Set(String))
      idx = 0
      while idx < @tokens.size - 4
        # Pattern 1: identifier = express.Router()
        # Matches: const router = express.Router() or router = express.Router()
        if @tokens[idx].type == :identifier &&
           idx + 1 < @tokens.size && @tokens[idx + 1].type == :assign &&
           idx + 2 < @tokens.size && @tokens[idx + 2].value == "express" &&
           idx + 3 < @tokens.size && @tokens[idx + 3].type == :dot &&
           idx + 4 < @tokens.size && @tokens[idx + 4].value == "Router"
          @express_routers << @tokens[idx].value
          router_variables.add(@tokens[idx].value)
          @explicit_router_vars.add(@tokens[idx].value)
        end

        # identifier = [new] express() / fastify() / Koa / Hono / Router /
        # restify.createServer(): an app or router built in this file.
        if @tokens[idx].type == :identifier && @tokens[idx + 1].type == :assign
          if @tokens[idx + 2].value == "require" && @tokens[idx + 4]?.try(&.value) == "express" &&
             @tokens[idx + 6]?.try(&.type) == :dot && @tokens[idx + 7]?.try(&.value) == "Router"
            @express_routers << @tokens[idx].value
          end
          factory_idx = idx + 2
          factory_idx += 1 if @tokens[factory_idx].value == "new"
          factory = @tokens[factory_idx]?
          client_factory = @tokens[factory_idx + 2]?.try(&.value)
          if factory && ((HTTP_CLIENT_FACTORIES.includes?(factory.value) && @tokens[factory_idx + 1]?.try(&.type) == :lparen) ||
             (@tokens[factory_idx + 1]?.try(&.type) == :dot && client_factory &&
             HTTP_CLIENT_FACTORIES.includes?(client_factory) && @tokens[factory_idx + 3]?.try(&.type) == :lparen))
            @explicit_client_vars.add(@tokens[idx].value)
          end
          if factory && (APP_FACTORIES.includes?(factory.value) ||
             (factory.value == "restify" && @tokens[factory_idx + 2]?.try(&.value) == "createServer"))
            @explicit_router_vars.add(@tokens[idx].value)
            @express_routers << @tokens[idx].value if @framework == :express && factory.value == "Router"
          end
        end

        # x.register([async] function [name](instance, …) / [async] (instance, …) =>
        # / [async] instance =>: the inline Fastify plugin's instance.
        if @tokens[idx].type == :dot && @tokens[idx + 1].value == "register" && @tokens[idx + 2].type == :lparen
          param_idx = idx + 3
          inline_fn = false
          if @tokens[param_idx]?.try(&.value) == "async"
            param_idx += 1
            inline_fn = true
          end
          if @tokens[param_idx]?.try(&.value) == "function"
            param_idx += 1
            param_idx += 1 if @tokens[param_idx]?.try(&.type) == :identifier
            inline_fn = true
          end
          if @tokens[param_idx]?.try(&.type) == :lparen
            param_idx += 1
            inline_fn = true
          end
          # A bare `register(plugin, …)` names a function, not an instance.
          if inline_fn && (param = @tokens[param_idx]?) && param.type == :identifier
            @explicit_router_vars.add(param.value)
          end
        end

        # Pattern 2: identifier.get/post/put/delete/patch/all/head/options(
        # This identifies variables used as routers
        if @tokens[idx].type == :identifier &&
           idx + 1 < @tokens.size && @tokens[idx + 1].type == :dot &&
           idx + 2 < @tokens.size && http_method?(@tokens[idx + 2]) &&
           idx + 3 < @tokens.size && @tokens[idx + 3].type == :lparen
          router_variables.add(@tokens[idx].value)
        end

        idx += 1
      end
    end

    # Koa/@koa-router accepts an optional route name before the real path:
    #   router.get("users.show", "/users/:id", handler)
    # Keep this scoped to receivers that are explicitly constructed from a
    # Koa router import so Express-style `app.get("name", "/x")` does not
    # become a route accidentally.
    private def identify_named_route_receivers(router_variables : Set(String))
      return unless @supports_named_routes

      idx = 0
      while idx < @tokens.size - 4
        if @tokens[idx].type == :identifier &&
           idx + 3 < @tokens.size &&
           @tokens[idx + 1].type == :assign
          receiver = @tokens[idx].value
          scan_idx = idx + 2
          scan_idx += 1 if scan_idx < @tokens.size && @tokens[scan_idx].value == "new"

          if scan_idx < @tokens.size &&
             @tokens[scan_idx].type == :identifier &&
             (@tokens[scan_idx].value == "Router" || @tokens[scan_idx].value.ends_with?("Router"))
            @named_route_receivers.add(receiver)
            router_variables.add(receiver)
            @explicit_router_vars.add(receiver)
          end
        end

        idx += 1
      end
    end

    private def named_route_receiver?(router_var : String) : Bool
      return true if router_var.downcase.includes?("router")
      @supports_named_routes && @named_route_receivers.includes?(router_var)
    end

    # Find the best router candidate from a list of identifiers
    # Uses heuristics: known routers > router-like naming > last identifier
    private def find_router_candidate(candidates : Array(String), known_routers : Set(String)) : String?
      return if candidates.empty?
      return candidates.first if candidates.size == 1

      # First pass: check if any candidate is a known router variable
      candidates.each do |candidate|
        return candidate if known_routers.includes?(candidate)
      end

      # Second pass: look for router-like naming convention
      candidates.each do |candidate|
        lower = candidate.downcase
        if lower.includes?("route") || lower.includes?("router")
          return candidate
        end
      end

      # Third pass: skip middleware-like naming and pick first remaining
      candidates.each do |candidate|
        lower = candidate.downcase
        next if lower == "auth" || lower == "logger" || lower == "validate" ||
                lower.includes?("middleware") || lower.includes?("validator") ||
                lower.includes?("limiter") || lower == "cors" || lower == "helmet"
        return candidate
      end

      # Fallback: last identifier (original Express convention)
      candidates.last
    end

    private def advance
      @position += 1 if !at_end?
      @tokens[@position - 1]
    end

    private def at_end?
      @position >= @tokens.size
    end

    private def peek
      return JSToken.new(:eof, "", @position) if at_end?
      @tokens[@position]
    end

    private def check(type : Symbol)
      return false if at_end?
      peek.type == type
    end

    private def match(types : Array(Symbol))
      types.each do |type|
        if check(type)
          advance
          return true
        end
      end

      false
    end

    private def parse_route_pattern : Array(JSRoutePattern)
      # Parse 'app.get("/path", ...' or 'router.get("/path", ...' patterns
      # A `).post(` chain link has no named receiver for the framework
      # parsers below to read.
      return parse_generic_route if @framework != :unknown && @position > 0 && check(:dot) && @tokens[@position - 1].type == :rparen
      case @framework
      when :express
        parse_express_route
      when :fastify
        result = parse_fastify_route
        result ? [result] : [] of JSRoutePattern
      when :restify
        result = parse_restify_route
        result ? [result] : [] of JSRoutePattern
      else
        # Generic parsing for common patterns
        parse_generic_route
      end
    end

    # Fast path: scan tokens for the most common route patterns without full parsing
    private def fast_scan_routes(router_prefixes : Hash(String, Array(String)) = Hash(String, Array(String)).new) : Array(JSRoutePattern)
      results = [] of JSRoutePattern
      fast_scan_loop_routes(router_prefixes, results) if @koa_bindings

      idx = 0
      limit = @tokens.size

      while idx < limit - 4
        # Pattern 1: identifier . http_method ( 'path' | `tpl` | identifier/concat )
        if @tokens[idx].type == :identifier &&
           @tokens[idx + 1].type == :dot &&
           route_verb?(@tokens[idx + 2], @tokens[idx].value) &&
           @tokens[idx + 3].type == :lparen
          if !route_handler_arg?(idx + 3) || http_client_receiver?(@tokens[idx].value, idx, idx + 3)
            idx += 1
            next
          end
          router_var = @tokens[idx].value
          method = @tokens[idx + 2].value
          paths = route_path_entries_from_args(idx + 4, allow_named_route: named_route_receiver?(router_var), receiver: router_var)

          # Create one route for each path with prefix
          start_pos = @tokens[idx].position
          each_prefixed_path(paths, router_var, router_prefixes, start_pos) do |path_entry, prefixed_path|
            results << create_route_with_params(method, prefixed_path, path_entry.path, start_pos, path_entry.is_regex?, router_var)
          end

          idx += 1
          next
        end

        # Pattern 1b: identifier [ 'http_method' ] ( 'path' )
        if @tokens[idx].type == :identifier &&
           @tokens[idx + 1].type == :lbracket &&
           @tokens[idx + 2].type == :string &&
           http_method_name?(@tokens[idx + 2].value) &&
           @tokens[idx + 3].type == :rbracket &&
           @tokens[idx + 4].type == :lparen
          if !route_handler_arg?(idx + 4) || http_client_receiver?(@tokens[idx].value, idx, idx + 4)
            idx += 1
            next
          end
          router_var = @tokens[idx].value
          method = @tokens[idx + 2].value
          paths = route_path_entries_from_args(idx + 5, allow_named_route: named_route_receiver?(router_var), receiver: router_var)

          start_pos = @tokens[idx].position
          each_prefixed_path(paths, router_var, router_prefixes, start_pos) do |path_entry, prefixed_path|
            results << create_route_with_params(method, prefixed_path, path_entry.path, start_pos, path_entry.is_regex?, router_var)
          end

          idx += 1
          next
        end

        # Pattern 1c: identifier . on ( 'METHOD' | [ 'M1', 'M2' ] , 'path' | [ paths ] , handler ) (Hono)
        if @on_routes &&
           @tokens[idx].type == :identifier &&
           @tokens[idx + 1].type == :dot &&
           @tokens[idx + 2].value == "on" &&
           @tokens[idx + 3].type == :lparen
          router_var = @tokens[idx].value
          methods = on_route_methods(idx + 4)
          path_idx = next_top_level_arg_index(idx + 4)
          if path_idx && !methods.empty? && !router_var.matches?(EVENT_EMITTER_RECEIVER) && route_handler_arg?(idx + 3)
            paths = route_path_entries_from_args(path_idx, receiver: router_var)
            start_pos = @tokens[idx].position
            each_prefixed_path(paths, router_var, router_prefixes, start_pos) do |path_entry, prefixed_path|
              methods.each do |method|
                results << create_route_with_params(method, prefixed_path, path_entry.path, start_pos, path_entry.is_regex?, router_var)
              end
            end
          end

          idx += 1
          next
        end

        # Pattern 2: identifier . route ( 'path' | `tpl` | ident | [ ] ) . http_method ... (chained)
        if @tokens[idx].type == :identifier &&
           @tokens[idx + 1].type == :dot &&
           @tokens[idx + 2].value == "route" &&
           @tokens[idx + 3].type == :lparen
          # Skip Hono sub-app mounts `app.route('/prefix', child)`: a
          # string/template path immediately followed by a comma carries a
          # second (router) argument, so this is a mount, not a chainable
          # route-builder. Without this guard the chain scanner below walks
          # past the call — across ASI statement boundaries — and
          # mis-attributes later verb calls to `/prefix`. The mount's prefix
          # is applied to the child via the first-pass `.route(...)` scan.
          if idx + 5 < @tokens.size &&
             (@tokens[idx + 4].type == :string || @tokens[idx + 4].type == :template_literal) &&
             @tokens[idx + 5].type == :comma
            idx += 1
            next
          end
          router_var = @tokens[idx].value
          # resolve path at idx+4
          paths = [] of PathEntry
          if idx + 4 < limit
            paths = route_path_entries_from_args(idx + 4, receiver: router_var)
          end

          route_rparen = skip_matching_paren(idx + 3)
          if route_rparen
            each_prefixed_path(paths, router_var, router_prefixes, @tokens[idx].position) do |path_entry, prefixed_path|
              # Walk the chained calls that follow `route(...)`. A member-call
              # chain is contiguous: the only thing that may follow the
              # closing paren and still belong to this statement is the '.'
              # of the next call. Stopping at anything else — rather than
              # only at a semicolon — is what makes this correct in
              # semicolon-free (ASI) style, where the previous scan ran on
              # into the next statement and hung its verbs on this path.
              # Still bounded so a pathological chain can't go quadratic.
              j = route_rparen + 1
              steps = 0
              max_steps = 1000
              while j + 2 < limit && steps < max_steps
                break unless @tokens[j].type == :dot && @tokens[j + 2].type == :lparen &&
                             (@tokens[j + 1].type == :identifier || http_method?(@tokens[j + 1]))
                method_rparen = skip_matching_paren(j + 2)
                break unless method_rparen
                # Non-verb links (`.all(...)`-style middleware) keep the
                # chain alive without emitting a route.
                # Each link is located at its own verb (see start_pos).
                if http_method?(@tokens[j + 1])
                  results << create_route_with_params(@tokens[j + 1].value, prefixed_path, path_entry.path, @tokens[j + 1].position, path_entry.is_regex?, router_var, pathless: true)
                end
                j = method_rparen + 1
                steps += 1
              end
            end
          end

          idx += 1
          next
        end

        idx += 1
      end

      results
    end

    # koa-router `for (const e of [{ method: 'get', path: '/x' }]) r[e.method](e.path, h)`
    # (see `JSLoopMountTable.expand_routes`).
    private def fast_scan_loop_routes(router_prefixes : Hash(String, Array(String)), results : Array(JSRoutePattern)) : Nil
      JSLoopMountTable.expand_routes(@source).each do |at, routes|
        receiver = @tokens.find { |token| token.position == at && token.type == :identifier } || next
        routes.each do |route|
          path = PathEntry.new(route.path, false)
          each_prefixed_path([path], receiver.value, router_prefixes, at) do |entry, prefixed_path|
            results << create_route_with_params(route.method, prefixed_path, entry.path, at, false, receiver.value)
          end
        end
      end
    end

    # `.use(` argument at `idx` is `child.routes()` or `child` alone.
    private def koa_pathless_child?(idx : Int32) : Bool
      return true if @tokens[idx]?.try(&.type) == :rparen
      @tokens[idx]?.try(&.type) == :dot && @tokens[idx + 1]?.try(&.value) == "routes" &&
        @tokens[idx + 2]?.try(&.type) == :lparen && @tokens[idx + 3]?.try(&.type) == :rparen &&
        @tokens[idx + 4]?.try(&.type) == :rparen
    end

    # Record each `const|let|var r = new …Router(…)` with its prefix and the
    # block that scopes it, kept only for names declared more than once.
    private def scan_koa_router_decls : Nil
      blocks = [] of Tuple(Int32, Int32)
      stack = [] of Int32
      @tokens.each do |token|
        if token.type == :lbrace
          stack << token.position
        elsif token.type == :rbrace && (open = stack.pop?)
          blocks << {open, token.position}
        end
      end
      @tokens.each_with_index do |token, idx|
        next unless token.value.in?("const", "let", "var")
        name = @tokens[idx + 1]?
        next unless name && name.type == :identifier && @tokens[idx + 2]?.try(&.value) == "=" &&
                    @tokens[idx + 3]?.try(&.value) == "new" && @tokens[idx + 4]?.try(&.value.ends_with?("Router"))
        prefix = ""
        if @tokens[idx + 5]?.try(&.type) == :lparen && @tokens[idx + 6]?.try(&.type) == :lbrace
          j = idx + 7
          while j + 2 < @tokens.size && @tokens[j].type != :rbrace
            if @tokens[j].value == "prefix" && @tokens[j + 1].type == :colon && @tokens[j + 2].type == :string
              prefix = @tokens[j + 2].value
              break
            end
            j += 1
          end
        end
        scope = blocks.select { |open, close| open < token.position && token.position < close }.min_by? { |open, close| close - open }
        (@router_decls[name.value] ||= [] of RouterDecl) << RouterDecl.new(prefix, scope.try(&.[0]) || -1, scope.try(&.[1]) || Int32::MAX)
      end
      @router_decls.select! { |_, decls| decls.size > 1 }
    end

    # The own prefix of the declaration of `name` in scope at `at`, for a
    # koa-router name declared more than once and never mounted or
    # re-prefixed in this file; nil leaves the name-keyed prefixes.
    private def scoped_router_prefix(name : String, at : Int32) : Array(String)?
      return if at < 0 || @router_decls.empty?
      decls = @router_decls[name]? || return
      return if @prefix_called.includes?(name) || @router_parents[name]?.try(&.empty?.!)
      decl = decls.select { |d| d.scope_start < at && at < d.scope_end }.min_by? { |d| d.scope_end - d.scope_start } || return
      [decl.prefix]
    end

    # An event emitter's `.on('get', '/room/1', cb)` has the shape of Hono's
    # `app.on('GET', '/path', handler)`.
    EVENT_EMITTER_RECEIVER = /\A(?:ee|io|ws|process|events?|\w*(?:[Ee]mitter|[Ss]ocket|[Ss]tream))\z/

    # The verbs of `app.on('GET', …)` / `app.on(['GET', 'POST'], …)`, read
    # from the first argument at `arg_idx`.
    private def on_route_methods(arg_idx : Int32) : Array(String)
      methods = [] of String
      list = @tokens[arg_idx]?.try(&.type) == :lbracket
      idx = list ? arg_idx + 1 : arg_idx
      while (token = @tokens[idx]?) && token.type == :string
        method = token.value.upcase
        methods << method if http_method_name?(method) && !methods.includes?(method)
        break unless list && @tokens[idx + 1]?.try(&.type) == :comma
        idx += 2
      end
      methods
    end

    private def parse_express_route : Array(JSRoutePattern)
      results = [] of JSRoutePattern
      idx = @position

      # Look for app.METHOD or router.METHOD patterns - only at current position
      if idx < @tokens.size - 2 &&
         (@tokens[idx].value == "app" ||
         @tokens[idx].value == "router" ||
         @tokens[idx].value.ends_with?("Router")) &&
         idx + 2 < @tokens.size &&
         @tokens[idx + 1].type == :dot &&
         http_method?(@tokens[idx + 2])
        method = @tokens[idx + 2].value.upcase

        # Look for the path string in parentheses
        path_idx = idx + 3
        if path_idx < @tokens.size &&
           @tokens[path_idx].type == :lparen &&
           path_idx + 1 < @tokens.size &&
           route_handler_arg?(path_idx)
          router_var = @tokens[idx].value
          path_entries = route_path_entries_from_args(path_idx + 1, allow_named_route: named_route_receiver?(router_var), receiver: router_var)
          @position = path_idx + 2 unless path_entries.empty?

          path_entries.each do |path_entry|
            base_path = path_entry.path
            raw_path = path_entry.path
            start_pos = @tokens[idx].position

            # Get all prefixes (supports multi-mount)
            prefixes_to_apply = if @router_prefixes.has_key?(router_var)
                                  @router_prefixes[router_var]
                                else
                                  [""] # No prefix
                                end

            prefixes_to_apply.each do |prefix|
              path = prefix.empty? ? base_path : JSMountPrefix.join(prefix, base_path)
              route = JSRoutePattern.new(method, path, raw_path, start_pos)
              route.receiver = router_var
              unless path_entry.is_regex?
                Noir::URLPath.add_params(route, path, *Noir::URLPath::COLON_THEN_BRACE)
              end
              results << route
            end
          end
        end
      end

      results
    end

    private def parse_fastify_route : JSRoutePattern?
      # Similar to Express but with fastify variable name
      # Only check at current position
      idx = @position

      # Look for fastify.METHOD patterns
      if idx < @tokens.size - 2 &&
         (@tokens[idx].value == "fastify" ||
         @tokens[idx].value == "app" ||
         @tokens[idx].value == "server") &&
         idx + 2 < @tokens.size &&
         @tokens[idx + 1].type == :dot &&
         http_method?(@tokens[idx + 2])
        method = @tokens[idx + 2].value.upcase

        # Look for the path string in parentheses
        path_idx = idx + 3
        if path_idx < @tokens.size &&
           @tokens[path_idx].type == :lparen &&
           path_idx + 1 < @tokens.size &&
           @tokens[path_idx + 1].type == :string
          path = @tokens[path_idx + 1].value

          # Advance our position past what we've parsed
          @position = path_idx + 2

          # Extract parameters from path
          start_pos = @tokens[idx].position
          route = JSRoutePattern.new(method, path, nil, start_pos)
          Noir::URLPath.add_params(route, path, *Noir::URLPath::COLON_THEN_BRACE)

          return route
        end
      end

      nil
    end

    # Top-level keys of an HTTP *client* options bag. A Restify route spec
    # keeps arbitrary keys (`authAction`, `validation`, `swagger`, ...) on
    # `req.route.spec`, so only these disqualify one.
    HTTP_CLIENT_OPTION_KEYS = Set{"host", "hostname", "port", "protocol", "agent", "socketPath", "headers"}

    private def parse_restify_route : JSRoutePattern?
      # Similar to Express but handle restify specific patterns like .del()
      # Only check at current position
      idx = @position

      # Look for <receiver>.METHOD patterns. Any receiver — a Restify server
      # is as often `srv` or a function parameter as `server` — gated, like
      # fast_scan, on a handler argument and on not being an HTTP client.
      if idx < @tokens.size - 2 &&
         @tokens[idx].type == :identifier &&
         !http_client_receiver?(@tokens[idx].value, idx, idx + 3) &&
         idx + 2 < @tokens.size &&
         @tokens[idx + 1].type == :dot &&
         route_verb?(@tokens[idx + 2], @tokens[idx].value)
        method = normalize_verb(@tokens[idx + 2].value)

        # Look for the path string in parentheses
        path_idx = idx + 3
        if path_idx < @tokens.size &&
           @tokens[path_idx].type == :lparen &&
           path_idx + 1 < @tokens.size &&
           route_handler_arg?(path_idx)
          path = nil
          # Handle both string and object pattern { path: '/route' }
          if @tokens[path_idx + 1].type == :string
            path = @tokens[path_idx + 1].value
            @position = path_idx + 2
          elsif @tokens[path_idx + 1].type == :lbrace
            # Look for the path property in the object. Restify accepts
            # both `{ path: '/x' }` and `{ url: '/x', name: '...' }` —
            # treat `url` as an alias for `path`. A route spec is only read
            # off a server or router (`store.get({ path }, cb)` and
            # `http.get({ socketPath, path }, cb)` have the same shape), and
            # not when a top-level key marks a client options bag. Keys of
            # nested objects (`validation: { … }`) are not the spec's own.
            obj_idx = path_idx + 2
            depth = 0
            spec = routing_receiver?(@tokens[idx].value)
            while spec && obj_idx + 2 < @tokens.size
              case @tokens[obj_idx].type
              when :lbrace, :lbracket, :lparen
                depth += 1
              when :rbrace, :rbracket, :rparen
                break if depth == 0
                depth -= 1
              else
                if depth == 0 && @tokens[obj_idx + 1].type == :colon &&
                   (@tokens[obj_idx - 1].type == :lbrace || @tokens[obj_idx - 1].type == :comma)
                  key = @tokens[obj_idx].value
                  spec = false if HTTP_CLIENT_OPTION_KEYS.includes?(key)
                  if path.nil? && (key == "path" || key == "url") && @tokens[obj_idx + 2].type == :string
                    path = @tokens[obj_idx + 2].value
                    @position = obj_idx + 3
                  end
                end
              end
              obj_idx += 1
            end
            path = nil unless spec
          end

          # If we found a path, create a route object
          if path
            start_pos = @tokens[idx].position
            route = JSRoutePattern.new(method, path, nil, start_pos)
            Noir::URLPath.add_params(route, path, *Noir::URLPath::COLON_THEN_BRACE)
            return route
          end
        end
      end

      nil
    end

    private def parse_generic_route : Array(JSRoutePattern)
      results = [] of JSRoutePattern
      # For unknown frameworks, just look for HTTP method patterns
      # Only check at current position
      idx = @position

      # Look for .METHOD patterns
      if idx > 0 &&
         idx < @tokens.size - 2 &&
         @tokens[idx].type == :dot &&
         http_method?(@tokens[idx + 1])
        # `router.get(...)` on a named receiver is `fast_scan_routes`' own.
        return results if @tokens[idx - 1].type == :identifier
        method = @tokens[idx + 1].value.upcase
        # A link of a method chain: `router.get(...).post(...)`.
        link = @tokens[idx - 1].type == :rparen

        # Look for the path string in parentheses
        path_idx = idx + 2
        if path_idx < @tokens.size &&
           @tokens[path_idx].type == :lparen &&
           path_idx + 1 < @tokens.size
          handler = route_handler_arg?(path_idx)
          first_arg_end = next_top_level_arg_index(path_idx + 1).try(&.- 1) || skip_matching_paren(path_idx)
          # Hono's `app.get('/x', h).post(h)`: a link whose first argument
          # is a handler serves the path of the verb link before it.
          pathless = link && first_arg_end && handler_shaped_arg?(path_idx + 1, first_arg_end)
          return results unless handler || pathless
          router_var = ""
          recv_idx = idx - 1
          if link && (owner = chain_owner(idx))
            router_var, recv_idx = owner
          end
          return results if http_client_receiver?(router_var.empty? ? @tokens[recv_idx].value : router_var, recv_idx, path_idx)
          if @tokens[idx - 1].value == "this"
            # `return this.get(url, {}, headers(ctx))` hands its result on
            # and passes no handler, so it is an API client's call even in a
            # file that imports a server framework.
            this_handler = this_handler_arg?(idx - 1, path_idx)
            return results if this_handler == false || (this_handler.nil? && (!@this_receiver_ok || value_context?(idx - 2)))
          end
          path_entries = route_path_entries_from_args(path_idx + 1, allow_named_route: named_route_receiver?(router_var), receiver: router_var)
          if pathless && path_entries.empty?
            path_entries = chained_link_paths(idx, router_var)
          elsif !handler
            return results
          end
          @position = path_idx + 2 unless path_entries.empty?
          # A chain link reports its own verb, as `route('/x').get()` links do.
          start_pos = link ? @tokens[idx + 1].position : @tokens[idx].position

          path_entries.each do |path_entry|
            base_path = path_entry.path
            raw_path = path_entry.path

            # Get all prefixes (supports multi-mount)
            prefixes_to_apply = [""] # Default: no prefix
            unless router_var.empty?
              if @router_prefixes.has_key?(router_var)
                prefixes_to_apply = @router_prefixes[router_var]
              end
            end

            prefixes_to_apply.each do |prefix|
              path = prefix.empty? ? base_path : JSMountPrefix.join(prefix, base_path)
              route = JSRoutePattern.new(method, path, raw_path, start_pos)
              route.receiver = router_var
              route.pathless = !!pathless
              unless path_entry.is_regex?
                Noir::URLPath.add_params(route, path, *Noir::URLPath::COLON_THEN_BRACE)
              end
              results << route
            end
          end
        end
      end

      results
    end

    private def parse_express_route_method : Array(JSRoutePattern)
      results = [] of JSRoutePattern
      # Parse app.route('/path').get(...).post(...) patterns
      idx = @position

      # First, check if we're continuing a chained route
      if @current_route_path.is_a?(String) && @current_route_start_idx
        # We're in the middle of a chain, look for the next method
        # Start from current position and scan forward
        method_idx = @position
        paren_depth = 0

        # First, skip past any function call we might be in the middle of
        while method_idx < @tokens.size
          if @tokens[method_idx].type == :lparen
            paren_depth += 1
          elsif @tokens[method_idx].type == :rparen
            paren_depth -= 1
            if paren_depth == 0
              method_idx += 1
              break
            end
          end
          method_idx += 1
        end

        # Now look for the next chained method. `method_idx` sits on the
        # token right after the previous call's closing paren, and a
        # member-call chain is contiguous — only a '.' can follow and still
        # belong to this statement. Scanning past anything else (the old
        # loop only stopped at a semicolon) attributed the verbs of the
        # following statements to this path whenever the file was written
        # in semicolon-free style.
        while method_idx < @tokens.size - 2
          break unless @tokens[method_idx].type == :dot &&
                       @tokens[method_idx + 2].type == :lparen &&
                       (@tokens[method_idx + 1].type == :identifier || http_method?(@tokens[method_idx + 1]))

          unless http_method?(@tokens[method_idx + 1])
            # A non-verb link (middleware, `.all(...)`-style helpers) keeps
            # the chain alive without producing a route.
            link_rparen = skip_matching_paren(method_idx + 2)
            break unless link_rparen
            method_idx = link_rparen + 1
            next
          end

          method = @tokens[method_idx + 1].value.upcase

          # Create routes for all prefixed paths
          paths = @current_route_paths || [@current_route_path.as(String)]
          raw_path = @current_route_raw_path || paths.first

          paths.each do |path|
            route = JSRoutePattern.new(method, path, raw_path, @tokens[method_idx + 1].position)
            Noir::URLPath.add_params(route, path, *Noir::URLPath::COLON_THEN_BRACE)
            results << route
          end

          @position = method_idx + 2 # Move past the dot and method name
          # Don't reset yet - there might be more methods chained
          return results
        end

        # No more methods found in chain, reset
        @current_route_path = nil
        @current_route_paths = nil
        @current_route_start_idx = nil
        @current_route_raw_path = nil
      end

      # Look for a new route() declaration - only at the current position
      # The main loop will iterate through all positions
      if idx < @tokens.size - 5 &&
         (@tokens[idx].value == "app" ||
         @tokens[idx].value == "router" ||
         @tokens[idx].value.ends_with?("Router")) &&
         idx + 2 < @tokens.size &&
         @tokens[idx + 1].type == :dot &&
         @tokens[idx + 2].value == "route" &&
         idx + 3 < @tokens.size &&
         @tokens[idx + 3].type == :lparen &&
         idx + 4 < @tokens.size &&
         @tokens[idx + 4].type == :string &&
         # Only an Express route-builder `app.route('/path').get()...` — the
         # string must be the SOLE argument (immediately followed by `)`).
         # `app.route('/prefix', child)` is a Hono sub-app mount (two args),
         # not a chainable route; treating it as one made the chain scanner
         # walk forward and mis-attribute later verb calls to `/prefix`.
         idx + 5 < @tokens.size &&
         @tokens[idx + 5].type == :rparen
        base_path = @tokens[idx + 4].value
        router_var = @tokens[idx].value
        raw_path = base_path

        # Get all prefixes for multi-mount support
        prefixes_to_apply = if @router_prefixes.has_key?(router_var)
                              @router_prefixes[router_var]
                            else
                              [""]
                            end

        paths = prefixes_to_apply.map { |prefix| prefix.empty? ? base_path : JSMountPrefix.join(prefix, base_path) }

        # Look for method chaining after .route('/path'). Same contiguity
        # rule as the continuation scan above: only a '.' may follow the
        # closing paren, otherwise the statement is over.
        method_idx = idx + 6 # Skip past string and closing paren
        while method_idx < @tokens.size - 2
          break unless @tokens[method_idx].type == :dot &&
                       @tokens[method_idx + 2].type == :lparen &&
                       (@tokens[method_idx + 1].type == :identifier || http_method?(@tokens[method_idx + 1]))

          unless http_method?(@tokens[method_idx + 1])
            link_rparen = skip_matching_paren(method_idx + 2)
            break unless link_rparen
            method_idx = link_rparen + 1
            next
          end

          method = @tokens[method_idx + 1].value.upcase

          # Create routes for all prefixed paths
          paths.each do |path|
            route = JSRoutePattern.new(method, path, raw_path, @tokens[method_idx + 1].position)
            Noir::URLPath.add_params(route, path, *Noir::URLPath::COLON_THEN_BRACE)
            results << route
          end

          # Set up for chain continuation (store all paths)
          @current_route_path = paths.first
          @current_route_paths = paths
          @current_route_start_idx = idx
          @current_route_raw_path = raw_path
          @position = method_idx + 2 # Move past dot and method
          return results
        end
      end

      results
    end

    private def parse_restify_apply_routes : JSRoutePattern?
      # Parse router.applyRoutes(server, '/prefix') patterns
      # Only check at the current position to avoid skipping other routes
      idx = @position

      if idx < @tokens.size - 3 &&
         (@tokens[idx].value.ends_with?("Router") || @tokens[idx].type == :identifier) &&
         idx + 2 < @tokens.size &&
         @tokens[idx + 1].type == :dot &&
         @tokens[idx + 2].value == "applyRoutes" &&
         idx + 3 < @tokens.size &&
         @tokens[idx + 3].type == :lparen
        # Look for prefix in second parameter
        prefix = ""
        if idx + 5 < @tokens.size && @tokens[idx + 5].type == :string
          prefix = @tokens[idx + 5].value
        end

        # Look back for routes defined on this router
        router_name = @tokens[idx].value
        back_idx = idx - 1
        route_count = 0

        while back_idx > 0 && route_count < 20 # Limit backward search
          if back_idx > 2 &&
             @tokens[back_idx - 2].value == router_name &&
             @tokens[back_idx - 1].type == :dot &&
             (http_method?(@tokens[back_idx]) ||
             @tokens[back_idx].value == "del") && # Restify uses 'del' for DELETE
             back_idx + 1 < @tokens.size &&
             @tokens[back_idx + 1].type == :lparen &&
             back_idx + 2 < @tokens.size &&
             @tokens[back_idx + 2].type == :string
            method = @tokens[back_idx].value.upcase
            # Handle restify's 'del' method which means DELETE
            method = "DELETE" if method.downcase == "del"

            path = @tokens[back_idx + 2].value
            full_path = prefix.empty? ? path : "#{prefix}#{path}"
            start_pos = @tokens[back_idx - 2].position

            # Create route with the prefix
            raw_path = path
            route = JSRoutePattern.new(method, full_path, raw_path, start_pos)
            Noir::URLPath.add_params(route, path, *Noir::URLPath::COLON_THEN_BRACE)

            # Resume past this `applyRoutes(` call. Jumping back to the route
            # walked forward onto the same call again, looping until the
            # iteration budget ran out and dropping every route after it.
            @position = idx + 4
            return route
          end
          back_idx -= 1
          route_count += 1
        end
      end

      nil
    end

    # `${NAME}` or `${NAME.key}` in a template constant.
    CONSTANT_PLACEHOLDER_RE = /\$\{\s*([A-Za-z_$][\w$]*(?:\.[A-Za-z_$][\w$]*)?)\s*\}/

    # Extract constant assignments from the tokens
    private def extract_constants
      fields = {} of String => String?
      idx = 0
      while idx < @tokens.size - 4
        # Look for const/let/var variableName = 'value' patterns
        if (@tokens[idx].value == "const" || @tokens[idx].value == "let" || @tokens[idx].value == "var") &&
           idx + 4 < @tokens.size &&
           @tokens[idx + 1].type == :identifier &&
           (@tokens[idx + 2].type == :assign || @tokens[idx + 2].value == "=") &&
           (@tokens[idx + 3].type == :string || @tokens[idx + 3].type == :template_literal)
          var_name = @tokens[idx + 1].value
          var_value = @tokens[idx + 3].value
          # `${accountApiPrefix}/tokens`: a template built from an earlier
          # (or imported) constant is that constant's value.
          if @tokens[idx + 3].type == :template_literal && var_value.includes?("${")
            var_value = var_value.gsub(CONSTANT_PLACEHOLDER_RE) { |whole, m| @constants[m[1]]? || whole }
          end
          @constants[var_name] = var_value
        end
        # A string class field, `public path = '/users'` (or `path: string =`,
        # `this.path = '/users'`), read as `this.path`.
        if @tokens[idx].type == :identifier && (field = string_field_value(idx))
          key = "this.#{@tokens[idx].value}"
          fields[key] = fields.has_key?(key) && fields[key] != field ? nil : field
        end
        idx += 1
      end
      # A field two classes of the file give different values stays unread.
      fields.each { |field_key, value| @constants[field_key] = value if value }
    end

    CLASS_FIELD_MODIFIERS = Set{"public", "private", "protected", "readonly", "static"}

    private def string_field_value(idx : Int32) : String?
      previous = idx >= 1 ? @tokens[idx - 1] : nil
      member = previous && (CLASS_FIELD_MODIFIERS.includes?(previous.value) ||
                            (previous.type == :dot && idx >= 2 && @tokens[idx - 2].value == "this"))
      return unless member
      value_idx = idx + 1
      value_idx += 2 if @tokens[value_idx]?.try(&.type) == :colon && @tokens[value_idx + 1]?.try(&.type) == :identifier
      return unless @tokens[value_idx]?.try(&.type) == :assign
      value = @tokens[value_idx + 1]? || return
      return if value.type != :string && (value.type != :template_literal || value.value.includes?("${"))
      # `a = 'x' + b` is no constant.
      return if @tokens[value_idx + 2]?.try(&.type) == :plus
      value.value
    end

    # Resolve dynamic path construction (template literals and concatenation)
    private def resolve_dynamic_path(start_idx : Int32, *, strict : Bool = false) : String?
      return if start_idx >= @tokens.size

      # Handle pure template literal case: `${variable}/path`
      if @tokens[start_idx].type == :template_literal &&
         (start_idx + 1 >= @tokens.size || @tokens[start_idx + 1].type != :plus)
        template = @tokens[start_idx].value
        # Basic variable substitution for ${variable} patterns
        @constants.each do |var_name, var_value|
          template = template.gsub("${#{var_name}}", var_value)
        end
        return template
      end

      # Handle string concatenation cases (including template literals in concatenation)
      result = String::Builder.new
      idx = start_idx

      # Parse concatenation chain: var1 + var2 + '/path' + var3
      while idx < @tokens.size
        if (@tokens[idx].type == :identifier || @tokens[idx].value == "this") &&
           (member_end = member_chain_end(idx)) > idx + 1 &&
           (member = @constants[member_name(idx, member_end)]?)
          # `ROUTES.users`, `this.path`: a member of an object constant.
          result << member
          idx = member_end - 1
        elsif @tokens[idx].type == :identifier
          var_name = @tokens[idx].value
          if value = @constants[var_name]?
            result << value
          else
            return if strict
            result << var_name # Keep variable name if not resolved
          end
        elsif @tokens[idx].type == :string
          result << @tokens[idx].value
        elsif @tokens[idx].type == :template_literal
          template = @tokens[idx].value
          # Basic variable substitution for ${variable} patterns
          @constants.each do |const_name, const_value|
            template = template.gsub("${#{const_name}}", const_value)
          end
          return if strict && template.includes?("${")
          result << template
        elsif @tokens[idx].type == :plus
          return if strict
          # Continue to next token
        else
          return if strict
          # End of concatenation chain
          break
        end

        idx += 1

        # Stop if we don't see a plus operator for continuation
        if idx < @tokens.size && @tokens[idx].type != :plus
          break
        elsif idx < @tokens.size && @tokens[idx].type == :plus
          idx += 1 # Skip the plus
        end
      end

      return if strict && !@tokens[idx]?.try(&.type.in?(:comma, :rparen, :rbracket))
      path = result.to_s
      strict ? path : path.presence
    end

    private def member_name(start_idx : Int32, end_idx : Int32) : String
      (start_idx...end_idx).step(2).join('.') { |idx| @tokens[idx].value }
    end

    # Iterates over paths with their prefixes, yielding (path_entry, prefixed_path) for each combination.
    # This consolidates the common prefix resolution logic used by both simple and chained route patterns.
    private def each_prefixed_path(
      paths : Array(PathEntry),
      router_var : String,
      router_prefixes : Hash(String, Array(String)),
      at : Int32 = -1,
      & : PathEntry, String ->
    )
      prefixes_to_apply = scoped_router_prefix(router_var, at) || router_prefixes.fetch(router_var, [""])

      paths.each do |path_entry|
        base_path = path_entry.path

        prefixes_to_apply.each do |prefix|
          prefixed_path = prefix.empty? ? base_path : JSMountPrefix.join(prefix, base_path)
          yield path_entry, prefixed_path
        end
      end
    end

    # Creates a route pattern and adds path params unless it's a regex path.
    # Restify's `del` and `opts` aliases to their HTTP methods.
    private def normalize_verb(method : String) : String
      case m = method.upcase
      when "DEL"  then "DELETE"
      when "OPTS" then "OPTIONS"
      else             m
      end
    end

    private def create_route_with_params(method : String, path : String, raw_path : String, start_pos : Int32, is_regex : Bool, receiver : String, pathless : Bool = false) : JSRoutePattern
      route = JSRoutePattern.new(normalize_verb(method), path, raw_path, start_pos)
      route.receiver = receiver
      route.pathless = pathless
      unless is_regex
        Noir::URLPath.add_params(route, path, *Noir::URLPath::COLON_THEN_BRACE)
      end
      route
    end

    # Returns false for paths that are clearly not HTTP route paths.
    # Valid route paths never contain "://" (external URLs) or whitespace (SQL, multi-line strings).
    private def valid_route_path?(path : String) : Bool
      return false if path.empty?
      return false if path.includes?("://")
      return false if path.each_char.any?(&.whitespace?)
      # Relative module specifiers. An HTTP route path is always rooted;
      # `./x` / `../x` is a filesystem-or-bundler path, and the shape reaches
      # this parser through calls that merely look like a verb-DSL — webpack
      # Module Federation's `container.get('./index')` (Superset's
      # `ExtensionsLoader.ts`) is the canonical case. `/.well-known/...` is
      # unaffected: it starts at the root.
      return false if path.starts_with?("./") || path.starts_with?("../")
      # Filter bare identifiers that leak in via `resolve_dynamic_path`
      # when an unresolved variable name is used as a `.get`/`.all`
      # argument — e.g. `Promise.all(Object.values(...).map(...))` would
      # otherwise produce a route named `Object`.
      #
      # A legitimate Express path either:
      #   - contains "/", or
      #   - is the wildcard literal "*" (catch-all / 404 handlers), or
      #   - starts with ":" (bare param routes like `app.get(":id", …)`).
      return false unless path.includes?("/") || path == "*" || path.starts_with?(":")
      true
    end

    # Remove path-to-regexp constraint groups that directly follow an
    # Express `:param` — `:id(\d+)` → `:id`, `:pk(${UUID_REGEX})` → `:pk`.
    # Only a `(` immediately after a `:identifier` is treated as a
    # constraint, so standalone groups like `/(?:a|b)/` are left intact.
    private def strip_param_regex_constraints(path : String) : String
      return path unless path.includes?(":") && path.includes?("(")

      result = String::Builder.new(path.bytesize)
      i = 0
      len = path.size
      while i < len
        ch = path[i]
        result << ch
        i += 1
        next unless ch == ':'

        name_start = i
        while i < len && (path[i].alphanumeric? || path[i] == '_')
          result << path[i]
          i += 1
        end

        # A `(` right after the param name opens a constraint group —
        # drop it and its balanced contents without emitting anything.
        if i > name_start && i < len && path[i] == '('
          depth = 0
          while i < len
            c = path[i]
            depth += 1 if c == '('
            depth -= 1 if c == ')'
            i += 1
            break if depth == 0
          end
        end
      end

      result.to_s
    end
  end
end
