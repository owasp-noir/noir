require "../go_binding"
require "../../ext/tree_sitter/tree_sitter"
require "../../utils/http_symbols"

module Noir
  # Tree-sitter-backed Go route extractor.
  #
  # Scope for this first cut: recognise the idioms shared by Gin / Echo /
  # Fiber / Hertz / Iris — a router or group object with HTTP-verb methods
  # attached (`r.GET("/path", handler)`), plus `.Group("/prefix")`
  # chaining so nested groups resolve correctly.
  #
  # This file holds the shared route/group model, engine discovery and
  # the generic router-chain walker; the sibling files in this directory
  # reopen the module with one framework family's decoders each
  # (beego / chi / gf / go-zero / net/http / go-restful / statics).
  module TreeSitterGoRouteExtractor
    extend self

    # HTTP verbs Gin/Echo/Fiber/etc. accept as method names on router
    # objects. Mixed case is allowed because both `r.GET(...)` (Gin) and
    # `r.Get(...)` (fiber, gin alt) appear in the wild.
    HTTP_VERB_METHODS = Set{
      "GET", "POST", "PUT", "DELETE", "PATCH", "HEAD", "OPTIONS", "QUERY",
      "Get", "Post", "Put", "Delete", "Patch", "Head", "Options", "Query",
      "ANY", "Any", "All",
    }

    # The seven canonical HTTP methods Echo's `e.Any`,
    # Beego's `*` route etc. all stand for. Used by analyzer-level
    # fan-out (see `fan_out_verbs`).
    ANY_FAN_OUT_VERBS = ["GET", "POST", "PUT", "PATCH", "DELETE", "HEAD", "OPTIONS"]

    # Returns the list of verbs to emit for a given extracted route
    # verb. `ANY` / `ALL` (case-insensitive — verbs are uppercased
    # before they reach this helper) expand to every canonical HTTP
    # method so downstream output formats list each method
    # explicitly instead of carrying a non-HTTP "ANY" verb that
    # tools like SARIF/Postman can't ingest. Anything else passes
    # through as a single-element list.
    def self.fan_out_verbs(verb : String, any_verbs : Array(String) = ANY_FAN_OUT_VERBS) : Array(String)
      case verb.upcase
      when "ANY", "ALL"
        any_verbs
      else
        # `Methods("GET, HEAD", ...)` carries a comma-separated list;
        # a plain verb is a one-element list of itself.
        return [verb] unless verb.includes?(',')
        verb.split(',').map(&.strip.upcase).reject(&.empty?)
      end
    end

    # Common non-router identifiers in Go code that expose `.Get(string)`
    # or `.Post(...)` style methods but emit *values*, not routes. The
    # selector-expression walk emits a verb route on every match of
    # `<operand>.<HttpVerb>(stringLit, ...)`, so without this guard
    # patterns like `gjson.Get(json, "Files.0.UID")`,
    # `header.Get("Content-Type")`, or `params.Get("user")` become
    # bogus `/Files.0.UID`, `/Content-Type`, `/user` endpoints.
    #
    # Keep this list conservative — it only rejects names that are
    # almost never used to hold a real router instance. Generic names
    # like `r`, `c`, `app`, `mux`, `engine` are intentionally not
    # included.
    NON_ROUTER_OPERANDS = Set{
      "gjson", "result", "results",
      "header", "headers", "Header", "Headers",
      "cookie", "cookies", "Cookie", "Cookies",
      "params", "Params", "values", "Values",
      "vars", "Vars",
      "url", "URL", "uri", "URI",
      "cache", "Cache",
      "db", "DB", "tx", "Tx", "conn", "Conn",
      "config", "cfg", "conf", "Config",
      "logger", "log",
      "client", "Client",
      "request", "Request", "req", "Req",
      "response", "Response", "resp", "Resp",
      "fixtures", "Fixtures",
      # Go's structured-logging package exposes `slog.Any("key",
      # value)` (and `Group`, `Attr`, etc.) which the verb-decoder
      # would otherwise read as `Any /key`. Pocketbase parks
      # several `slog.Any("subscriptions", ...)` calls per file.
      "slog",
      # uber-go/zap — the most widely used structured logger in Go —
      # exposes the field constructor `zap.Any("key", value)`. Without
      # this guard `global.GVA_LOG.Info(..., zap.Any("error", err))`
      # surfaces as a phantom `Any /error` route fanned across all 7
      # HTTP verbs (observed in gin-vue-admin: `/error`, `/mode`).
      "zap",
      # The stdlib net/http package: `http.Handle("/x", h)` /
      # `http.HandleFunc("/x", h)` register on the default ServeMux and
      # collide with chi's identically-named all-methods registrations
      # (chi `net_http_methods` path). `http` is never a chi router, so
      # exclude it — otherwise every `http.Handle`/`http.HandleFunc` in a
      # chi app (promhttp metrics, pprof, …) fans out to 7 phantom verbs.
      # (`http.Get`/`http.Post` client calls are already dropped by the
      # scheme / handler-arg guards.)
      "http",
      # Settings readers and stores whose `Get`/`Put` take a string key
      # and a value: `env.Get("_MINIO_SCANNER", config.EnableOn)` (the
      # minio/pkg `env` package), `store.Put("timeout", timeout)`.
      "env", "store",
      # Mattermost's structured logger: `mlog.Any("panic", r)`, the
      # `zap.Any` / `slog.Any` shape above under another name.
      "mlog",
    }

    # Chain methods that return the receiving router/group unchanged —
    # middleware / metadata registration. Gin's `RouterGroup.Use(...)`
    # and `Engine.Use(...)` (and Fiber's `app.Use(...)`) return
    # `IRoutes`, so `r.Use(mw).GET("/x", h)` and
    # `r.Group("/api").Use(mw).POST(...)` are valid, common shapes.
    #
    # Goyave's router exposes a fluent builder whose configuration
    # methods (`SetMeta`, `Middleware`, `CORS`, ...) all return the same
    # `*Router`, so `authRouter := subrouter.Group().SetMeta(k, v)` binds
    # `authRouter` to the group's prefix — the `.SetMeta(...)` tail must
    # be peeled to reach the prefix-bearing `.Group()` call underneath
    # (otherwise the parent prefix is lost and every route under
    # `authRouter` falls back to `/`).
    #
    # None of these add a path segment, so the operand walk peels them
    # and resolves the prefix against the underlying router/group rather
    # than dropping the route (or its prefix) entirely.
    PASSTHROUGH_CHAIN_METHODS = Set{
      "Use",
      # Goyave fluent-builder configuration methods (all return *Router).
      "SetMeta", "RemoveMeta", "Middleware", "GlobalMiddleware", "CORS",
      # PocketBase's `*router.RouterGroup` middleware binders return the
      # group unchanged, so `sub := rg.Group("/x").Bind(mw)` /
      # `.Unbind(id)` must be peeled to reach the `.Group("/x")` prefix.
      # Without this the group var goes unresolved and falls back to a
      # cross-file binding of the same name — pocketbase reuses `subGroup`
      # across handler files, so one file's `/health` leaked onto every
      # other file's routes.
      "Bind", "Unbind", "BindFunc", "UnbindFunc",
      # gorilla/mux `*Router` setters: `r.PathPrefix("/api").Subrouter().StrictSlash(true)`.
      "StrictSlash", "SkipClean", "UseEncodedPath",
    }

    # Beego registers controllers with `web.Router("/path", &Ctrl{},
    # "get:Method;post:Other")`. The receiver is the `web` package (v2,
    # `github.com/beego/beego/v2/server/web`) or the legacy `beego`
    # package alias (v1, `github.com/astaxie/beego`). Restricting the
    # operand to these two names keeps `something.Router(...)` calls on
    # unrelated types from minting phantom endpoints.
    BEEGO_ROUTER_OPERANDS = Set{"web", "beego"}

    # When a `web.Router` call carries no method-mapping string, Beego
    # auto-maps incoming requests to controller methods whose names match
    # an HTTP verb (Go-cased). Maps the receiver-method name to the HTTP
    # verb it serves so a mapping-less registration emits exactly the
    # methods the controller actually implements.
    BEEGO_CONTROLLER_HTTP_METHODS = {
      "Get"     => "GET",
      "Post"    => "POST",
      "Put"     => "PUT",
      "Delete"  => "DELETE",
      "Patch"   => "PATCH",
      "Head"    => "HEAD",
      "Options" => "OPTIONS",
    }

    # A static-file route: URL `url_prefix` serves files from disk
    # location `disk_path`.
    struct StaticPath
      getter url_prefix : String
      getter disk_path : String
      getter line : Int32

      def initialize(@url_prefix, @disk_path, @line)
      end
    end

    # Leads a group prefix that was not read in full: `r.Group(cfg.Base)`
    # is recorded as this alone, `r.Group(base+"/v1")` as this and `/v1`
    # (the tail `route_path_text` keeps). It travels with the prefix
    # through every group map, file and package, `group_join` keeps it in
    # front, and `Route.new` takes it off the path and marks the route. A
    # noncharacter, so no path a Go source spells can hold it.
    UNREAD_PREFIX = '\u{FDD0}'

    # Travels with a path read from one of several wrapper returns.
    HEURISTIC_PREFIX = '\u{FDD2}'

    # Whether a group prefix was not read in full (see `UNREAD_PREFIX`).
    def self.unread_prefix?(prefix : String) : Bool
      prefix.includes?(UNREAD_PREFIX)
    end

    struct Route
      getter router_name : String         # variable the verb is called on
      getter verb : String                # upper-cased verb
      getter path : String                # route path with group prefix applied
      getter raw_path : String            # path literal as written
      getter handler : String             # text of the handler argument (identifier or lambda snippet)
      getter offset : Int32               # end byte of the handler-bearing registration
      getter line : Int32                 # 0-based line number of the call expression
      getter query_params : Array(String) # query-param constraints extracted from e.g. mux's `.Queries(...)`
      # The file the route is registered in when that is not the walked
      # source: a route helper declared in another file (see `RouteHelperIndex#external`).
      property file : String? = nil
      # 0-based row where the last handler argument starts (an inline
      # closure is declared there), when the decoder records it.
      property handler_row : Int32? = nil
      # The path's leading operand was not read: `route_path_text` kept the
      # literal tail of `options.BaseURL+"/status"`, so the real path may
      # have something in front of `path`. A group or mount prefix joined
      # on later does not read that operand either. Also set when the
      # prefix of a group the route sits on was not read in full
      # (`r.Group(base+"/v1")`, `r.Group(cfg.BasePath)`): the prefix then
      # carries `UNREAD_PREFIX`, which is taken off `path` here.
      # A router-builder helper's group parameter no call site gave a
      # readable prefix is marked by `GoEngine#unread_builder_routes`.
      # Leave routes unmarked when the group map has no entry for their receiver.
      getter? prefix_unresolved : Bool
      property? prefix_heuristic : Bool = false

      def initialize(@router_name, @verb, path : String, @raw_path, @handler, @line,
                     @query_params : Array(String) = [] of String,
                     @handler_args : Array(String) = [] of String,
                     *, @offset : Int32, @prefix_unresolved : Bool = false)
        if path.includes?(UNREAD_PREFIX)
          path = path.delete(UNREAD_PREFIX)
          @raw_path = @raw_path.delete(UNREAD_PREFIX)
          path = "/" if path.empty?
          @prefix_unresolved = true
        end
        if path.includes?(HEURISTIC_PREFIX)
          path = path.delete(HEURISTIC_PREFIX)
          @raw_path = @raw_path.delete(HEURISTIC_PREFIX)
          @prefix_heuristic = true
        end
        @path = path
      end

      # The route one element of a route table registers (see `TableLoop`):
      # at the element's row, its handler for a handler argument naming the
      # loop variable's field, and `verb` when the element sets it.
      def for_table_element(element : TableElement, verb : String? = nil) : Route
        route = self
        route.retarget!(element, verb)
        route
      end

      protected def retarget!(element : TableElement, verb : String?)
        @line = element.row
        @offset = element.offset
        @verb = verb if verb
        @handler = element.texts[@handler]? || @handler
        @handler_args = @handler_args.map { |arg| element.texts[arg]? || arg }
      end

      # Keep the handler, table row and parameter attribution of this registration.
      def under_field_prefix(prefix : String) : self
        path = Noir::TreeSitterGoRouteExtractor.group_join(prefix, @path)
        placed = Route.new(@router_name, @verb, path, @raw_path, @handler, @line,
          @query_params, @handler_args, offset: @offset, prefix_unresolved: @prefix_unresolved)
        placed.prefix_heuristic = true if prefix_heuristic?
        placed.handler_row = @handler_row
        placed.file = @file
        placed
      end

      # This registration with `base`, the group prefix the name map placed
      # it under, replaced by `prefix` (see `sub_app_mounts`). Nil when the
      # path does not start with `base` or `base` was not read in full.
      def remounted(base : String, prefix : String) : self?
        return if @prefix_unresolved || base.includes?(UNREAD_PREFIX) || base.includes?(HEURISTIC_PREFIX)
        rest = @path
        unless base.empty?
          head = base.rstrip('/')
          return unless rest == head || rest.starts_with?("#{head}/")
          rest = rest[head.size..]
        end
        placed = self
        placed.place!(Noir::TreeSitterGoRouteExtractor.group_join(prefix, rest))
        placed
      end

      protected def place!(@path : String)
      end

      # Marks the route (see `GoEngine#unread_builder_routes`).
      def unresolve_prefix! : self
        @prefix_unresolved = true
        self
      end

      # The mark an endpoint built from this route carries (`Endpoint#resolution`).
      def resolution : Hash(String, String)?
        return {"prefix" => Endpoint::RESOLUTION_UNRESOLVED} if @prefix_unresolved
        {"prefix" => Endpoint::RESOLUTION_HEURISTIC} if @prefix_heuristic
      end

      # Text of every handler argument after the path, middleware included
      # (`r.GET("/x", RateLimit(), listX)` -> `["RateLimit()", "listX"]`),
      # with `append(mw, h)...` spreads flattened. Decoders that don't
      # record them fall back to the single `handler`.
      def handler_args : Array(String)
        @handler_args.empty? ? [@handler] : @handler_args
      end
    end

    # Functions passed directly as the sole handler that never use their one
    # argument. A local binding could shadow a same-file function, so keep
    # only names seen exclusively as function declarations and call arguments.
    def self.functions_ignoring_argument(source : String, routes : Array(Route)) : Set(String)
      names = routes.compact_map { |r| r.handler if r.handler_args.size == 1 && r.handler.matches?(/\A\w+\z/) }.to_set
      unused = Set(String).new
      return unused if names.empty?
      Noir::TreeSitter.parse_go(source) do |root|
        next if Noir::TreeSitter.node_has_error?(root)
        Noir::TreeSitter.each_named_child(root) do |decl|
          next unless Noir::TreeSitter.node_type(decl) == "function_declaration"
          name = Noir::TreeSitter.field(decl, "name") || next
          text = Noir::TreeSitter.node_text(name, source)
          unused << text if names.includes?(text) && ignores_argument?(decl, source)
        end
        next if unused.empty?
        Noir::TreeSitter.walk(root) do |node|
          next unless Noir::TreeSitter.node_type(node) == "identifier"
          name = Noir::TreeSitter.node_text(node, source)
          next unless unused.includes?(name)
          parent = Noir::TreeSitter.parent(node) || next
          unless {"argument_list", "function_declaration"}.includes?(Noir::TreeSitter.node_type(parent))
            unused.delete(name)
          end
        end
      end
      unused
    end

    private def self.ignores_argument?(decl : LibTreeSitter::TSNode, source : String) : Bool
      body = Noir::TreeSitter.field(decl, "body") || return false
      params = Noir::TreeSitter.field(decl, "parameters") || return false
      return false unless LibTreeSitter.ts_node_named_child_count(params) == 1
      param = Noir::TreeSitter.first_named_child(params) || return false
      return false unless Noir::TreeSitter.node_type(param) == "parameter_declaration" && LibTreeSitter.ts_node_named_child_count(param) <= 2
      name = Noir::TreeSitter.field(param, "name") || return true
      ident = Noir::TreeSitter.node_text(name, source)
      !Noir::TreeSitter.node_text(body, source).matches?(/\b#{Regex.escape(ident)}\b/)
    end

    # Appends the text of a handler argument to `sink`, flattening the
    # `append(mws, h)...` spread Hertz/Gin apps use for middleware chains.
    private def address_of?(arg : LibTreeSitter::TSNode, source : String) : Bool
      return false unless Noir::TreeSitter.node_type(arg) == "unary_expression"
      operator = Noir::TreeSitter.field(arg, "operator")
      !operator.nil? && Noir::TreeSitter.node_text(operator, source) == "&"
    end

    private def collect_handler_arg_texts(arg : LibTreeSitter::TSNode, source : String, sink : Array(String))
      case Noir::TreeSitter.node_type(arg)
      when "variadic_argument"
        Noir::TreeSitter.each_named_child(arg) { |child| collect_handler_arg_texts(child, source, sink) }
        return
      when "call_expression"
        function = Noir::TreeSitter.field(arg, "function")
        if function && Noir::TreeSitter.node_text(function, source) == "append" && (args = Noir::TreeSitter.field(arg, "arguments"))
          Noir::TreeSitter.each_named_arg(args) { |child| collect_handler_arg_texts(child, source, sink) }
          return
        end
      end
      sink << Noir::TreeSitter.node_text(arg, source)
    end

    # Parses `source` and returns every verb route it can resolve.
    # `external_groups` supplies group prefixes defined in other files of
    # the same Go package, so cross-file patterns like
    # `routes.go` calling `v1.GET(...)` under a `v1 := r.Group("/v1")`
    # declared in `main.go` resolve correctly.
    # `group_method` is the method name used for grouping — Gin/Echo/Fiber/
    # Hertz use `.Group(...)`, Iris uses `.Party(...)`. Mux uses the
    # special two-call chain `<parent>.PathPrefix("/prefix").Subrouter()`;
    # pass `"Subrouter"` and the collector will peek through the chain to
    # pull the prefix from the `.PathPrefix(...)` call.
    # `handle_method` is the "method-first" shape some routers use
    # (httprouter's `.Handle("METHOD", "/path", handler)`); set to nil
    # to disable.
    # `handlefunc_methods` enables mux's
    # `<router>.HandleFunc("/path", h).Methods("METHOD")` chain — the
    # outer call is `.Methods(...)`, so this piggybacks on the walk rather
    # than `decode_verb_call`.
    # `router_fields` names the struct fields the package declares with a
    # router type (`router *gin.Engine`), so `s.router.GET(...)` has a
    # router receiver; see `router_operand_info`. An entry ending in `()`
    # names an accessor call (`router.V1()`); see `accessor_call_info`.
    # `static_methods` reads `<router>.Static("/url", "dir")` mounts as routes
    # with the upper-cased method as verb and no handler required, so a mount
    # takes the prefix its receiver gives a verb (Echo's `g.Static`).
    def extract_routes(source : String,
                       external_groups : Hash(String, String) = Hash(String, String).new,
                       group_method : String = "Group",
                       handle_method : (String | Array(String))? = nil,
                       handlefunc_methods : Bool = false,
                       group_aliases : Array(String) = [] of String,
                       extra_verbs : Array(String) = [] of String,
                       handle_many_method : String? = nil,
                       handle_many_methods : Array(String) = [] of String,
                       closure_group_methods : Array(String) = [] of String,
                       mount_methods : Array(String) = [] of String,
                       verb_calls : Bool = true,
                       string_seed : Hash(String, String)? = nil,
                       extra_group_methods : Array(String) = [] of String,
                       literal_join : Bool = false,
                       router_fields : Set(String) = Set(String).new,
                       static_methods : Array(String) = [] of String,
                       package_sources : Array(String) = [] of String,
                       methods_vars : Bool = false,
                       method_values : Bool = false,
                       mounted_apps : MountedApps? = nil) : Array(Route)
      routes = [] of Route
      group_prefixes = external_groups.dup
      all_handle_many = handle_many_methods.dup
      all_handle_many << handle_many_method if handle_many_method && !all_handle_many.includes?(handle_many_method)
      # `methods_vars` (Echo): a handle-many methods argument named by a
      # variable, on a receiver `echo_receiver?` accepts, is read through
      # `package_methods_var` over this file and `package_sources`.
      methods_var = if methods_vars
                      cache = Hash(String, Array(String)?).new
                      ->(name : String) { cache.put_if_absent(name) { package_methods_var(name, [source] + package_sources, all_handle_many) } }
                    end
      # `method_values` (Gin): a method slot named by a variable is read
      # through `method_value` over this file and `package_sources`.
      method_reader = if method_values
                        slot_calls = handle_method.is_a?(String) ? [handle_method] : (handle_method || [] of String).dup
                        MethodValueReader.new(source, package_sources, slot_calls + all_handle_many)
                      end
      Noir::TreeSitter.parse_go(source) do |root|
        string_values = collect_string_values(root, source, string_seed)
        mux_chained_operands = Set(String).new

        drop_local_self_regroups(group_prefixes, self_regroups(root, source, group_method)) unless group_prefixes.empty?

        # Sub-app mounts (Fiber `app.Mount("/mnt", micro)`) bind the mounted
        # app's variable to the prefix. Collected before the group walk so
        # groups derived from the mounted app inherit it.
        collect_mounts(root, source, group_prefixes, mount_methods, string_values) unless mount_methods.empty?

        # The whole-file map may select another function's local with the
        # same name. Keep that reported placement, with its by-name evidence.
        declarations = Hash(UInt32, String).new
        first_prefix = Hash(String, String).new
        conflicting = Set(String).new
        Noir::TreeSitter.walk(root) do |node|
          next unless group_assignment_node?(node)
          name = collect_group(node, source, group_prefixes, group_method, group_aliases, string_values, extra_group_methods)
          next unless name && (prefix = group_prefixes[name]?)
          declarations[LibTreeSitter.ts_node_start_byte(node)] = prefix
          conflicting << name if first_prefix.put_if_absent(name) { prefix } != prefix
        end

        # Closure-scoped groups (Iris `Party("/x", func(p){...})` /
        # `PartyFunc("/x", func(p){...})`) — collected after the flat
        # group map so a closure receiver that is itself a package-level
        # group resolves correctly.
        closure_groups = closure_group_methods.empty? ? [] of ClosureGroup : collect_closure_groups(root, source, closure_group_methods, group_prefixes)

        subrouters = [] of SubrouterDecl
        mux_helpers = mux_route_helpers(root, source) if handlefunc_methods
        mux_closures = Set(String).new if mux_helpers && !mux_helpers.empty?
        if handlefunc_methods
          Noir::TreeSitter.walk(root) do |node|
            collect_subrouter_decl(node, source, subrouters)
            collect_mux_closure(node, source, mux_closures) if mux_closures
            next unless Noir::TreeSitter.node_type(node) == "call_expression"
            next unless mux_route_chain_call?(node, source)
            function = Noir::TreeSitter.field(node, "function")
            next unless function
            operand = Noir::TreeSitter.field(function, "operand")
            next unless operand
            next unless Noir::TreeSitter.node_type(operand) == "call_expression"
            mux_chained_operands << node_key(operand)
          end
        end

        declarers = DeclarerCache.new
        decode = ->(node : LibTreeSitter::TSNode, values : Hash(String, String)) do
          found = [] of Route
          if verb_calls && (route = decode_verb_call(node, source, group_prefixes, extra_verbs, group_method, group_aliases, values, closure_groups, literal_join, declarers, router_fields, static_methods))
            found << route
          elsif handle_method && (route = decode_handle_call(node, source, group_prefixes, handle_method, group_method, group_aliases, values, router_fields, method_reader))
            found << route
          elsif !all_handle_many.empty? && (many = decode_handle_many_call(node, source, group_prefixes, all_handle_many, group_method, group_aliases, values, router_fields, methods_var, method_reader)) && !many.empty?
            found.concat(many)
          elsif handlefunc_methods && !mux_chained_operands.includes?(node_key(node))
            # Mux's `.Methods(...)` can list several verbs at once
            # (`.Methods("GET", "POST")`), so the decoder returns an
            # array and we fan out into one Route per verb.
            found.concat(decode_handlefunc_methods_call(node, source, group_prefixes, values, subrouters))
          end
          found
        end
        string_calls = StringRangeCalls.new
        tables = collect_table_loops(root, source, string_values, string_calls)
        Noir::TreeSitter.walk(root) do |node|
          next unless Noir::TreeSitter.node_type(node) == "call_expression"
          found = decode_string_range(node, string_values, string_calls) { |values| decode.call(node, values) }
          if found.empty? && mux_helpers && mux_closures
            found = mux_forwarded_routes(node, source, group_prefixes, string_values, mux_helpers, mux_closures)
          end
          if found.empty? && !tables.empty?
            found = table_routes(node, source, tables, string_values) { |values| decode.call(node, values) }
          end
          found.map! do |route|
            name = route.router_name
            if conflicting.includes?(name) && (binding = Noir::GoBinding.local(name, node, source)) &&
               (local = declarations[LibTreeSitter.ts_node_start_byte(binding.declaration)]?) && local != group_prefixes[name]? &&
               !closure_prefix_for(closure_groups, LibTreeSitter.ts_node_start_byte(node), name)
              route.prefix_heuristic = true
            end
            route
          end unless conflicting.empty?
          found.map! { |route| mark_unbound_static(route, node, root, source, declarations, group_prefixes, external_groups, static_methods, package_sources) } unless static_methods.empty?
          if mounted_apps && !mounted_apps.empty?
            found.map! { |route| remount(route, node, source, group_prefixes, mounted_apps) }
          end
          routes.concat(found)
        end
      end
      dedupe_routes(routes)
    end

    # A mount whose receiver this function binds to something other than
    # the group the whole-file map names (`r := echo.New()` next to another
    # function's `r := e.Group("/admin")`), or takes as a parameter, is
    # marked: its prefix is not this binding's. A receiver this function
    # does not bind keeps the prefix only when every binding of the name in
    # the file is that group (see `only_group_bindings?`) and no other file
    # of the package (`package_sources`) binds the name at all.
    private def mark_unbound_static(route : Route, node : LibTreeSitter::TSNode, root : LibTreeSitter::TSNode,
                                    source : String, declarations : Hash(UInt32, String), groups : Hash(String, String),
                                    external : Hash(String, String), static_methods : Array(String),
                                    package_sources : Array(String)) : Route
      name = route.router_name
      return route unless static_methods.any? { |m| m.upcase == route.verb } && (prefix = groups[name]?)
      if local = Noir::GoBinding.local(name, node, source)
        return route if !local.parameter && declarations[LibTreeSitter.ts_node_start_byte(local.declaration)]? == prefix
      elsif external.fetch(name, prefix) == prefix && only_group_bindings?(name, prefix, root, source, declarations) &&
            package_sources.none? { |other| binds_name?(name, other) }
        return route
      end
      route.prefix_heuristic = true
      route
    end

    # A route on a mounted sub-app or on a group built on one, found by
    # its receiver's binding (see `sub_app_mounts`), takes that binding's
    # full prefix. Any other route keeps the name map's.
    private def remount(route : Route, node : LibTreeSitter::TSNode, source : String,
                        groups : Hash(String, String), apps : MountedApps) : Route
      name = route.router_name
      return route unless name.matches?(Noir::GoBinding::IDENT)
      prefix = if local = Noir::GoBinding.local(name, node, source)
                 apps.locals[LibTreeSitter.ts_node_start_byte(local.declaration)]? unless local.parameter
               elsif !function_declares?(name, node, source)
                 apps.package_vars[name]?
               end
      prefix ? route.remounted(groups[name]? || "", prefix) || route : route
    end

    # Whether `name` is bound in the file at least once, and every binding
    # (`name := ...`, `name = ...`, `var name = ...`, a parameter) is a
    # group the map reads as `prefix`. `var name *echo.Group` binds nothing.
    private def only_group_bindings?(name : String, prefix : String, root : LibTreeSitter::TSNode,
                                     source : String, declarations : Hash(UInt32, String)) : Bool
      bound = false
      other = false
      each_binding(name, root, source) do |node|
        group = Noir::TreeSitter.node_type(node) != "parameter_declaration" &&
                declarations[LibTreeSitter.ts_node_start_byte(node)]? == prefix
        group ? (bound = true) : (other = true)
      end
      bound && !other
    end

    # Whether `source` binds `name` anywhere (see `each_binding`).
    private def binds_name?(name : String, source : String) : Bool
      return false unless source.includes?(name)
      binding_names(source).includes?(name)
    end

    # `mark_unbound_static` may ask about several route receivers across the
    # same package. Cache each source's binding names once so those lookups
    # do not parse every sibling file for every static registration.
    @@binding_names_memo = Hash(UInt64, Set(String)).new
    @@binding_names_mutex = Mutex.new
    Noir::ExtractionResultCache.register_clearer { @@binding_names_mutex.synchronize { @@binding_names_memo.clear } }

    private def binding_names(source : String) : Set(String)
      key = Noir::ExtractionResultCache.key(source, "go_route_binding_names")
      Noir::ExtractionResultCache.fetch(@@binding_names_memo, key, @@binding_names_mutex) do
        names = Set(String).new
        Noir::TreeSitter.parse_go(source) do |root|
          Noir::TreeSitter.walk(root) do |node|
            list = case Noir::TreeSitter.node_type(node)
                   when "short_var_declaration", "assignment_statement"
                     Noir::TreeSitter.field(node, "left")
                   when "var_spec"
                     Noir::TreeSitter.field(node, "value") ? node : nil
                   when "parameter_declaration"
                     node
                   end
            next unless list
            Noir::TreeSitter.each_named_child(list) do |child|
              names << Noir::TreeSitter.node_text(child, source) if Noir::TreeSitter.node_type(child) == "identifier"
            end
          end
        end
        names
      end
    end

    # Each node under `root` that binds `name`: `name := ...`, `name = ...`,
    # `var name = ...` or a parameter. `var name *echo.Group` binds nothing.
    private def each_binding(name : String, root : LibTreeSitter::TSNode, source : String, &block : LibTreeSitter::TSNode ->)
      Noir::TreeSitter.walk(root) do |node|
        names = case Noir::TreeSitter.node_type(node)
                when "short_var_declaration", "assignment_statement" then Noir::TreeSitter.field(node, "left")
                when "var_spec"                                      then node if Noir::TreeSitter.field(node, "value")
                when "parameter_declaration"                         then node
                end
        block.call(node) if names && identifier_in?(names, name, source)
      end
    end

    # `<parent>.<mount>("/prefix", <app>)` -> `groups[app] = parent prefix + "/prefix"`.
    private def collect_mounts(root : LibTreeSitter::TSNode,
                               source : String,
                               groups : Hash(String, String),
                               mount_methods : Array(String),
                               string_values : Hash(String, String))
      Noir::TreeSitter.walk(root) do |node|
        next unless Noir::TreeSitter.node_type(node) == "call_expression"
        function = Noir::TreeSitter.field(node, "function")
        next unless function && Noir::TreeSitter.node_type(function) == "selector_expression"
        operand = Noir::TreeSitter.field(function, "operand")
        field = Noir::TreeSitter.field(function, "field")
        next unless operand && field && mount_methods.includes?(Noir::TreeSitter.node_text(field, source))
        args = Noir::TreeSitter.field(node, "arguments")
        next unless args
        prefix = nil
        app = nil
        Noir::TreeSitter.each_named_arg(args) do |arg|
          if prefix.nil?
            prefix = path_expr_text(arg, source, string_values)
            break if prefix.nil?
          elsif app.nil? && Noir::TreeSitter.node_type(arg) == "identifier"
            app = Noir::TreeSitter.node_text(arg, source)
          end
        end
        next unless (p = prefix) && (a = app) && p.starts_with?('/')
        parent = groups[Noir::TreeSitter.node_text(operand, source)]? || ""
        groups[a] = parent.empty? ? p : group_join(parent, p)
      end
    end

    # Extracts only `<name> := <parent>.<group_method>("/prefix")`
    # declarations. Used by the Go engine to run a cross-file fixpoint
    # so group names defined in one file but referenced in another are
    # known by the time `extract_routes` runs on the referencing file.
    def extract_groups(source : String,
                       external_groups : Hash(String, String) = Hash(String, String).new,
                       group_method : String = "Group",
                       group_aliases : Array(String) = [] of String,
                       string_seed : Hash(String, String)? = nil) : Hash(String, String)
      group_prefixes = external_groups.dup
      Noir::TreeSitter.parse_go(source) do |root|
        string_values = collect_string_values(root, source, string_seed)

        regroups = self_regroups(root, source, group_method)
        drop_local_self_regroups(group_prefixes, regroups)
        Noir::TreeSitter.walk(root) do |node|
          next unless group_assignment_node?(node)
          collect_group(node, source, group_prefixes, group_method, group_aliases, string_values)
        end
        unexported_self_regroups(regroups).each { |name| group_prefixes.delete(name) }
      end
      group_prefixes
    end

    # `r = r.Group("/a")` stacks onto whatever r held on entry. Returns
    # `{local, package_level, other}`: names rebound that way inside a
    # function that itself declares them (param or local var), names
    # rebound that way anywhere else (package-level vars), and names the
    # file also binds from something else (`r := app.Group("/x")`).
    # Scoped per function, so `func h(w, r *http.Request)` elsewhere in the
    # file doesn't make a package-level `r` look local.
    # (Zero-arg alias calls bind with `||=` and are already idempotent.)
    private def self_regroups(root : LibTreeSitter::TSNode,
                              source : String,
                              group_method : String) : Tuple(Set(String), Set(String), Set(String))
      local = Set(String).new
      package_level = Set(String).new
      others = Set(String).new
      Noir::TreeSitter.each_named_child(root) do |decl|
        # Function scopes in this declaration, disjoint and in source order:
        # the function itself, or each `var f = func(...) {...}` literal.
        scopes = if {"function_declaration", "method_declaration"}.includes?(Noir::TreeSitter.node_type(decl))
                   [decl]
                 else
                   var_func_literals(decl)
                 end
        declared = Hash(Int32, Set(String)).new
        scope_index = 0
        Noir::TreeSitter.walk(decl) do |node|
          next unless binding = regroup_binding(node, source, group_method)
          name, self_bound = binding
          if !self_bound
            others << name
            next
          end
          # `walk` is pre-order, so binding start bytes never decrease.
          start = LibTreeSitter.ts_node_start_byte(node)
          while scope_index < scopes.size && LibTreeSitter.ts_node_end_byte(scopes[scope_index]) <= start
            scope_index += 1
          end
          scope = scopes[scope_index]?
          names = (declared[scope_index] ||= declared_names(scope, source)) if scope && LibTreeSitter.ts_node_start_byte(scope) <= start
          (names && names.includes?(name) ? local : package_level) << name
        end
      end
      {local, package_level, others}
    end

    # `func` literals bound directly by a top-level `var` (`var setup =
    # func(g *gin.RouterGroup) {...}`), each its own function scope. The
    # surrounding `var (...)` block stays package level.
    private def var_func_literals(decl : LibTreeSitter::TSNode) : Array(LibTreeSitter::TSNode)
      literals = [] of LibTreeSitter::TSNode
      return literals unless Noir::TreeSitter.node_type(decl) == "var_declaration"
      specs = [] of LibTreeSitter::TSNode
      Noir::TreeSitter.each_named_child(decl) do |child|
        case Noir::TreeSitter.node_type(child)
        when "var_spec"      then specs << child
        when "var_spec_list" then Noir::TreeSitter.each_named_child(child) { |s| specs << s if Noir::TreeSitter.node_type(s) == "var_spec" }
        end
      end
      specs.each do |spec|
        next unless value = Noir::TreeSitter.field(spec, "value")
        if Noir::TreeSitter.node_type(value) == "func_literal"
          literals << value
        else
          Noir::TreeSitter.each_named_child(value) { |v| literals << v if Noir::TreeSitter.node_type(v) == "func_literal" }
        end
      end
      literals
    end

    # `{name, self_bound}` for a `<name> = <chain>.<group_method>(...)`
    # binding; `self_bound` when the chain is rooted at `<name>` itself.
    private def regroup_binding(node : LibTreeSitter::TSNode, source : String, group_method : String) : Tuple(String, Bool)?
      return unless group_assignment_node?(node)
      var_spec = Noir::TreeSitter.node_type(node) == "var_spec"
      left = Noir::TreeSitter.field(node, var_spec ? "name" : "left")
      right = Noir::TreeSitter.field(node, var_spec ? "value" : "right")
      return unless left && right
      name_node = identifier_or_first_child(left)
      current = Noir::TreeSitter.first_named_child(right)
      return unless name_node && current && Noir::TreeSitter.node_type(name_node) == "identifier"
      grouped = false
      while Noir::TreeSitter.node_type(current) == "call_expression"
        function = Noir::TreeSitter.field(current, "function")
        break unless function && Noir::TreeSitter.node_type(function) == "selector_expression"
        field = Noir::TreeSitter.field(function, "field")
        operand = Noir::TreeSitter.field(function, "operand")
        break unless field && operand
        grouped ||= Noir::TreeSitter.node_text(field, source) == group_method
        current = operand
      end
      return unless grouped
      name = Noir::TreeSitter.node_text(name_node, source)
      {name, Noir::TreeSitter.node_type(current) == "identifier" && Noir::TreeSitter.node_text(current, source) == name}
    end

    # Package-level names the file only ever rebinds from themselves
    # (`var r fiber.Router` set in a sibling file). Their value already
    # includes whatever the name held on entry, so exporting it would feed
    # it back as this file's seed (`/a/a`) and clash with the sibling's
    # real binding. Locally bound names keep exporting their own value,
    # which is what lets the package map flag a reused local name as
    # ambiguous; their seed is dropped by `drop_local_self_regroups`.
    private def unexported_self_regroups(regroups : Tuple(Set(String), Set(String), Set(String))) : Set(String)
      local, package_level, others = regroups
      package_level - others - local
    end

    # A self-regrouped name its function binds locally (`func f(r
    # fiber.Router) { r = r.Group("/a") }`) starts from that local binding,
    # not from a same-named package group, so its seed is dropped. A
    # package-level var (`var r fiber.Router` set in a sibling file) keeps
    # its seed.
    private def drop_local_self_regroups(groups : Hash(String, String),
                                         regroups : Tuple(Set(String), Set(String), Set(String)))
      return if groups.empty?
      local, package_level, _ = regroups
      local.each { |name| groups.delete(name) unless package_level.includes?(name) }
    end

    # Parameter and variable names declared in one function (closures
    # included).
    private def declared_names(decl : LibTreeSitter::TSNode, source : String) : Set(String)
      names = Set(String).new
      Noir::TreeSitter.walk(decl) do |node|
        case Noir::TreeSitter.node_type(node)
        when "parameter_declaration", "var_spec"
          Noir::TreeSitter.each_named_child(node) do |child|
            names << Noir::TreeSitter.node_text(child, source) if Noir::TreeSitter.node_type(child) == "identifier"
          end
        when "short_var_declaration"
          if left = Noir::TreeSitter.field(node, "left")
            Noir::TreeSitter.each_named_child(left) do |child|
              names << Noir::TreeSitter.node_text(child, source) if Noir::TreeSitter.node_type(child) == "identifier"
            end
          end
        end
      end
      names
    end

    # A Gin "router-builder" helper — `func F(rg *gin.RouterGroup) {...}`
    # — whose body registers routes onto the passed-in group. `param` is
    # the group parameter's name; `start_row`/`end_row` bound the
    # declaration so the caller can suppress the (prefix-less) routes the
    # whole-file pass would otherwise emit for it.
    struct RouterBuilder
      getter param : String
      getter start_row : Int32
      getter end_row : Int32

      getter receiver : String?

      def initialize(@param, @start_row, @end_row, @receiver = nil)
      end
    end

    # Detects top-level Gin router-builder helpers. The canonical gin
    # project layout splits registration across `func addXRoutes(rg
    # *gin.RouterGroup)` helpers called from a central `getRoutes()` with
    # a versioned group (`addUserRoutes(router.Group("/v1"))`). The group
    # prefix lives at the call site, not in the helper, so the helper's
    # routes need that prefix grafted on (see `extract_routes_from_function`).
    # Returns `{func_name => RouterBuilder}`; only functions with exactly
    # one `*gin.RouterGroup` parameter qualify (an ambiguous count can't be
    # bound to a single prefix). `type_name` is the group type's final
    # identifier: `RouterGroup` for Gin/Hertz, `Group` for Echo. Methods
    # count too (`func (h *Handler) Register(v1 *echo.Group)`, called as
    # `h.Register(v1)`), keyed by the method name. With `qualifier`, the
    # parameter type must be exactly `qualifier.type_name` (bare `type_name`
    # for `""`), not any type whose last segment is `type_name`.
    def collect_router_group_builders(source : String, type_name : String | Array(String) = "RouterGroup", qualifier : String? = nil) : Hash(String, RouterBuilder)
      result = Hash(String, RouterBuilder).new
      duplicates = Set(String).new
      router_group_builders(source, type_name, qualifier).each do |name, builder|
        if result.has_key?(name) || duplicates.includes?(name)
          duplicates << name
          result.delete(name)
        else
          result[name] = builder
        end
      end
      result
    end

    # Expansion needs a unique name. Attribution also needs the groups in
    # overloaded methods that the expansion pass deliberately skipped.
    def router_group_builders(source : String, type_name : String | Array(String), qualifier : String?) : Array({String, RouterBuilder})
      builders = [] of {String, RouterBuilder}
      Noir::TreeSitter.parse_go(source) do |root|
        Noir::TreeSitter.walk(root) do |node|
          next unless {"function_declaration", "method_declaration"}.includes?(Noir::TreeSitter.node_type(node))
          name_node = Noir::TreeSitter.field(node, "name")
          params = Noir::TreeSitter.field(node, "parameters")
          next unless name_node && params
          param = router_group_param_name(params, source, type_name, qualifier)
          next unless param
          name = Noir::TreeSitter.node_text(name_node, source)
          receiver = Noir::TreeSitter.field(node, "receiver").try { |recv| receiver_type_name(recv, source) }
          builders << {name, RouterBuilder.new(param, Noir::TreeSitter.node_start_row(node), Noir::TreeSitter.node_end_row(node), receiver)}
        end
      end
      builders
    end

    # Returns the sole `*gin.RouterGroup` parameter's name, or nil when
    # the function has zero or more than one such parameter.
    private def router_group_param_name(params : LibTreeSitter::TSNode, source : String, type_name : String | Array(String), qualifier : String? = nil) : String?
      found = nil
      count = 0
      Noir::TreeSitter.each_named_child(params) do |decl|
        next unless Noir::TreeSitter.node_type(decl) == "parameter_declaration"
        type_node = Noir::TreeSitter.field(decl, "type")
        name_node = Noir::TreeSitter.field(decl, "name")
        next unless type_node && name_node
        # Generic arguments are not part of the name:
        # `*router.RouterGroup[*core.RequestEvent]` is a `RouterGroup`.
        written = Noir::TreeSitter.node_text(type_node, source).lchop('*').split('[').first
        if qualifier
          next unless written == (qualifier.empty? ? type_name : "#{qualifier}.#{type_name}")
        elsif type_name.is_a?(Array)
          next unless type_name.includes?(written.split('.').last)
        else
          next unless written.split('.').last == type_name
        end
        count += 1
        found = Noir::TreeSitter.node_text(name_node, source)
      end
      count == 1 ? found : nil
    end

    # One construction of a router-wrapper type (`type Admin struct {
    # fiber.Router }`): the literal's qualifier and type name as written,
    # and the prefix of the group its router field is built from, nil when
    # that is not read.
    record WrapperConstruction, qualifier : String, type_name : String, prefix : String?

    # Every construction of the wrapper types in `source`: each composite
    # literal (`&Admin{Router: admin}`, `svr.Admin{admin}`) and each
    # `new(Admin)`. `types` maps a wrapper type name to whether the struct
    # has that one field only (a positional literal is read only then);
    # `field` is the embedded router's field name (`Router`).
    #
    # The prefix is read only when the field's value is an identifier bound
    # once, in the function the literal sits in, to a group built off a root
    # router (`admin := app.Group("/api/admin", mw)` with `app *fiber.App`
    # or `app := fiber.New()`), or off such a group. Anything else is a
    # construction with no prefix: the root itself, a group handed in as a
    # parameter (its prefix is the caller's), a package-level literal, an
    # inline call, a `new(Admin)` filled in later, a variable bound again
    # anywhere in the function (`admin = app.Group("/b")`).
    def collect_router_wrapper_constructions(source : String, types : Hash(String, Bool), field : String,
                                             group_method : String = "Group") : Array(WrapperConstruction)
      found = [] of WrapperConstruction
      Noir::TreeSitter.parse_go(source) do |root|
        literals = [] of {String, String, String, LibTreeSitter::TSNode}
        Noir::TreeSitter.walk(root) do |node|
          case Noir::TreeSitter.node_type(node)
          when "composite_literal"
            type_node = Noir::TreeSitter.field(node, "type") || next
            qualifier, _, name = Noir::TreeSitter.node_text(type_node, source).rpartition('.')
            next unless types.has_key?(name)
            value = wrapped_router_value(node, source, field, types[name])
            function = value && enclosing_function(node)
            if value && function
              literals << {qualifier, name, value, function}
            else
              found << WrapperConstruction.new(qualifier, name, nil)
            end
          when "call_expression"
            callee = Noir::TreeSitter.field(node, "function")
            next unless callee && Noir::TreeSitter.node_text(callee, source) == "new"
            arg = Noir::TreeSitter.field(node, "arguments").try { |args| Noir::TreeSitter.first_named_arg(args) } || next
            qualifier, _, name = Noir::TreeSitter.node_text(arg, source).rpartition('.')
            found << WrapperConstruction.new(qualifier, name, nil) if types.has_key?(name)
          end
        end
        next if literals.empty?
        string_values = collect_string_values(root, source)
        function_groups = Hash(String, Hash(String, String)).new
        literals.each do |(qualifier, name, value, function)|
          groups = function_groups.put_if_absent(node_key(function)) { rooted_function_groups(function, source, group_method, string_values) }
          # Treat partially resolved group prefixes as missing. Routes registered through their
          # wrappers stay unmarked.
          found << WrapperConstruction.new(qualifier, name, groups[value]?.try { |p| p unless unread_prefix?(p) })
        end
      end
      found
    end

    # The identifier a wrapper literal stores in its router field: the
    # `Router: admin` element, or the sole positional element of a
    # one-field struct. Nil for anything else.
    private def wrapped_router_value(literal : LibTreeSitter::TSNode, source : String, field : String, single : Bool) : String?
      body = Noir::TreeSitter.field(literal, "body") || return
      elements = [] of LibTreeSitter::TSNode
      Noir::TreeSitter.each_named_child(body) { |child| elements << child unless Noir::TreeSitter.node_type(child) == "comment" }
      value = nil
      elements.each do |element|
        next unless Noir::TreeSitter.node_type(element) == "keyed_element"
        parts = [] of LibTreeSitter::TSNode
        Noir::TreeSitter.each_named_child(element) do |child|
          parts << (Noir::TreeSitter.node_type(child) == "literal_element" ? Noir::TreeSitter.first_named_child(child) || child : child)
        end
        value = parts[1] if parts.size == 2 && Noir::TreeSitter.node_text(parts[0], source) == field
      end
      if value.nil? && single && elements.size == 1 && Noir::TreeSitter.node_type(elements[0]) == "literal_element"
        value = Noir::TreeSitter.first_named_child(elements[0])
      end
      return unless value && Noir::TreeSitter.node_type(value) == "identifier"
      Noir::TreeSitter.node_text(value, source)
    end

    private def enclosing_function(node : LibTreeSitter::TSNode) : LibTreeSitter::TSNode?
      current = Noir::TreeSitter.parent(node)
      while current
        return current if {"function_declaration", "method_declaration"}.includes?(Noir::TreeSitter.node_type(current))
        current = Noir::TreeSitter.parent(current)
      end
    end

    # The groups `function` builds off a root router it holds (a root-typed
    # parameter or a `New()` result) or off one of those groups, in source
    # order. A group built off anything else, a parameter group included,
    # is left out, and so is a name bound more than once in the function
    # (by `:=`, `=`, `var` or `range`, to a group or to anything else): which
    # binding a literal saw depends on where it sits, which is not read.
    private def rooted_function_groups(function : LibTreeSitter::TSNode, source : String, group_method : String,
                                       string_values : Hash(String, String)) : Hash(String, String)
      roots = Set(String).new
      groups = Hash(String, String).new
      bindings = Hash(String, Int32).new(0)
      Noir::TreeSitter.walk(function) do |node|
        case Noir::TreeSitter.node_type(node)
        when "parameter_declaration"
          collect_engine_param(node, source, roots)
        when "range_clause"
          count_bound_names(Noir::TreeSitter.field(node, "left"), source, bindings)
        when "short_var_declaration", "assignment_statement", "var_spec"
          # A `var_spec`'s names are its own identifier children.
          count_bound_names(Noir::TreeSitter.node_type(node) == "var_spec" ? node : Noir::TreeSitter.field(node, "left"), source, bindings)
          collect_engine_assignment(node, source, roots)
          parent = group_call_operand(node, source, group_method) || next
          next unless roots.includes?(parent) || groups.has_key?(parent)
          collect_group(node, source, groups, group_method, string_values: string_values)
        end
      end
      groups.reject! { |name, _| bindings[name] > 1 }
      groups
    end

    # Counts each plain identifier on the left of a binding (`a, b :=`,
    # `x =`, `var x`); a field target (`s.R = g`) binds no local.
    private def count_bound_names(left : LibTreeSitter::TSNode?, source : String, bindings : Hash(String, Int32))
      return unless left
      if Noir::TreeSitter.node_type(left) == "identifier"
        bindings[Noir::TreeSitter.node_text(left, source)] += 1
        return
      end
      Noir::TreeSitter.each_named_child(left) do |child|
        bindings[Noir::TreeSitter.node_text(child, source)] += 1 if Noir::TreeSitter.node_type(child) == "identifier"
      end
    end

    # `x` in `v := x.Group(...)`; nil for any other right-hand side,
    # a chained `x.Group(...).Use(mw)` included.
    private def group_call_operand(decl : LibTreeSitter::TSNode, source : String, group_method : String) : String?
      right = Noir::TreeSitter.node_type(decl) == "var_spec" ? Noir::TreeSitter.field(decl, "value") : Noir::TreeSitter.field(decl, "right")
      call = right.try { |r| Noir::TreeSitter.first_named_child(r) } || return
      return unless Noir::TreeSitter.node_type(call) == "call_expression"
      function = Noir::TreeSitter.field(call, "function") || return
      return unless Noir::TreeSitter.node_type(function) == "selector_expression"
      return unless Noir::TreeSitter.field(function, "field").try { |f| Noir::TreeSitter.node_text(f, source) } == group_method
      operand = Noir::TreeSitter.field(function, "operand") || return
      Noir::TreeSitter.node_text(operand, source) if Noir::TreeSitter.node_type(operand) == "identifier"
    end

    # Finds calls to any of the named builder functions and returns
    # `[{func_name, group_arg, qualifier}]`. The group argument names the
    # group passed in (`addUserRoutes(v1)` -> `{"addUserRoutes", "v1", ""}`),
    # which the caller resolves to a prefix via the package group map;
    # `qualifier` is the package alias of a cross-package call
    # (`routes.AddUsers(v1)` -> `"routes"`) or the receiver of a method call
    # (`h.Register(v1)` -> `"h"`). The group is the first argument `groups`
    # knows, so `BindBackupApi(app, api)` reads `api`; with none known it is
    # the first argument, as before.
    # An inline `addX(api.Group("/posts"))` (or mux's
    # `addX(r.PathPrefix("/posts").Subrouter())`) comes back as the composed
    # prefix when `groups` knows `api` (`/api/v1/posts`), else as the literal.
    # A Group prefix not read in full carries the unread marker and any safe
    # literal tail, under the same `route_path_text` rules as a route path.
    #
    # `slice_builders` maps a registration slice to the builders appended to
    # it (go-admin's `routerCheckRole = append(routerCheckRole,
    # registerDictRouter)`): a call on the value of a `range` over that slice
    # (`for _, f := range routerCheckRole { f(v, auth) }`) calls each of them.
    #
    # Inside one of the `scopes` builders, an argument that is its group
    # parameter or a group built off it (`orders := rg.Group("/orders")`,
    # an inline `rg.Group("/users")`) comes back as `HANDED_PREFIX` followed
    # by the path relative to the parameter: its prefix is whatever the
    # builder is handed.
    def collect_router_builder_callsites(source : String, builders : Set(String),
                                         groups : Hash(String, String) = Hash(String, String).new,
                                         slice_builders : Hash(String, Array(String)) = Hash(String, Array(String)).new,
                                         scopes : Hash(String, RouterBuilder) = Hash(String, RouterBuilder).new,
                                         ambiguous_methods : Set(String) = Set(String).new) : Array(Tuple(String, String, String, Int32, String?, UInt32))
      calls = [] of Tuple(String, String, String, Int32, String?, UInt32)
      return calls if builders.empty?
      Noir::TreeSitter.parse_go(source) do |root|
        values = nil
        scope_groups = builder_param_groups(root, source, scopes)
        Noir::TreeSitter.walk(root) do |node|
          next unless Noir::TreeSitter.node_type(node) == "call_expression"
          fn = Noir::TreeSitter.field(node, "function")
          next unless fn
          fn_text = Noir::TreeSitter.node_text(fn, source)
          qualifier, _, name = fn_text.rpartition('.')
          targets = if builders.includes?(name)
                      [name]
                    elsif qualifier.empty? && !slice_builders.empty? && (slice = ranged_slice(node, name, source)) &&
                          (appended = slice_builders[slice]?) && appended.size <= MAX_SLICE_BUILDERS
                      appended.select { |builder| builders.includes?(builder) }
                    else
                      [] of String
                    end
          next if targets.empty?
          args = Noir::TreeSitter.field(node, "arguments")
          next unless args
          row = Noir::TreeSitter.node_start_row(node)
          scoped = scope_groups.find { |(first, last, _)| first <= row <= last }.try(&.[2])
          call_groups = scoped ? groups.merge(scoped) : groups
          first_text = nil
          first_seen = false
          arg_text = nil
          Noir::TreeSitter.each_named_arg(args) do |arg|
            values ||= collect_string_values(root, source) if Noir::TreeSitter.node_type(arg) == "call_expression"
            text = builder_arg_text(arg, source, call_groups, values)
            text = scoped[text]? || text if scoped && text && Noir::TreeSitter.node_type(arg) == "identifier"
            unless first_seen
              first_seen = true
              first_text = text
            end
            if text && (text.starts_with?('/') || unread_prefix?(text) || text.includes?(HANDED_PREFIX) || groups.has_key?(text))
              arg_text = text
              break
            end
          end
          next unless first_seen
          arg_text ||= first_text
          receiver_type = nil
          if ambiguous_methods.includes?(name) && qualifier.matches?(Noir::GoBinding::IDENT)
            local = Noir::GoBinding.local(qualifier, node, source)
            receiver_type = local.try(&.type.presence) || local.try(&.expression(source).match(Noir::GoBinding::TYPE_LITERAL).try(&.[1]))
          end
          targets.each { |target| calls << {target, arg_text || "__unresolved__", qualifier, row, receiver_type, LibTreeSitter.ts_node_start_byte(node)} }
        end
      end
      calls
    end

    # Each builder expansion walks the package again, so loops over more builders than this remain
    # unprefixed.
    MAX_SLICE_BUILDERS = 200

    # Stands for the prefix a builder is handed (see
    # `collect_router_builder_callsites`).
    HANDED_PREFIX = '\u{FDD1}'

    # `{start_row, end_row, groups}` per `scopes` builder: its group
    # parameter bound to `HANDED_PREFIX`, and each group its body builds off
    # it (`Group`, iris's `Party`, mux's `Subrouter`) to `HANDED_PREFIX` and
    # the path below the parameter.
    private def builder_param_groups(root : LibTreeSitter::TSNode, source : String,
                                     scopes : Hash(String, RouterBuilder)) : Array(Tuple(Int32, Int32, Hash(String, String)))
      found = [] of Tuple(Int32, Int32, Hash(String, String))
      return found if scopes.empty?
      no_values = Hash(String, String).new
      Noir::TreeSitter.each_named_child(root) do |decl|
        next unless {"function_declaration", "method_declaration"}.includes?(Noir::TreeSitter.node_type(decl))
        name = Noir::TreeSitter.field(decl, "name").try { |n| Noir::TreeSitter.node_text(n, source) } || next
        rb = scopes[name]? || next
        next unless rb.start_row == Noir::TreeSitter.node_start_row(decl)
        groups = {rb.param => HANDED_PREFIX.to_s}
        Noir::TreeSitter.field(decl, "body").try do |body|
          Noir::TreeSitter.walk(body) do |node|
            next unless group_assignment_node?(node)
            collect_group(node, source, groups, "Group", string_values: no_values, extra_group_methods: ["Party"])
            collect_group(node, source, groups, "Subrouter", string_values: no_values)
          end
        end
        groups.select! { |_, prefix| prefix.includes?(HANDED_PREFIX) }
        found << {rb.start_row, rb.end_row, groups}
      end
      found
    end

    # The slice `var` ranges over in the `for _, var := range slice` around
    # `call` (in the same function), or nil, also when the declaration it
    # sits in, closures included, declares a slice of that name itself (a
    # local `routers := ...` shadowing the package one).
    private def ranged_slice(call : LibTreeSitter::TSNode, var : String, source : String) : String?
      node = Noir::TreeSitter.parent(call)
      depth = 0
      slice = nil
      in_function = true
      while node && depth < Noir::TreeSitter::MAX_AST_DEPTH
        if in_function && slice.nil? && Noir::TreeSitter.node_type(node) == "for_statement"
          Noir::TreeSitter.each_named_child(node) do |child|
            next unless Noir::TreeSitter.node_type(child) == "range_clause"
            left = Noir::TreeSitter.field(child, "left")
            right = Noir::TreeSitter.field(child, "right")
            next unless left && right && Noir::TreeSitter.node_type(right) == "identifier"
            bound = false
            Noir::TreeSitter.each_named_child(left) do |id|
              bound ||= Noir::TreeSitter.node_text(id, source) == var
            end
            slice = Noir::TreeSitter.node_text(right, source) if bound
          end
        end
        case Noir::TreeSitter.node_type(node)
        when "func_literal"
          return unless slice
          in_function = false
        when "function_declaration", "method_declaration"
          return slice && !function_declares?(node, slice, source) ? slice : nil
        end
        node = Noir::TreeSitter.parent(node)
        depth += 1
      end
    end

    # The function or method declaration `node` sits in, or nil at file
    # scope.
    private def enclosing_declaration(node : LibTreeSitter::TSNode) : LibTreeSitter::TSNode?
      current = Noir::TreeSitter.parent(node)
      depth = 0
      while current && depth < Noir::TreeSitter::MAX_AST_DEPTH
        return current if {"function_declaration", "method_declaration"}.includes?(Noir::TreeSitter.node_type(current))
        current = Noir::TreeSitter.parent(current)
        depth += 1
      end
    end

    # Whether `function` declares `name`: a parameter, `name := ...`,
    # `var name ...` or a `range` variable anywhere in it.
    private def function_declares?(function : LibTreeSitter::TSNode, name : String, source : String) : Bool
      found = false
      Noir::TreeSitter.walk(function) do |node|
        next if found
        case Noir::TreeSitter.node_type(node)
        when "parameter_declaration", "var_spec"
          Noir::TreeSitter.each_named_child(node) do |id|
            found ||= Noir::TreeSitter.node_type(id) == "identifier" && Noir::TreeSitter.node_text(id, source) == name
          end
        when "short_var_declaration", "range_clause"
          Noir::TreeSitter.field(node, "left").try do |left|
            Noir::TreeSitter.each_named_child(left) do |id|
              found ||= Noir::TreeSitter.node_type(id) == "identifier" && Noir::TreeSitter.node_text(id, source) == name
            end
          end
        end
      end
      found
    end

    # The `builders` appended to each slice in `source`
    # (`routerCheckRole = append(routerCheckRole, registerDictRouter)`), read
    # off the syntax tree so comments and strings do not count.
    def collect_builder_slice_appends(source : String, builders : Set(String)) : Hash(String, Array(String))
      appends = Hash(String, Array(String)).new
      # Declaration start byte and slice name -> whether it declares it.
      local_slices = Hash({UInt32, String}, Bool).new
      Noir::TreeSitter.parse_go(source) do |root|
        Noir::TreeSitter.walk(root) do |node|
          next unless Noir::TreeSitter.node_type(node) == "assignment_statement"
          left = Noir::TreeSitter.field(node, "left").try { |l| Noir::TreeSitter.first_named_child(l) }
          call = Noir::TreeSitter.field(node, "right").try { |r| Noir::TreeSitter.first_named_child(r) }
          next unless left && call && Noir::TreeSitter.node_type(left) == "identifier" && Noir::TreeSitter.node_type(call) == "call_expression"
          next unless Noir::TreeSitter.field(call, "function").try { |fn| Noir::TreeSitter.node_text(fn, source) == "append" }
          slice = Noir::TreeSitter.node_text(left, source)
          args = Noir::TreeSitter.field(call, "arguments") || next
          names = [] of String
          Noir::TreeSitter.each_named_arg(args) do |arg|
            names << Noir::TreeSitter.node_text(arg, source) if Noir::TreeSitter.node_type(arg) == "identifier"
          end
          next unless names.first? == slice
          # An append to a local slice of the package slice's name.
          if decl = enclosing_declaration(node)
            next if local_slices.put_if_absent({LibTreeSitter.ts_node_start_byte(decl), slice}) { function_declares?(decl, slice, source) }
          end
          names = names[1..].select { |name| builders.includes?(name) }
          (appends[slice] ||= [] of String).concat(names) unless names.empty?
        end
      end
      appends
    end

    # A router-builder call argument as `collect_router_builder_callsites`
    # reports it: an identifier's name, or the prefix an inline
    # `router.Group("/v1")` / `r.PathPrefix("/v1").Subrouter()` builds
    # (stacked on the receiver's prefix when `groups` knows it). An unread
    # Group prefix keeps only the route path tail `route_path_text` allows.
    private def builder_arg_text(arg : LibTreeSitter::TSNode, source : String, groups : Hash(String, String), values : Hash(String, String)? = nil) : String?
      return Noir::TreeSitter.node_text(arg, source) if Noir::TreeSitter.node_type(arg) == "identifier"
      return unless Noir::TreeSitter.node_type(arg) == "call_expression"
      strings = values || Hash(String, String).new
      gfn = Noir::TreeSitter.field(arg, "function")
      return unless gfn && Noir::TreeSitter.node_type(gfn) == "selector_expression"
      operand = Noir::TreeSitter.field(gfn, "operand")
      case Noir::TreeSitter.node_text(gfn, source).split(".").last
      when "Group", "Party"
        gargs = Noir::TreeSitter.field(arg, "arguments")
        return unless gargs
        lit = nil
        Noir::TreeSitter.each_named_child(gargs) do |ga|
          if (text = path_expr_text(ga, source, strings)) && text.starts_with?("/")
            lit = text
            break
          end
        end
        if lit.nil? && (first = Noir::TreeSitter.first_named_arg(gargs)) && string_expr_text(first, source, strings).nil?
          lit = unread_group_prefix(first, source, strings)
        end
        parent = operand && groups[Noir::TreeSitter.node_text(operand, source)]?
        lit && parent ? group_join(parent, lit) : lit
      when "Subrouter"
        operand.try { |chain| subrouter_chain_prefix(chain, source, groups, strings) }
      end
    end

    # Extracts the verb routes registered inside one named function's body,
    # seeding `external_groups` with the function's group parameter bound to
    # a call-site prefix (`{rg => "/v1"}`). This grafts the call-site prefix
    # onto routes a router-builder helper registers on its parameter group
    # (`users := rg.Group("/users"); users.GET("/")` -> `/v1/users/`). Route
    # line numbers stay relative to `source` so code paths remain accurate.
    # `group_method: "Subrouter", handlefunc_methods: true` reads a mux
    # helper (`func InitUser(users *mux.Router)`) the way `extract_routes` does.
    def extract_routes_from_function(source : String, func_name : String,
                                     external_groups : Hash(String, String),
                                     handle_method : String? = nil,
                                     string_seed : Hash(String, String)? = nil,
                                     group_method : String = "Group",
                                     handlefunc_methods : Bool = false,
                                     literal_join : Bool = false,
                                     static_methods : Array(String) = [] of String) : Array(Route)
      routes = [] of Route
      Noir::TreeSitter.parse_go(source) do |root|
        string_values = collect_string_values(root, source, string_seed)
        find_function_body_node(root, source, func_name) do |body|
          group_prefixes = external_groups.dup
          Noir::TreeSitter.walk(body) do |node|
            next unless group_assignment_node?(node)
            collect_group(node, source, group_prefixes, group_method, [] of String, string_values)
          end
          chained = Set(String).new
          subrouters = [] of SubrouterDecl
          if handlefunc_methods
            Noir::TreeSitter.walk(body) do |node|
              collect_subrouter_decl(node, source, subrouters)
              next unless Noir::TreeSitter.node_type(node) == "call_expression" && mux_route_chain_call?(node, source)
              operand = Noir::TreeSitter.field(node, "function").try { |fn| Noir::TreeSitter.field(fn, "operand") }
              chained << node_key(operand) if operand && Noir::TreeSitter.node_type(operand) == "call_expression"
            end
          end
          declarers = DeclarerCache.new
          string_calls = StringRangeCalls.new
          tables = collect_table_loops(root, source, string_values, string_calls)
          Noir::TreeSitter.walk(body) do |node|
            next unless Noir::TreeSitter.node_type(node) == "call_expression"
            decode = ->(values : Hash(String, String)) do
              if handlefunc_methods
                chained.includes?(node_key(node)) ? [] of Route : decode_handlefunc_methods_call(node, source, group_prefixes, values, subrouters)
              elsif route = decode_verb_call(node, source, group_prefixes, [] of String, group_method, [] of String, values, literal_join: literal_join, declarers: declarers, static_methods: static_methods)
                [route]
              elsif handle_method && (route = decode_handle_call(node, source, group_prefixes, handle_method, string_values: values))
                [route]
              else
                [] of Route
              end
            end
            found = decode_string_range(node, string_values, string_calls) { |values| decode.call(values) }
            if found.empty? && !tables.empty?
              found = table_routes(node, source, tables, string_values) { |values| decode.call(values) }
            end
            routes.concat(found)
          end
        end
      end
      dedupe_routes(routes)
    end

    private def find_function_body_node(node : LibTreeSitter::TSNode, source : String, name : String, &block : LibTreeSitter::TSNode ->)
      if {"function_declaration", "method_declaration"}.includes?(Noir::TreeSitter.node_type(node))
        if (nn = Noir::TreeSitter.field(node, "name")) && Noir::TreeSitter.node_text(nn, source) == name
          if body = Noir::TreeSitter.field(node, "body")
            yield body
            return
          end
        end
      end
      Noir::TreeSitter.each_named_child(node) { |c| find_function_body_node(c, source, name, &block) }
    end

    # Collects Beego controller types and the HTTP-verb-named methods they
    # implement, keyed by the (package-unqualified) type name. Used to
    # resolve mapping-less `web.Router("/path", &Ctrl{})` registrations
    # into the concrete set of methods the controller serves. Built once
    # per package directory by the Beego analyzer (controllers and their
    # router registrations usually share a package).
    #
    # Only HTTP-verb method names are recorded — a `MainController` that
    # defines `Get`, `Health`, `Update` contributes `{"MainController" =>
    # ["Get"]}`, because Beego's default mapping only routes verb-named
    # methods; `Health`/`Update` are reachable solely via an explicit
    # `"get:Health"` mapping string.
    def extract_controller_methods(source : String) : Hash(String, Array(String))
      result = Hash(String, Array(String)).new
      Noir::TreeSitter.parse_go(source) do |root|
        Noir::TreeSitter.walk(root) do |node|
          next unless Noir::TreeSitter.node_type(node) == "method_declaration"
          receiver = Noir::TreeSitter.field(node, "receiver")
          name_node = Noir::TreeSitter.field(node, "name")
          next unless receiver && name_node
          method_name = Noir::TreeSitter.node_text(name_node, source)
          next unless BEEGO_CONTROLLER_HTTP_METHODS.has_key?(method_name)
          type_name = receiver_type_name(receiver, source)
          next unless type_name
          list = (result[type_name] ||= [] of String)
          list << method_name unless list.includes?(method_name)
        end
      end
      result
    end

    # Framework constructors that mint a *root* router/engine — the
    # receiver they're assigned to carries no path prefix. A name bound
    # to one of these is the application root, never a sub-group.
    ENGINE_CONSTRUCTORS = Set{"New", "Default", "NewRouter"}

    # Engine/root type names (final identifier of the parameter type,
    # pointer stripped). A parameter of one of these types is the root
    # router handed in by the caller — `gin.Engine`, `echo.Echo`,
    # `fiber.App`, `chi.Mux`/`mux.Router` (the last shares `Router` with
    # group types, so it's intentionally omitted to avoid excluding
    # genuine group params).
    ENGINE_PARAM_TYPES = Set{"Engine", "Echo", "App", "Mux"}

    # Collects names that denote a *root* engine/router rather than a
    # path-bearing group:
    #
    #   r := gin.New()            / r := gin.Default()
    #   r := chi.NewRouter()      / e := echo.New()
    #   func setup(r *gin.Engine) / func setup(e *echo.Echo)
    #
    # The cross-file group pre-pass excludes these so a same-named local
    # group in a sibling file (e.g. `r := v1.Group("/sysjob")`) can't
    # leak a prefix onto the root and contaminate every route in the
    # package. Each file still resolves its own `r` locally during route
    # extraction; this only governs what crosses file boundaries.
    def extract_engine_names(source : String) : Set(String)
      names = Set(String).new
      Noir::TreeSitter.parse_go(source) do |root|
        Noir::TreeSitter.walk(root) do |node|
          case Noir::TreeSitter.node_type(node)
          when "short_var_declaration", "assignment_statement", "var_spec"
            collect_engine_assignment(node, source, names)
          when "parameter_declaration"
            collect_engine_param(node, source, names)
          end
        end
      end
      names
    end

    # Single-parse combination of `extract_engine_names` +
    # `extract_groups` (with an empty external map). The Go engine's
    # group pre-pass needs BOTH per file — the root-engine names to
    # exclude from cross-file propagation and the file's own group
    # declarations — so folding them into one tree-sitter parse halves
    # the pre-pass parse count. Also return syntactic group candidates so
    # the engine can keep route-only files out of its cross-file fixpoint.
    def extract_engine_names_and_groups(source : String,
                                        group_method : String = "Group",
                                        group_aliases : Array(String) = [] of String,
                                        string_seed : Hash(String, String)? = nil,
                                        track_group_candidates : Bool = true) : Tuple(Set(String), Hash(String, String), Set(String)?)
      names = Set(String).new
      group_prefixes = Hash(String, String).new
      group_candidates = Set(String).new if track_group_candidates
      Noir::TreeSitter.parse_go(source) do |root|
        string_values = collect_string_values(root, source, string_seed)
        Noir::TreeSitter.walk(root) do |node|
          case Noir::TreeSitter.node_type(node)
          when "short_var_declaration", "assignment_statement", "var_spec"
            collect_engine_assignment(node, source, names)
            collect_group(node, source, group_prefixes, group_method, group_aliases, string_values, group_candidates: group_candidates)
          when "parameter_declaration"
            collect_engine_param(node, source, names)
          end
        end
        unexported_self_regroups(self_regroups(root, source, group_method)).each { |name| group_prefixes.delete(name) }
      end
      {names, group_prefixes, group_candidates}
    end

    # `<name> := <pkg>.New()` / `.Default()` / `.NewRouter()` → root name.
    private def collect_engine_assignment(node : LibTreeSitter::TSNode,
                                          source : String,
                                          names : Set(String))
      left = Noir::TreeSitter.field(node, "left")
      right = Noir::TreeSitter.field(node, "right")
      if Noir::TreeSitter.node_type(node) == "var_spec"
        left = Noir::TreeSitter.field(node, "name")
        right = Noir::TreeSitter.field(node, "value")
      end
      return unless left && right

      name_node = identifier_or_first_child(left)
      rhs_node = Noir::TreeSitter.first_named_child(right)
      return unless name_node && rhs_node
      return unless Noir::TreeSitter.node_type(name_node) == "identifier"
      return unless Noir::TreeSitter.node_type(rhs_node) == "call_expression"

      function = Noir::TreeSitter.field(rhs_node, "function")
      return unless function
      return unless Noir::TreeSitter.node_type(function) == "selector_expression"
      field = Noir::TreeSitter.field(function, "field")
      return unless field
      return unless ENGINE_CONSTRUCTORS.includes?(Noir::TreeSitter.node_text(field, source))

      names << Noir::TreeSitter.node_text(name_node, source)
    end

    # `func f(<name> *gin.Engine)` / `(<name> *echo.Echo)` → root name.
    private def collect_engine_param(node : LibTreeSitter::TSNode,
                                     source : String,
                                     names : Set(String))
      name_node = Noir::TreeSitter.field(node, "name")
      type_node = Noir::TreeSitter.field(node, "type")
      return unless name_node && type_node
      return unless Noir::TreeSitter.node_type(name_node) == "identifier"

      type_text = Noir::TreeSitter.node_text(type_node, source)
      # Strip pointer / package qualifier: `*gin.Engine` -> `Engine`.
      final = type_text.lchop('*').split('.').last
      return unless ENGINE_PARAM_TYPES.includes?(final)

      names << Noir::TreeSitter.node_text(name_node, source)
    end

    # Chi-style extractor: walks the AST with a prefix stack so
    # `r.Route("/api", func(r chi.Router) { r.Get("/users", h) })`
    # resolves to `/api/users`. Handles arbitrarily-nested `.Route` blocks
    # plus `.Group(func(r){ body })` (middleware group, no prefix change)
    # and `r.With(mw).Get(...)` middleware chains (the verb receiver is
    # any chain of `.With(...)` calls that bottoms out at an identifier).
    #
    # `skip_functions` lets callers exclude function declarations whose
    # body is analysed separately — e.g. chi.cr's `analyze_router_function`
    # picks up `adminRouter()` under a `Mount("/admin", adminRouter())`,
    # so re-emitting the same routes from the free-floating function body
    # would duplicate them.
    # Config for the scope-aware walker. Chi and gf share the same
    # structural recognizer with different method names / extras.
    struct ScopedConfig
      getter prefix_method : String
      getter middleware_method : String?
      getter? chain_prefix : Bool
      getter bind_methods : Array(String)
      getter bind_method_verb : String
      getter? net_http_methods : Bool
      # gf's `group.Bind(ctrl)`: reported as a `BIND` pseudo-route whose
      # path is the active group prefix (see `extract_gf_bind_sites`).
      getter controller_bind_method : String?
      # chi's `r.Mount("/admin", adminRouter())`: reported the same way, so
      # the caller knows the prefix the mount sits under (see
      # `extract_chi_mount_scopes`).
      getter mount_method : String?

      def initialize(@prefix_method = "Route",
                     @middleware_method = "Group",
                     @chain_prefix = false,
                     @bind_methods = [] of String,
                     @bind_method_verb = "ALL",
                     @net_http_methods = false,
                     @controller_bind_method = nil,
                     @mount_method = nil)
      end
    end

    # Collects `<name> := "literal"` / `const <name> = "literal"` string
    # bindings from `source`, keyed by name. Real chi/mux apps routinely
    # declare route paths as package constants
    # (`const tokenPath = "/api/v2/token"`) and register them with
    # `r.Get(tokenPath, h)`; the analyzer merges these per-package so the
    # scoped walker can resolve a constant/variable path argument to its
    # literal value. Conflicting redefinitions are dropped by
    # `collect_string_values`.
    # `top_level_only` keeps package-level `const`/`var` specs only, for a
    # map read with `LEXICAL_BINDINGS`.
    def extract_string_values(source : String, top_level_only : Bool = false) : Hash(String, String)
      result = Hash(String, String).new
      Noir::TreeSitter.parse_go(source) do |root|
        result = collect_string_values(root, source, top_level_only: top_level_only)
      end
      result
    end

    # A zero-argument string method can supply route segments when a caller
    # has resolved its concrete receiver type. Read only a method with one
    # direct return and a string result; ambiguous implementations stay
    # unresolved.
    private def collect_package_string_constants(root : LibTreeSitter::TSNode, source : String) : Hash(String, String)
      values = Hash(String, String).new
      specs = [] of LibTreeSitter::TSNode
      Noir::TreeSitter.each_named_child(root) do |declaration|
        next unless Noir::TreeSitter.node_type(declaration) == "const_declaration"
        Noir::TreeSitter.each_named_child(declaration) do |spec|
          specs << spec if Noir::TreeSitter.node_type(spec) == "const_spec"
        end
      end

      ambiguous = Set(String).new
      loop do
        changed = false
        specs.each do |spec|
          assignment = string_assignment(spec, source, values) || next
          name, value, _ = assignment
          next if ambiguous.includes?(name)
          if old_value = values[name]?
            next if old_value == value
            values.delete(name)
            ambiguous << name
          else
            values[name] = value
          end
          changed = true
        end
        break unless changed
      end
      values
    end

    def extract_string_method_constant(source : String, receiver_type : String, method_name : String) : String?
      return unless source.includes?(receiver_type) && source.includes?(method_name)
      candidates = Set(String).new
      Noir::TreeSitter.parse_go(source) do |root|
        values = collect_package_string_constants(root, source)
        Noir::TreeSitter.walk(root) do |method|
          next unless Noir::TreeSitter.node_type(method) == "method_declaration"
          next unless Noir::TreeSitter.field(method, "name").try { |n| Noir::TreeSitter.node_text(n, source) } == method_name
          receiver = Noir::TreeSitter.field(method, "receiver") || next
          receiver_params = [] of LibTreeSitter::TSNode
          Noir::TreeSitter.each_named_child(receiver) do |param|
            receiver_params << param if Noir::TreeSitter.node_type(param) == "parameter_declaration"
          end
          next unless receiver_params.size == 1
          type = Noir::TreeSitter.field(receiver_params.first, "type").try { |n| Noir::TreeSitter.node_text(n, source) } || next
          type = type.strip.lchop("*").strip.split('.').last
          next unless type == receiver_type.split('.').last
          next unless Noir::TreeSitter.field(method, "result").try { |n| Noir::TreeSitter.node_text(n, source).strip } == "string"
          params = Noir::TreeSitter.field(method, "parameters") || next
          has_params = false
          Noir::TreeSitter.each_named_child(params) { |_| has_params = true }
          next if has_params
          body = Noir::TreeSitter.field(method, "body") || next
          statements = [] of LibTreeSitter::TSNode
          Noir::TreeSitter.each_named_child(body) do |statement|
            statements << statement unless Noir::TreeSitter.node_type(statement) == "comment"
          end
          next unless statements.size == 1 && Noir::TreeSitter.node_type(statements.first) == "return_statement"
          expression = Noir::TreeSitter.first_named_arg(statements.first) || next
          expression = Noir::TreeSitter.first_named_arg(expression) || next if Noir::TreeSitter.node_type(expression) == "expression_list"
          if value = string_expr_text(expression, source, values)
            candidates << value
          end
        end
      end
      candidates.first? if candidates.size == 1
    end

    # For `ms.Name()` in a router builder, identify the local factory field
    # that supplied `ms` (for example `mw.MigrationStruct()`). This keeps a
    # resolved method value tied to the right factory when several interfaces
    # are present in the same builder.
    def router_builder_name_factory_fields(source : String, builders : Set(String)) : Hash(String, Set(String))
      result = Hash(String, Set(String)).new
      return result if builders.empty? || !source.includes?(".Name(")
      Noir::TreeSitter.parse_go(source) do |root|
        Noir::TreeSitter.walk(root) do |declaration|
          next unless {"function_declaration", "method_declaration"}.includes?(Noir::TreeSitter.node_type(declaration))
          name = Noir::TreeSitter.field(declaration, "name").try { |n| Noir::TreeSitter.node_text(n, source) } || next
          next unless builders.includes?(name)
          body = Noir::TreeSitter.field(declaration, "body") || next
          name_calls = 0
          fields = Set(String).new
          Noir::TreeSitter.walk(body) do |call|
            next unless Noir::TreeSitter.node_type(call) == "call_expression"
            function = Noir::TreeSitter.field(call, "function") || next
            next unless Noir::TreeSitter.node_type(function) == "selector_expression"
            next unless Noir::TreeSitter.field(function, "field").try { |f| Noir::TreeSitter.node_text(f, source) } == "Name"
            arguments = Noir::TreeSitter.field(call, "arguments") || next
            has_arguments = false
            Noir::TreeSitter.each_named_arg(arguments) { |_| has_arguments = true }
            next if has_arguments
            name_calls += 1
            receiver = Noir::TreeSitter.field(function, "operand").try { |n| Noir::TreeSitter.node_text(n, source) } || next
            next unless receiver.matches?(Noir::GoBinding::IDENT)
            value = Noir::GoBinding.local(receiver, call, source).try(&.value) || next
            next unless Noir::TreeSitter.node_type(value) == "call_expression"
            factory = Noir::TreeSitter.field(value, "function") || next
            next unless Noir::TreeSitter.node_type(factory) == "selector_expression"
            field = Noir::TreeSitter.field(factory, "field").try { |f| Noir::TreeSitter.node_text(f, source) } || next
            fields << field
          end
          # The current route seed is keyed by method name, so it is only
          # precise when this builder has one zero-argument Name() call.
          result[name] = fields if name_calls == 1 && fields.size == 1
        end
      end
      result
    end

    # Gf-style: `.Group("/api", func(){...})` pushes prefix, inline
    # `s.Group("/multi").GET(...)` chain accumulates prefix onto the
    # next verb call, and `.BindHandler("/x", h)` registers a catch-all
    # route. Chi's default middleware `.Group(closure)` also works here
    # since the middleware arg-shape classifier is arg-based.
    # --- Static-file route extraction ------------------------------------

    # One element of a route table: its row, and per `v.Field` of the loop
    # variable `v` the value it reads (`values`: a path, or a method as its
    # verb) and the field's text as written (`texts`, for the handler).
    record TableElement, row : Int32, offset : Int32, values : Hash(String, String), texts : Hash(String, String)

    # `for _, v := range routes { r.GET(v.Pattern, v.Handler) }` over a
    # literal table: OpenAPI Generator's go-gin-server and go-server, and
    # hand-written `[]struct{method, path string; h http.HandlerFunc}{...}`.
    record TableLoop, start_byte : UInt32, end_byte : UInt32, var : String, elements : Array(TableElement)

    # Read bounded same-file list literals from locals, package `var` declarations, or a function's
    # single `return`. Maps, `append`, and cross-file tables are unsupported.
    MAX_TABLE_ELEMENTS = 500

    # Direct calls in a range over []string, keyed by call-site byte offset.
    # Their source location and handler belong to the call, not the literal.
    alias StringRangeCalls = Hash(UInt32, Tuple(String, Array(String)))

    private def decode_string_range(call, values, bindings, & : Hash(String, String) -> Array(Route)) : Array(Route)
      binding = bindings[LibTreeSitter.ts_node_start_byte(call)]?
      return yield values unless binding
      name, paths = binding
      paths.flat_map { |path| yield values.merge({name => path, RANGE_BOUND + name => ""}) }
    end

    private def collect_string_range(body, literal, var, source, string_values, calls)
      paths = [] of String
      items = Noir::TreeSitter.field(literal, "body") || return
      Noir::TreeSitter.each_named_child(items) do |item|
        break if paths.size >= MAX_TABLE_ELEMENTS
        value = Noir::TreeSitter.first_named_child(item) || next
        string_expr_text(value, source, string_values).try { |path| paths << path }
      end
      return if paths.empty?
      Noir::TreeSitter.each_named_arg(body) do |stmt|
        break unless Noir::TreeSitter.node_type(stmt) == "expression_statement"
        call = Noir::TreeSitter.first_named_child(stmt) || break
        break unless Noir::TreeSitter.node_type(call) == "call_expression"
        args = Noir::TreeSitter.field(call, "arguments") || next
        Noir::TreeSitter.each_named_arg(args) do |arg|
          if Noir::TreeSitter.node_type(arg) == "identifier" && Noir::TreeSitter.node_text(arg, source) == var
            calls[LibTreeSitter.ts_node_start_byte(call)] = {var, paths}
            break
          end
        end
      end
    end

    # The loops of `root` over a literal route table, in source order.
    private def collect_table_loops(root : LibTreeSitter::TSNode, source : String,
                                    string_values : Hash(String, String), string_calls : StringRangeCalls? = nil) : Array(TableLoop)
      loops = [] of TableLoop
      return loops unless source.includes?("range")
      Noir::TreeSitter.walk(root) do |node|
        next unless Noir::TreeSitter.node_type(node) == "for_statement"
        if table = table_loop(node, root, source, string_values, string_calls)
          loops << table
        end
      end
      loops
    end

    # The routes `decode` reads off `call` once per element of the table the
    # loop around it ranges over, each with that element's values; empty when
    # `call` is in no such loop or reads no field of its variable. Inside
    # `switch v.Method { case http.MethodGet: ... }` only the elements of that
    # case count.
    private def table_routes(call : LibTreeSitter::TSNode, source : String, tables : Array(TableLoop),
                             string_values : Hash(String, String), & : Hash(String, String) -> Array(Route)) : Array(Route)
      routes = [] of Route
      start = LibTreeSitter.ts_node_start_byte(call)
      table = tables.reverse_each.find { |t| t.start_byte <= start < t.end_byte } || return routes
      text = Noir::TreeSitter.node_text(call, source)
      return routes unless text.includes?("#{table.var}.")
      cases = table_case_values(call, source, table)
      table.elements.each do |element|
        if cases
          field, wanted = cases
          next unless (value = element.values[field]?) && wanted.includes?(value)
        end
        # A method the call hands over as an argument (`.Methods(v.Method)`)
        # is the element's verb.
        verb = element.values.find { |key, field_value| ALLOWED_HTTP_METHODS.includes?(field_value) && text.matches?(/[(,]\s*#{Regex.escape(key)}\s*[,)]/) }.try(&.[1])
        yield(string_values.merge(element.values)).each { |route| routes << route.for_table_element(element, verb) }
      end
      routes
    end

    # `{"v.F", case values}` when `call` sits in a case of `switch v.F`
    # within `table`'s loop; nil otherwise. A default case matches nothing.
    private def table_case_values(call : LibTreeSitter::TSNode, source : String, table : TableLoop) : Tuple(String, Set(String))?
      node = Noir::TreeSitter.parent(call)
      depth = 0
      while node && depth < Noir::TreeSitter::MAX_AST_DEPTH && LibTreeSitter.ts_node_start_byte(node) > table.start_byte
        kind = Noir::TreeSitter.node_type(node)
        if kind == "expression_case" || kind == "default_case"
          switch = Noir::TreeSitter.parent(node)
          tag = switch.try { |sw| Noir::TreeSitter.field(sw, "value") }
          if tag && (tag_text = Noir::TreeSitter.node_text(tag, source)).starts_with?("#{table.var}.")
            wanted = Set(String).new
            if kind == "expression_case" && (list = Noir::TreeSitter.field(node, "value"))
              Noir::TreeSitter.each_named_child(list) do |value|
                decoded = table_value(value, source, Hash(String, String).new)
                wanted << decoded if decoded
              end
            end
            return {tag_text, wanted}
          end
        end
        node = Noir::TreeSitter.parent(node)
        depth += 1
      end
    end

    # The loop `for_node` as a `TableLoop`, when it ranges with a value
    # variable over a literal table whose elements set at least one field
    # the loop body reads.
    private def table_loop(for_node : LibTreeSitter::TSNode, root : LibTreeSitter::TSNode, source : String,
                           string_values : Hash(String, String), string_calls : StringRangeCalls? = nil) : TableLoop?
      clause = nil
      Noir::TreeSitter.each_named_child(for_node) { |child| clause = child if Noir::TreeSitter.node_type(child) == "range_clause" }
      clause = clause || return
      left = Noir::TreeSitter.field(clause, "left") || return
      right = Noir::TreeSitter.field(clause, "right") || return
      names = [] of String
      Noir::TreeSitter.each_named_child(left) { |id| names << Noir::TreeSitter.node_text(id, source) if Noir::TreeSitter.node_type(id) == "identifier" }
      return unless names.size == 2
      var = names[1]
      body = Noir::TreeSitter.field(for_node, "body") || return
      body_text = Noir::TreeSitter.node_text(body, source)
      return unless string_calls ? body_text.includes?(var) : body_text.includes?("#{var}.")
      literal = table_literal(right, for_node, root, source) || return
      type = Noir::TreeSitter.field(literal, "type") || return
      if Noir::TreeSitter.node_text(type, source) == "[]string"
        collect_string_range(body, literal, var, source, string_values, string_calls) if string_calls
        return
      end
      return unless body_text.includes?("#{var}.")
      fields = table_fields(type, root, source) || return
      elements = [] of TableElement
      Noir::TreeSitter.field(literal, "body").try do |items|
        Noir::TreeSitter.each_named_child(items) do |item|
          break if elements.size >= MAX_TABLE_ELEMENTS
          next unless Noir::TreeSitter.node_type(item) == "literal_element"
          value = Noir::TreeSitter.first_named_child(item) || next
          value = Noir::TreeSitter.first_named_child(value) || next if Noir::TreeSitter.node_type(value) == "unary_expression"
          value = Noir::TreeSitter.field(value, "body") || next if Noir::TreeSitter.node_type(value) == "composite_literal"
          next unless Noir::TreeSitter.node_type(value) == "literal_value"
          if element = table_element(value, fields, var, source, string_values)
            elements << element
          end
        end
      end
      return if elements.empty?
      TableLoop.new(LibTreeSitter.ts_node_start_byte(for_node), LibTreeSitter.ts_node_end_byte(for_node), var, elements)
    end

    # The composite literal `range` expression `right` names: a `name :=`
    # in the loop's function or a package `var name =`, bound once, or the
    # sole `return` of the function a call names (`getRoutes(h)`).
    private def table_literal(right : LibTreeSitter::TSNode, for_node : LibTreeSitter::TSNode,
                              root : LibTreeSitter::TSNode, source : String) : LibTreeSitter::TSNode?
      case Noir::TreeSitter.node_type(right)
      when "composite_literal"
        right
      when "identifier"
        name = Noir::TreeSitter.node_text(right, source)
        found = [] of LibTreeSitter::TSNode
        scopes = [root]
        if function = enclosing_declaration(for_node)
          scopes.unshift(function)
        end
        scopes.each do |scope|
          Noir::TreeSitter.walk(scope) do |node|
            kind = Noir::TreeSitter.node_type(node)
            next unless kind == "short_var_declaration" || kind == "var_spec"
            target = Noir::TreeSitter.field(node, kind == "var_spec" ? "name" : "left")
            value = Noir::TreeSitter.field(node, kind == "var_spec" ? "value" : "right")
            next unless target && value && Noir::TreeSitter.node_text(target, source) == name
            # Only the function's own bindings, then the package's.
            next if scope == root && enclosing_declaration(node)
            literal = Noir::TreeSitter.first_named_child(value)
            found << literal if literal && Noir::TreeSitter.node_type(literal) == "composite_literal"
          end
          break unless found.empty?
        end
        found.first if found.size == 1
      when "call_expression"
        callee = Noir::TreeSitter.field(right, "function") || return
        callee = Noir::TreeSitter.field(callee, "field") || return if Noir::TreeSitter.node_type(callee) == "selector_expression"
        name = Noir::TreeSitter.node_text(callee, source)
        returned = [] of LibTreeSitter::TSNode
        Noir::TreeSitter.each_named_child(root) do |decl|
          next unless {"function_declaration", "method_declaration"}.includes?(Noir::TreeSitter.node_type(decl))
          next unless Noir::TreeSitter.field(decl, "name").try { |n| Noir::TreeSitter.node_text(n, source) } == name
          Noir::TreeSitter.walk(decl) do |node|
            next unless Noir::TreeSitter.node_type(node) == "return_statement"
            returned << (Noir::TreeSitter.first_named_child(node).try { |list| Noir::TreeSitter.first_named_child(list) } || node)
          end
        end
        literal = returned.first if returned.size == 1
        literal if literal && Noir::TreeSitter.node_type(literal) == "composite_literal"
      end
    end

    # The field names, in declaration order, of the struct a table literal of
    # type `type_node` holds: `[]struct{...}`, `[]Route`, `[]*Route`, or a
    # `type Routes []Route` declared in the file. Nil for anything else, a
    # struct with an embedded field included.
    private def table_fields(type_node : LibTreeSitter::TSNode?, root : LibTreeSitter::TSNode, source : String, depth : Int32 = 0) : Array(String)?
      return unless type_node && depth < 6
      case Noir::TreeSitter.node_type(type_node)
      when "slice_type", "array_type", "implicit_length_array_type", "pointer_type"
        element = Noir::TreeSitter.field(type_node, "element") || Noir::TreeSitter.first_named_child(type_node)
        table_fields(element, root, source, depth + (Noir::TreeSitter.node_type(type_node) == "pointer_type" ? 0 : 1))
      when "struct_type"
        names = [] of String
        embedded = false
        Noir::TreeSitter.walk(type_node) do |node|
          next unless Noir::TreeSitter.node_type(node) == "field_declaration"
          before = names.size
          Noir::TreeSitter.each_named_child(node) do |child|
            names << Noir::TreeSitter.node_text(child, source) if Noir::TreeSitter.node_type(child) == "field_identifier"
          end
          embedded ||= names.size == before
        end
        names unless embedded
      when "type_identifier"
        name = Noir::TreeSitter.node_text(type_node, source)
        declared = nil
        Noir::TreeSitter.walk(root) do |node|
          next unless Noir::TreeSitter.node_type(node) == "type_spec"
          next unless Noir::TreeSitter.field(node, "name").try { |n| Noir::TreeSitter.node_text(n, source) } == name
          declared = Noir::TreeSitter.field(node, "type")
        end
        table_fields(declared, root, source, depth + 1)
      end
    end

    # One table element (`{http.MethodGet, "/users", listUsers}`, or keyed)
    # read against `fields`; nil when it sets no readable value.
    private def table_element(value : LibTreeSitter::TSNode, fields : Array(String), var : String, source : String,
                              string_values : Hash(String, String)) : TableElement?
      values = Hash(String, String).new
      texts = Hash(String, String).new
      position = 0
      Noir::TreeSitter.each_named_child(value) do |child|
        field = nil
        expr = nil
        case Noir::TreeSitter.node_type(child)
        when "literal_element"
          field = fields[position]?
          expr = Noir::TreeSitter.first_named_child(child)
          position += 1
        when "keyed_element"
          parts = [] of LibTreeSitter::TSNode
          Noir::TreeSitter.each_named_child(child) do |part|
            parts << (Noir::TreeSitter.node_type(part) == "literal_element" ? Noir::TreeSitter.first_named_child(part) || part : part)
          end
          next unless parts.size == 2
          field = Noir::TreeSitter.node_text(parts[0], source)
          expr = parts[1]
        end
        next unless field && expr
        key = "#{var}.#{field}"
        texts[key] = Noir::TreeSitter.node_text(expr, source)
        if decoded = table_value(expr, source, string_values)
          values[key] = decoded
        end
      end
      TableElement.new(Noir::TreeSitter.node_start_row(value), LibTreeSitter.ts_node_end_byte(value).to_i, values, texts) unless values.empty?
    end

    # A table value as a route reads it: a string (path or method), an
    # `http.MethodGet`-style constant, or `strings.ToUpper("Post")`.
    private def table_value(expr : LibTreeSitter::TSNode, source : String, string_values : Hash(String, String)) : String?
      if text = string_expr_text(expr, source, string_values)
        return text
      end
      case Noir::TreeSitter.node_type(expr)
      when "selector_expression"
        verb = decode_method_token(expr, source)
        verb if ALLOWED_HTTP_METHODS.includes?(verb)
      when "call_expression"
        return unless Noir::TreeSitter.field(expr, "function").try { |fn| Noir::TreeSitter.node_text(fn, source) } == "strings.ToUpper"
        arg = Noir::TreeSitter.field(expr, "arguments").try { |args| Noir::TreeSitter.first_named_arg(args) } || return
        string_expr_text(arg, source, string_values).try(&.upcase)
      end
    end

    private def extract_scoped_routes(source : String,
                                      config : ScopedConfig,
                                      skip_functions : Set(String) = Set(String).new,
                                      external_string_values : Hash(String, String) = Hash(String, String).new,
                                      file : String = "",
                                      external : Proc(String, String, String, Tuple(String, String)?)? = nil) : Array(Route)
      routes = [] of Route
      local_groups = Hash(String, String).new
      Noir::TreeSitter.parse_go(source) do |root|
        # Same-file string constants/vars win over package-level ones;
        # both feed the scoped walker so a `r.Get(tokenPath, h)` whose
        # path is a constant resolves to its literal value.
        string_values = external_string_values.dup
        collect_string_values(root, source, top_level_only: string_values.has_key?(LEXICAL_BINDINGS)).each { |k, v| string_values[k] = v }
        helpers = collect_route_helpers(root, source, config.prefix_method)
        helpers.file = file
        helpers.external = external
        walk_chi(root, source, [] of String, local_groups, routes, skip_functions, config, string_values, helpers)
      end
      routes
    end

    # When the RHS is `<ident>.<prefix_method>("/path")` on a receiver
    # tracked in `local_groups`, add the new binding.
    private def bind_local_group(decl : LibTreeSitter::TSNode,
                                 source : String,
                                 local_groups : Hash(String, String),
                                 config : ScopedConfig,
                                 string_values : Hash(String, String) = Hash(String, String).new)
      left = Noir::TreeSitter.field(decl, "left")
      right = Noir::TreeSitter.field(decl, "right")
      return unless left && right
      var_name_node = Noir::TreeSitter.first_named_child(left)
      rhs_node = Noir::TreeSitter.first_named_child(right)
      return unless var_name_node && rhs_node
      return unless Noir::TreeSitter.node_type(var_name_node) == "identifier"
      return unless Noir::TreeSitter.node_type(rhs_node) == "call_expression"

      function = Noir::TreeSitter.field(rhs_node, "function")
      return unless function
      return unless Noir::TreeSitter.node_type(function) == "selector_expression"
      field = Noir::TreeSitter.field(function, "field")
      operand = Noir::TreeSitter.field(function, "operand")
      return unless field && operand
      return unless Noir::TreeSitter.node_type(operand) == "identifier"
      return unless Noir::TreeSitter.node_text(field, source) == config.prefix_method

      parent_name = Noir::TreeSitter.node_text(operand, source)
      parent_prefix = local_groups[parent_name]?
      return unless parent_prefix

      # Don't shadow when RHS has a closure arg — that's a new scope
      # already handled by the walker.
      return if chi_closure_arg(rhs_node)

      var_name = Noir::TreeSitter.node_text(var_name_node, source)
      # An unread prefix only binds a name with no binding yet (see `collect_group`).
      path = chi_first_string_arg(rhs_node, source, string_values) ||
             (local_groups.has_key?(var_name) ? nil : Noir::TreeSitter.field(rhs_node, "arguments").try { |args| unread_group_prefix(Noir::TreeSitter.first_named_arg(args), source, string_values) })
      return unless path

      local_groups[var_name] = "#{parent_prefix}#{path}"
    end

    private def extract_closure_first_param_name(closure : LibTreeSitter::TSNode, source : String) : String?
      params = Noir::TreeSitter.field(closure, "parameters")
      return unless params
      # `parameter_list` named children are `parameter_declaration`.
      Noir::TreeSitter.each_named_child(params) do |decl|
        next unless Noir::TreeSitter.node_type(decl) == "parameter_declaration"
        # Parameter names are named children of type `identifier`;
        # parameter types are separate fields.
        Noir::TreeSitter.each_named_child(decl) do |child|
          if Noir::TreeSitter.node_type(child) == "identifier"
            return Noir::TreeSitter.node_text(child, source)
          end
        end
      end
      nil
    end

    enum ChiCall
      None
      Route
      Group
      Verb
      Bind
      MethodFunc
      HandleAll
      PathGroup
      MatchPath
      BindController
    end

    private def node_key(node : LibTreeSitter::TSNode) : String
      "#{LibTreeSitter.ts_node_start_byte(node)}:#{LibTreeSitter.ts_node_end_byte(node)}"
    end

    private def mux_route_chain_call?(call : LibTreeSitter::TSNode, source : String) : Bool
      function = Noir::TreeSitter.field(call, "function")
      return false unless function
      return false unless Noir::TreeSitter.node_type(function) == "selector_expression"
      field = Noir::TreeSitter.field(function, "field")
      return false unless field

      case Noir::TreeSitter.node_text(field, source)
      when "Methods", "Queries", "HandleFunc", "Handle", "HandlerFunc", "Handler",
           "Path", "Host", "Schemes", "Headers", "HeadersRegexp", "Name",
           "MatcherFunc", "BuildOnly"
        true
      else
        false
      end
    end

    private def group_assignment_node?(node : LibTreeSitter::TSNode) : Bool
      case Noir::TreeSitter.node_type(node)
      when "short_var_declaration", "assignment_statement", "var_spec"
        true
      else
        false
      end
    end

    private def collect_string_values(root : LibTreeSitter::TSNode, source : String, seed : Hash(String, String)? = nil,
                                      top_level_only : Bool = false) : Hash(String, String)
      values = seed ? seed.dup : Hash(String, String).new
      collect_environment_defaults(root, source, values) if source.includes?("Getenv")
      ambiguous = Set(String).new
      loop do
        changed = false
        Noir::TreeSitter.walk(root) do |node|
          local = top_level_only && !package_level?(node)
          next if local && !values.has_key?(UNREAD_WRAPPERS)
          name_value = string_assignment(node, source, values)
          next unless name_value
          name, value, expr = name_value
          if values.has_key?(UNREAD_WRAPPERS) && !values.has_key?("#{UNREAD_PREFIX}#{name}") && uses_unread_wrapper?(expr, source, values)
            values["#{UNREAD_PREFIX}#{name}"] = ""
            changed = true
          end
          next if local || ambiguous.includes?(name)
          if old_value = values[name]?
            next if old_value == value
            values.delete(name)
            ambiguous.add(name)
          else
            values[name] = value
          end
          changed = true
        end
        break unless changed
      end
      values
    end

    private def string_assignment(node : LibTreeSitter::TSNode,
                                  source : String,
                                  values : Hash(String, String)) : Tuple(String, String, LibTreeSitter::TSNode)?
      case Noir::TreeSitter.node_type(node)
      when "const_spec", "var_spec"
        name = Noir::TreeSitter.field(node, "name")
        value = Noir::TreeSitter.field(node, "value")
        return unless name && value
        return unless Noir::TreeSitter.node_type(name) == "identifier"
        expr = Noir::TreeSitter.first_named_child(value)
        return unless expr
        text = string_expr_text(expr, source, values)
        return unless text
        {Noir::TreeSitter.node_text(name, source), text, expr}
      else
        return unless group_assignment_node?(node)
        left = Noir::TreeSitter.field(node, "left")
        right = Noir::TreeSitter.field(node, "right")
        return unless left && right
        name = Noir::TreeSitter.first_named_child(left)
        expr = Noir::TreeSitter.first_named_child(right)
        return unless name && expr
        return unless Noir::TreeSitter.node_type(name) == "identifier"
        text = string_expr_text(expr, source, values)
        return unless text
        {Noir::TreeSitter.node_text(name, source), text, expr}
      end
    end

    # Record `<name> := <parent>.Group("/prefix")`. Also accepts
    # `<name> = <parent>.Group(...)` (assignment) as a fallback, which
    # some codebases use for package-level groups. Resolves the prefix by
    # stacking onto `<parent>`'s prefix if it's already known.
    private def collect_group(decl : LibTreeSitter::TSNode,
                              source : String,
                              groups : Hash(String, String),
                              group_method : String,
                              group_aliases : Array(String) = [] of String,
                              string_values : Hash(String, String) = Hash(String, String).new,
                              extra_group_methods : Array(String) = [] of String,
                              group_candidates : Set(String)? = nil)
      left = Noir::TreeSitter.field(decl, "left")
      right = Noir::TreeSitter.field(decl, "right")
      if Noir::TreeSitter.node_type(decl) == "var_spec"
        left = Noir::TreeSitter.field(decl, "name")
        right = Noir::TreeSitter.field(decl, "value")
      end
      return unless left && right

      # `expression_list` wraps both sides; the single-variable case has
      # one named child on each side.
      var_name_node = identifier_or_first_child(left)
      rhs_node = Noir::TreeSitter.first_named_child(right)
      return unless var_name_node && rhs_node
      # `api.BaseRoutes.Users = ...Subrouter()` binds a field path the same way.
      return unless var_name = receiver_key(var_name_node, source)
      return unless Noir::TreeSitter.node_type(rhs_node) == "call_expression"

      function = Noir::TreeSitter.field(rhs_node, "function")
      return unless function
      return unless Noir::TreeSitter.node_type(function) == "selector_expression"

      parent_node = Noir::TreeSitter.field(function, "operand")
      field_node = Noir::TreeSitter.field(function, "field")
      return unless parent_node && field_node
      method_name = Noir::TreeSitter.node_text(field_node, source)

      # Peel trailing middleware pass-through calls so
      # `v1 := r.Group("/v1").Use(mw)` is recognised as a group
      # declaration for `v1` — the `.Use(...)` wraps the real
      # `.Group(...)` call without contributing a path segment.
      while PASSTHROUGH_CHAIN_METHODS.includes?(method_name) &&
            Noir::TreeSitter.node_type(parent_node) == "call_expression"
        inner_function = Noir::TreeSitter.field(parent_node, "function")
        break unless inner_function
        break unless Noir::TreeSitter.node_type(inner_function) == "selector_expression"
        inner_parent = Noir::TreeSitter.field(inner_function, "operand")
        inner_field = Noir::TreeSitter.field(inner_function, "field")
        break unless inner_parent && inner_field
        rhs_node = parent_node
        parent_node = inner_parent
        field_node = inner_field
        method_name = Noir::TreeSitter.node_text(field_node, source)
      end

      if group_candidates && (method_name == group_method || group_aliases.includes?(method_name) || extra_group_methods.includes?(method_name))
        group_candidates << var_name
      end

      # Goyave's zero-arg `v1 := api.Group()` is an "alias" declaration —
      # v1 inherits api's prefix without adding its own. We resolve these
      # immediately when the parent prefix is known.
      if group_aliases.includes?(method_name) && Noir::TreeSitter.node_type(parent_node) == "identifier"
        parent_name = Noir::TreeSitter.node_text(parent_node, source)
        if parent_prefix = groups[parent_name]?
          groups[var_name] ||= parent_prefix
          return var_name
        end
        return
      end

      # Kratos binds prefixes with both `srv.Route("/api")` and `r.Group("/v2")`.
      return unless method_name == group_method || extra_group_methods.includes?(method_name)

      # Mux-style `api := r.PathPrefix("/api/").Subrouter()`: the outer
      # call is `.Subrouter()` with no arguments, and the prefix lives on
      # the inner `.PathPrefix("/api/")` call. Peel the chain one step
      # so the rest of this function sees "<parent>.PathPrefix(...)" as
      # the effective group-declaring call. Goyave's `.Subrouter("/api")`
      # takes the prefix as its own argument, which falls through to the
      # default path-extraction branch below.
      # A prefix not read in full is recorded only for a name with no
      # binding yet: one read elsewhere in the file or package keeps the
      # value it had before such prefixes were recorded at all.
      if group_method == "Subrouter" && Noir::TreeSitter.node_type(parent_node) == "call_expression"
        if prefix = subrouter_chain_prefix(parent_node, source, groups, string_values)
          groups[var_name] = prefix
          return var_name
        elsif !groups.has_key?(var_name) && (prefix = subrouter_chain_prefix(parent_node, source, groups, string_values, unread: true))
          groups[var_name] = prefix
          return var_name
        end
        return
      end

      args = Noir::TreeSitter.field(rhs_node, "arguments")
      return unless args

      prefix = nil
      Noir::TreeSitter.each_named_arg(args) do |arg|
        prefix = path_expr_text(arg, source, string_values)
        next unless prefix
        break
      end
      prefix ||= unread_group_prefix(Noir::TreeSitter.first_named_arg(args), source, string_values) unless groups.has_key?(var_name)
      return unless prefix

      # Stack onto parent group's prefix when it's known.
      if (parent_name = receiver_key(parent_node, source)) && (parent_prefix = groups[parent_name]?)
        prefix = group_join(parent_prefix, prefix)
      end

      groups[var_name] = prefix
      var_name
    end

    # The prefix a mux `<chain>.Subrouter()` is scoped to, from the
    # route-builder chain under it (`chain` is the `.Subrouter` operand):
    # matchers (`.Methods("GET")`, `.Host(...)`) may sit on either side of
    # `.PathPrefix(...)`, so `r.PathPrefix("/d").Methods("GET")` and
    # `r.Host("h").PathPrefix("/d")` both scope the subrouter to `/d`.
    # Stacks onto the chain root's own prefix when `groups` knows it.
    # With `unread`, a `.PathPrefix(...)` argument the strict read fails on
    # is kept as an unread prefix (`unread_group_prefix`).
    private def subrouter_chain_prefix(chain : LibTreeSitter::TSNode,
                                       source : String,
                                       groups : Hash(String, String),
                                       string_values : Hash(String, String),
                                       unread : Bool = false) : String?
      segments = [] of String
      current = chain
      while Noir::TreeSitter.node_type(current) == "call_expression"
        inner_function = Noir::TreeSitter.field(current, "function")
        # A plain call (`newRouter()`) is the chain root.
        break unless inner_function && Noir::TreeSitter.node_type(inner_function) == "selector_expression"
        inner_field = Noir::TreeSitter.field(inner_function, "field")
        inner_operand = Noir::TreeSitter.field(inner_function, "operand")
        break unless inner_field && inner_operand
        case Noir::TreeSitter.node_text(inner_field, source)
        when "PathPrefix", "Path"
          inner_args = Noir::TreeSitter.field(current, "arguments")
          return unless inner_args
          segment = nil
          Noir::TreeSitter.each_named_child(inner_args) do |arg|
            segment = path_expr_text(arg, source, string_values)
            break if segment
          end
          segment ||= unread_group_prefix(Noir::TreeSitter.first_named_arg(inner_args), source, string_values) if unread
          return unless segment
          segments.unshift(segment)
        when "Methods", "Host", "Schemes", "Headers", "HeadersRegexp", "Queries", "MatcherFunc", "Name", "NewRoute"
          # Matcher only; no path segment.
        else
          break # chain root, e.g. `mux.NewRouter()`
        end
        current = inner_operand
      end

      parent_prefix = receiver_key(current, source).try { |key| groups[key]? }
      return if segments.empty? && parent_prefix.nil?
      segments.reduce(parent_prefix) { |acc, seg| acc ? group_join(acc, seg) : seg }
    end

    # Decode `<router>.<VERB>("/path", <handler>...)`.
    private def decode_verb_call(call : LibTreeSitter::TSNode,
                                 source : String,
                                 groups : Hash(String, String),
                                 extra_verbs : Array(String) = [] of String,
                                 group_method : String = "Group",
                                 group_aliases : Array(String) = [] of String,
                                 string_values : Hash(String, String) = Hash(String, String).new,
                                 closure_groups : Array(ClosureGroup) = [] of ClosureGroup,
                                 literal_join : Bool = false,
                                 declarers : DeclarerCache = DeclarerCache.new,
                                 router_fields : Set(String) = Set(String).new,
                                 static_methods : Array(String) = [] of String) : Route?
      function = Noir::TreeSitter.field(call, "function")
      return unless function
      return unless Noir::TreeSitter.node_type(function) == "selector_expression"

      operand = Noir::TreeSitter.field(function, "operand")
      field = Noir::TreeSitter.field(function, "field")
      return unless operand && field

      verb = Noir::TreeSitter.node_text(field, source)
      static = static_methods.includes?(verb)
      return unless static || HTTP_VERB_METHODS.includes?(verb) || extra_verbs.includes?(verb)

      router_info = router_operand_info(operand, source, groups, group_method, group_aliases, string_values, router_fields)
      return unless router_info
      router_name, chain_prefix = router_info
      # Reject known non-router operands so call shapes like
      # `gjson.Get(json, path)`, `header.Get("Content-Type")`, or
      # `params.Get("user")` don't surface as endpoints.
      return if non_router_operand?(router_name, groups)
      # A handler's own request value: Fiber's `ctx.Get("Host",
      # constant.SiteDefaultHost)` reads a header with a default, GoFrame's
      # `r.Get("name", "guest")` a request value. The second argument reads
      # as a handler, so the parameter's declared type decides.
      return if Noir::TreeSitter.node_type(operand) == "identifier" && request_context_param?(call, router_name, source, declarers)

      args = Noir::TreeSitter.field(call, "arguments")
      return unless args

      raw_path = nil
      unread = false
      handler_text = ""
      handler_row = nil
      handler_args = [] of String
      arg_index = 0
      Noir::TreeSitter.each_named_arg(args) do |arg|
        if arg_index == 0
          # Only the first positional argument is a route path. A later string may belong
          # to an unrelated call such as `cache.Put(ctx, "key", val)`.
          raw_path = route_path_text(arg, source, string_values)
          raw_path ||= path_with_dynamic_segment(arg, source, string_values) if groups.has_key?(router_name)
          unread = !raw_path.nil? && unread_base?(arg, source, string_values)
        elsif Noir::TreeSitter.node_type(arg) != "interpreted_string_literal" &&
              Noir::TreeSitter.node_type(arg) != "raw_string_literal"
          # First non-string positional arg after the path is treated as
          # the handler — matches Gin/Echo/Fiber calling conventions.
          # An address (`&v`) is an out-parameter, never a handler func:
          # `cache.Get("latest_version_cache", &v)` is a lookup.
          return if handler_text.empty? && address_of?(arg, source)
          handler_text = Noir::TreeSitter.node_text(arg, source) if handler_text.empty?
          handler_row = Noir::TreeSitter.node_start_row(arg)
          collect_handler_arg_texts(arg, source, handler_args)
        end
        arg_index += 1
      end

      return unless raw_path

      # `Query` collides with SQL-client APIs — gocql's `session.Query("SELECT …",
      # id)` and database/sql receivers not listed in NON_ROUTER_OPERANDS pass a
      # string first arg plus bind args that read as a handler. Route paths always
      # start with `/`; SQL text never does.
      return if verb.compare("query", case_insensitive: true) == 0 && !raw_path.starts_with?('/')

      # Filter out non-router method calls that masquerade as verb routes:
      #   * `http.Get("http://...")` — net/http client call. Real route
      #     paths are relative to the router and never carry a scheme.
      #   * `c.Get("clientChan")` — `gin.Context.Get` value lookup. Real
      #     route registrations always pass a handler argument after the
      #     path; the lookup helpers take a single string and nothing
      #     else.
      return if raw_path.includes?("://")
      return if handler_text.empty? && !static

      # A closure-scoped group binding (Iris `PartyFunc("/x",
      # func(p){...})`) takes precedence over the flat group map: the
      # verb's receiver is the closure param, resolved by the innermost
      # enclosing closure body whose param matches.
      base_prefix = closure_prefix_for(closure_groups, LibTreeSitter.ts_node_start_byte(call), router_name) ||
                    groups[router_name]? || ""
      base_prefix = group_join(base_prefix, chain_prefix) unless chain_prefix.empty?
      resolved = if base_prefix.empty?
                   raw_path.empty? ? "/" : raw_path
                 elsif literal_join && !raw_path.empty? && !raw_path.starts_with?('/') && !base_prefix.ends_with?('/')
                   # Echo registers `g.prefix + path` as written: `u.GET("s")`
                   # on the `/api/v1/user` group serves `/api/v1/users`.
                   base_prefix + raw_path
                 else
                   group_join(base_prefix, raw_path)
                 end

      # Fiber's `app.All(...)` is the same "match any method" intent
      # as Gin's `r.Any(...)` and Echo's `e.Any(...)`. Normalize so
      # output is consistent across frameworks and the optimizer's
      # `allowed_methods` filter (which knows `ANY` but not `ALL`)
      # doesn't quietly demote it to GET.
      normalized_verb = verb.upcase == "ALL" ? "ANY" : verb.upcase

      route = Route.new(
        router_name,
        normalized_verb,
        resolved,
        raw_path,
        handler_text,
        Noir::TreeSitter.node_start_row(call),
        offset: LibTreeSitter.ts_node_end_byte(call).to_i,
        handler_args: handler_args,
        prefix_unresolved: unread,
      )
      route.handler_row = handler_row
      route
    end

    # The type of a handler's request value: `*fiber.Ctx`, `*gin.Context`,
    # `echo.Context`, `*app.RequestContext`, `*fasthttp.RequestCtx`,
    # `*ghttp.Request`. No router type is named like one.
    REQUEST_CONTEXT_TYPE = /(?:\A|[.*\s])(?:Ctx|Context|RequestCtx|RequestContext|Request)\z/

    # Whether `name` is a parameter of the innermost function around `call`
    # that declares it, typed as a request value, and not redeclared on the
    # way down to the call (`c := gin.New()` in a block or closure under
    # `func h(c *gin.Context)`).
    private def request_context_param?(call : LibTreeSitter::TSNode, name : String, source : String, declarers : DeclarerCache) : Bool
      node = Noir::TreeSitter.parent(call)
      depth = 0
      while node && depth < Noir::TreeSitter::MAX_AST_DEPTH
        if {"function_declaration", "method_declaration", "func_literal"}.includes?(Noir::TreeSitter.node_type(node)) &&
           (params = Noir::TreeSitter.field(node, "parameters"))
          Noir::TreeSitter.each_named_child(params) do |decl|
            next unless Noir::TreeSitter.node_type(decl) == "parameter_declaration"
            type = Noir::TreeSitter.field(decl, "type") || next
            declared = false
            Noir::TreeSitter.each_named_child(decl) do |child|
              declared ||= Noir::TreeSitter.node_type(child) == "identifier" && Noir::TreeSitter.node_text(child, source) == name
            end
            next unless declared
            return false unless Noir::TreeSitter.node_text(type, source).strip.matches?(REQUEST_CONTEXT_TYPE)
            # Walk only a function whose text declares the name somewhere.
            redeclares = declarers.put_if_absent({LibTreeSitter.ts_node_start_byte(node), name}) do
              Noir::TreeSitter.node_text(node, source).matches?(/\b#{Regex.escape(name)}\b\s*(?:,|:=)|\bvar\s+(?:#{Regex.escape(name)}\b|\()/)
            end
            return !(redeclares && shadowed?(call, node, name, source))
          end
        end
        node = Noir::TreeSitter.parent(node)
        depth += 1
      end
      false
    end

    # Function start byte and name -> whether the function's text declares
    # the name anywhere (`name :=`, `name, err :=`, `var name`).
    alias DeclarerCache = Hash({UInt32, String}, Bool)

    # Whether a statement between `function` and `call` declares `name`
    # before the call. Repeated lookups can be quadratic because each call scans preceding
    # statements in its enclosing blocks.
    private def shadowed?(call : LibTreeSitter::TSNode, function : LibTreeSitter::TSNode, name : String, source : String) : Bool
      prev = call
      node = Noir::TreeSitter.parent(call)
      while node && LibTreeSitter.ts_node_start_byte(node) > LibTreeSitter.ts_node_start_byte(function)
        # `switch name := v.(type) { case ...: }`
        if Noir::TreeSitter.node_type(node) == "type_switch_statement" && (alias_list = Noir::TreeSitter.field(node, "alias"))
          return true if identifier_in?(alias_list, name, source)
        end
        before = LibTreeSitter.ts_node_start_byte(prev)
        Noir::TreeSitter.each_named_child(node) do |child|
          break if LibTreeSitter.ts_node_start_byte(child) >= before
          return true if declares?(child, name, source)
        end
        prev = node
        node = Noir::TreeSitter.parent(node)
      end
      false
    end

    # Whether the statement `node` declares `name`: `name := ...`,
    # `var name = ...`, `for _, name := range ...`, `case name := <-ch:`.
    private def declares?(node : LibTreeSitter::TSNode, name : String, source : String) : Bool
      case Noir::TreeSitter.node_type(node)
      when "short_var_declaration", "range_clause", "receive_statement"
        left = Noir::TreeSitter.field(node, "left") || return false
        return identifier_in?(left, name, source)
      when "var_declaration", "var_spec_list"
        Noir::TreeSitter.each_named_child(node) do |spec|
          return true if Noir::TreeSitter.node_type(spec) == "var_spec_list" && declares?(spec, name, source)
          next unless Noir::TreeSitter.node_type(spec) == "var_spec"
          return true if identifier_in?(spec, name, source)
        end
      end
      false
    end

    # Whether a direct child of `list` is the identifier `name`.
    private def identifier_in?(list : LibTreeSitter::TSNode, name : String, source : String) : Bool
      Noir::TreeSitter.each_named_child(list) do |id|
        return true if Noir::TreeSitter.node_type(id) == "identifier" && Noir::TreeSitter.node_text(id, source) == name
      end
      false
    end

    private def router_operand_info(operand : LibTreeSitter::TSNode,
                                    source : String,
                                    groups : Hash(String, String),
                                    group_method : String,
                                    group_aliases : Array(String),
                                    string_values : Hash(String, String),
                                    router_fields : Set(String)) : Tuple(String, String)?
      case Noir::TreeSitter.node_type(operand)
      when "identifier"
        {Noir::TreeSitter.node_text(operand, source), ""}
      when "selector_expression"
        # A router held in a struct field: one named `Router` (PocketBase's
        # `se.Router.GET(...)` inside `OnServe().BindFunc`), or one the
        # package declares with a router type (`router *gin.Engine`, in
        # `router_fields`). Any other field stays out, so
        # `c.Request.Get(...)` and `s.client.Get(url)` are not routes.
        field = Noir::TreeSitter.field(operand, "field")
        name = field.try { |f| Noir::TreeSitter.node_text(f, source) }
        if name && (name == "Router" || router_fields.includes?(name))
          {Noir::TreeSitter.node_text(operand, source), ""}
        end
      when "call_expression"
        accessor_call_info(operand, source, router_fields) ||
          group_chain_operand_info(operand, source, groups, group_method, group_aliases, string_values, router_fields)
      end
    end

    # A zero-argument call of a function the package can reach that is
    # declared to return a router (`router.V1()`, `V1()`, `s.V1()`), as the
    # `router_fields` key it matched (`router.V1()`, `V1()`, `.V1()`): the
    # key is the route's router name, so its prefix is `groups[key]`. See
    # `GoEngine#file_router_receivers`.
    # Match the method name without resolving the receiver type.
    private def accessor_call_info(call : LibTreeSitter::TSNode, source : String, router_fields : Set(String)) : Tuple(String, String)?
      return if router_fields.empty?
      args = Noir::TreeSitter.field(call, "arguments") || return
      return if Noir::TreeSitter.first_named_arg(args)
      function = Noir::TreeSitter.field(call, "function") || return
      key = "#{Noir::TreeSitter.node_text(function, source)}()"
      if !router_fields.includes?(key) && Noir::TreeSitter.node_type(function) == "selector_expression"
        key = Noir::TreeSitter.field(function, "field").try { |f| ".#{Noir::TreeSitter.node_text(f, source)}()" } || return
        # `srv.V1()` on a variable declared as `&Server{...}` (or a
        # `s *Server` parameter or receiver) takes `(Server).V1()` when the
        # package records one (see `accessor_prefixes`).
        operand = Noir::TreeSitter.field(function, "operand")
        if router_fields.includes?(key) && operand && Noir::TreeSitter.node_type(operand) == "identifier" &&
           (type = declared_type(operand, source)) && router_fields.includes?("(#{type})#{key}")
          key = "(#{type})#{key}"
        end
      end
      {key, ""} if router_fields.includes?(key)
    end

    # The package type an identifier is declared with: a parameter or
    # receiver (`s *Server`), `var s *Server`, or `s := &Server{...}`.
    # Nil for another package's type, a value read from a call, or a name
    # last bound by a plain assignment.
    private def declared_type(ident : LibTreeSitter::TSNode, source : String) : String?
      name = Noir::TreeSitter.node_text(ident, source)
      binding = lexical_binding(ident, name, source)
      binding ||= begin
        found = nil
        Noir::TreeSitter.each_named_child(tree_root(ident)) do |decl|
          found ||= statement_binding(decl, name, source) if Noir::TreeSitter.node_type(decl) == "var_declaration"
        end
        found
      end
      return if binding.nil? || binding.range
      declaration = binding.declaration
      kind = Noir::TreeSitter.node_type(declaration)
      type = Noir::TreeSitter.field(declaration, "type") if kind.in?("parameter_declaration", "var_spec")
      if type.nil? && kind.in?("var_spec", "short_var_declaration") && (value = binding.value)
        value = Noir::TreeSitter.field(value, "operand") || return if Noir::TreeSitter.node_type(value) == "unary_expression"
        type = Noir::TreeSitter.field(value, "type") if Noir::TreeSitter.node_type(value) == "composite_literal"
      end
      text = type.try { |t| Noir::TreeSitter.node_text(t, source).lchop('*').split('[').first } || return
      text if text.matches?(/\A\w+\z/)
    end

    # A function or method declaration: its name, its declared result as
    # written (`*gin.RouterGroup`), and the identifier or field path every
    # `return` hands back (`v1`, `s.v1`), nil when they differ or are
    # something else.
    record RouterAccessor, name : String, method : Bool, result : String, returns : String?

    # The top-level functions and methods of `source` that take no
    # parameters and declare a single result, for `GoEngine` to keep those
    # whose result is a router type.
    def router_accessors(source : String) : Array(RouterAccessor)
      found = [] of RouterAccessor
      Noir::TreeSitter.parse_go(source) do |root|
        Noir::TreeSitter.each_named_child(root) do |decl|
          kind = Noir::TreeSitter.node_type(decl)
          next unless kind == "function_declaration" || kind == "method_declaration"
          name = Noir::TreeSitter.field(decl, "name")
          result = Noir::TreeSitter.field(decl, "result")
          body = Noir::TreeSitter.field(decl, "body")
          params = Noir::TreeSitter.field(decl, "parameters")
          next unless name && result && body && params && Noir::TreeSitter.first_named_child(params).nil?
          next if Noir::TreeSitter.node_type(result) == "parameter_list"
          returned = Set(String?).new
          each_return_value(body) { |expr| returned << receiver_key(expr, source) }
          found << RouterAccessor.new(Noir::TreeSitter.node_text(name, source), kind == "method_declaration",
            Noir::TreeSitter.node_text(result, source), returned.size == 1 ? returned.first : nil)
        end
      end
      found
    end

    # The package-level variables of `source`, name to the type as
    # written (`var api *gin.RouterGroup`). Without one, the type of a
    # composite literal (`&Server{...}` -> `Server`), the callee of a call
    # (`gin.Default()`), else "".
    def package_var_types(source : String) : Hash(String, String)
      found = Hash(String, String).new
      Noir::TreeSitter.parse_go(source) do |root|
        Noir::TreeSitter.each_named_child(root) do |decl|
          next unless Noir::TreeSitter.node_type(decl) == "var_declaration"
          specs = [decl]
          while list = specs.pop?
            Noir::TreeSitter.each_named_child(list) do |spec|
              specs << spec if Noir::TreeSitter.node_type(spec) == "var_spec_list"
              next unless Noir::TreeSitter.node_type(spec) == "var_spec"
              type = Noir::TreeSitter.field(spec, "type")
              names = [] of String
              Noir::TreeSitter.each_named_child(spec) do |id|
                names << Noir::TreeSitter.node_text(id, source) if Noir::TreeSitter.node_type(id) == "identifier"
              end
              names.each_with_index do |name, index|
                found[name] = if type
                                Noir::TreeSitter.node_text(type, source)
                              else
                                initializer_type(lexical_value(Noir::TreeSitter.field(spec, "value"), index, names.size), source)
                              end
              end
            end
          end
        end
      end
      found
    end

    # `Server` for `&Server{...}`, `gin.Default()` for a call, else "".
    private def initializer_type(value : LibTreeSitter::TSNode?, source : String) : String
      value = Noir::TreeSitter.field(value, "operand") if value && Noir::TreeSitter.node_type(value) == "unary_expression"
      return "" unless value
      case Noir::TreeSitter.node_type(value)
      when "composite_literal"
        Noir::TreeSitter.field(value, "type").try { |t| Noir::TreeSitter.node_text(t, source) } || ""
      when "call_expression"
        Noir::TreeSitter.field(value, "function").try { |f| "#{Noir::TreeSitter.node_text(f, source)}()" } || ""
      else
        ""
      end
    end

    # An accessor `router_accessors` lists, with its receiver type (nil
    # for a function, "" when unread) and the group prefix it returns.
    record AccessorPrefix, name : String, receiver : String?, result : String, prefix : String

    # Each accessor's prefix, read by evaluating every returned expression
    # the way a route's receiver chain is read: `s.Group("/v1", mw)`,
    # `s.V1().Group("/adm")` (an accessor key `router_fields` lists, its
    # prefix in `groups`), or a local `g := s.Group("/v2"); return g`.
    # `receiver_roots[type]` names the receiver's root-router members: ""
    # for the receiver itself, else a field (`router` for `s.router`); any
    # other receiver, or any other field of it, is unread (see
    # `field_prefix`). A package-level name, or the root of a chain on
    # one, is read from `groups` as a route on it is; one of `group_vars` (declared as a
    # group type) that `groups` does not hold is unread. A name bound in
    # the function is read only from that binding: unread when it may be
    # reassigned or its value is not a group. Returns that disagree make
    # the prefix unread; one that is not a group keeps the name-only
    # reading of `router_accessors`.
    def accessor_prefixes(source : String, groups : Hash(String, String), router_fields : Set(String),
                          receiver_roots : Hash(String, Set(String)), string_seed : Hash(String, String)? = nil,
                          group_vars : Set(String) = Set(String).new) : Array(AccessorPrefix)
      found = [] of AccessorPrefix
      Noir::TreeSitter.parse_go(source) do |root|
        values = collect_string_values(root, source, string_seed)
        Noir::TreeSitter.each_named_child(root) do |decl|
          kind = Noir::TreeSitter.node_type(decl)
          next unless kind == "function_declaration" || kind == "method_declaration"
          name = Noir::TreeSitter.field(decl, "name")
          result = Noir::TreeSitter.field(decl, "result")
          body = Noir::TreeSitter.field(decl, "body")
          params = Noir::TreeSitter.field(decl, "parameters")
          next unless name && result && body && params && Noir::TreeSitter.first_named_child(params).nil?
          next if Noir::TreeSitter.node_type(result) == "parameter_list"
          receiver = (receiver_type(decl, source) || "" if kind == "method_declaration")
          roots = receiver.try { |type| receiver_roots[type]? } || Set(String).new
          names = Set(String?).new
          prefixes = [] of String?
          each_return_value(body) do |expr|
            names << receiver_key(expr, source)
            prefixes << accessor_return_prefix(expr, decl, roots, source, groups, router_fields, values, group_vars, 0)
          end
          prefix = if prefixes.empty? || prefixes.includes?(nil)
                     (names.first.try { |n| groups[n]? } if names.size == 1) || ""
                   else
                     prefixes.uniq.size == 1 ? prefixes.first.as(String) : UNREAD_PREFIX.to_s
                   end
          found << AccessorPrefix.new(Noir::TreeSitter.node_text(name, source), receiver, Noir::TreeSitter.node_text(result, source), prefix)
        end
      end
      found
    end

    # The bare type name of a method's receiver (`*Server[T]` -> `Server`).
    private def receiver_type(decl : LibTreeSitter::TSNode, source : String) : String?
      list = Noir::TreeSitter.field(decl, "receiver") || return
      param = Noir::TreeSitter.first_named_child(list) || return
      type = Noir::TreeSitter.field(param, "type") || return
      text = Noir::TreeSitter.node_text(type, source).lchop('*').split('[').first
      text if text.matches?(/\A\w+\z/)
    end

    # Whether `ident` names the receiver of method `decl`.
    private def receiver_bound?(ident : LibTreeSitter::TSNode, decl : LibTreeSitter::TSNode, source : String) : Bool
      receiver = Noir::TreeSitter.field(decl, "receiver") || return false
      binding = lexical_binding(ident, Noir::TreeSitter.node_text(ident, source), source) || return false
      Noir::TreeSitter.parent(binding.declaration).try(&.id) == receiver.id
    end

    # The prefix of the group `expr` evaluates to inside accessor `decl`
    # (see `accessor_prefixes`), nil when `expr` is not a group.
    private def accessor_return_prefix(expr : LibTreeSitter::TSNode, decl : LibTreeSitter::TSNode, roots : Set(String),
                                       source : String, groups : Hash(String, String), router_fields : Set(String),
                                       values : Hash(String, String), group_vars : Set(String), depth : Int32) : String?
      return if depth > 8
      case Noir::TreeSitter.node_type(expr)
      when "identifier"
        name = Noir::TreeSitter.node_text(expr, source)
        binding = lexical_binding(expr, name, source)
        return groups[name]? || (group_vars.includes?(name) ? UNREAD_PREFIX.to_s : "") unless binding
        return roots.includes?("") ? "" : UNREAD_PREFIX.to_s if receiver_bound?(expr, decl, source)
        value = binding.value
        return UNREAD_PREFIX.to_s if binding.range || value.nil? || reassigned?(binding.declaration, expr, name, source)
        accessor_return_prefix(value, decl, roots, source, groups, router_fields, values, group_vars, depth + 1) || UNREAD_PREFIX.to_s
      when "selector_expression"
        field_prefix(expr, decl, roots, source, groups)
      when "call_expression"
        router_name, chain = router_operand_info(expr, source, groups, "Group", [] of String, values, router_fields) || return
        chain_root = expr
        while Noir::TreeSitter.node_type(chain_root) == "call_expression"
          function = Noir::TreeSitter.field(chain_root, "function")
          break unless function && Noir::TreeSitter.node_type(function) == "selector_expression"
          chain_root = Noir::TreeSitter.field(function, "operand") || break
        end
        root_kind = Noir::TreeSitter.node_type(chain_root)
        root_prefix = if Noir::TreeSitter.node_text(chain_root, source) != router_name
                        groups[router_name]? || ""
                      elsif root_kind == "identifier"
                        accessor_return_prefix(chain_root, decl, roots, source, groups, router_fields, values, group_vars, depth + 1) || return
                      elsif root_kind == "selector_expression"
                        field_prefix(chain_root, decl, roots, source, groups)
                      else
                        groups[router_name]? || ""
                      end
        chain.empty? ? root_prefix : group_join(root_prefix, chain)
      end
    end

    # The prefix of the group a field path (`s.api`, `app.api`) holds
    # inside accessor `decl`. The group map keys a field by the variable
    # it was set through, not by its struct type, so a key can stand for
    # a field of another type (`s.api` set in `(*Other).setup`) or miss
    # one set through another name (`srv.api = ...`). Only a receiver's
    # root-router member (`s.engine`) is read, as no prefix; a package-level
    # variable's field is read from the map. Any other field is unread.
    private def field_prefix(selector : LibTreeSitter::TSNode, decl : LibTreeSitter::TSNode, roots : Set(String),
                             source : String, groups : Hash(String, String)) : String
      unread = UNREAD_PREFIX.to_s
      key = receiver_key(selector, source) || return unread
      operand = Noir::TreeSitter.field(selector, "operand") || return unread
      root = operand
      while Noir::TreeSitter.node_type(root) == "selector_expression"
        root = Noir::TreeSitter.field(root, "operand") || return unread
      end
      if receiver_bound?(root, decl, source)
        field = Noir::TreeSitter.field(selector, "field")
        direct = Noir::TreeSitter.node_type(operand) == "identifier"
        return direct && field && roots.includes?(Noir::TreeSitter.node_text(field, source)) ? "" : unread
      end
      return unread if lexical_binding(root, Noir::TreeSitter.node_text(root, source), source)
      groups[key]? || unread
    end

    private def group_chain_operand_info(call : LibTreeSitter::TSNode,
                                         source : String,
                                         groups : Hash(String, String),
                                         group_method : String,
                                         group_aliases : Array(String),
                                         string_values : Hash(String, String),
                                         router_fields : Set(String)) : Tuple(String, String)?
      function = Noir::TreeSitter.field(call, "function")
      return unless function
      return unless Noir::TreeSitter.node_type(function) == "selector_expression"
      field = Noir::TreeSitter.field(function, "field")
      parent = Noir::TreeSitter.field(function, "operand")
      return unless field && parent

      method_name = Noir::TreeSitter.node_text(field, source)

      # Middleware pass-through (`.Use(...)`): the receiver is returned
      # unchanged, so skip this link and resolve the prefix against the
      # parent. Without this, a `r.Group("/x").Use(mw).GET(...)` chain
      # (the verb's operand is the `.Use(...)` call) would resolve to
      # nil and the route would be dropped.
      if PASSTHROUGH_CHAIN_METHODS.includes?(method_name)
        return router_operand_info(parent, source, groups, group_method, group_aliases, string_values, router_fields)
      end

      # `extra_group_methods` contributes to named group bindings, not this
      # inline-chain reader (Kratos `.Group(...)` remains outside this pass).
      return unless method_name == group_method || group_aliases.includes?(method_name)

      prefix = ""
      if method_name == group_method
        args = Noir::TreeSitter.field(call, "arguments")
        return unless args
        Noir::TreeSitter.each_named_arg(args) do |arg|
          prefix = path_expr_text(arg, source, string_values) || ""
          break unless prefix.empty?
        end
        if prefix.empty? && (first = Noir::TreeSitter.first_named_arg(args)) && string_expr_text(first, source, string_values).nil?
          prefix = unread_group_prefix(first, source, string_values) || ""
        end
        return if prefix.empty?
      end

      parent_info = router_operand_info(parent, source, groups, group_method, group_aliases, string_values, router_fields)
      return unless parent_info
      router_name, parent_prefix = parent_info
      chain_prefix = prefix.empty? ? parent_prefix : group_join(parent_prefix, prefix)
      {router_name, chain_prefix}
    end

    # Decode `<router>.<handle_method>("METHOD", "/path", handler)` —
    # i.e. httprouter's `router.Handle("GET", "/x", h)` or Echo's `e.Add("QUERY", "/x", h)`.
    # Distinct from `decode_verb_call` because the first positional argument is the
    # method, not the path. Returns nil when the shape doesn't match.
    # `[]string{"PUT", http.MethodPatch}` -> `"PUT|PATCH"`, the
    # pipe-separated form Goyave's `Route` also accepts as a string.
    private def method_list(literal : LibTreeSitter::TSNode, source : String) : String
      verbs = [] of String
      if body = Noir::TreeSitter.field(literal, "body")
        Noir::TreeSitter.walk(body) do |node|
          case Noir::TreeSitter.node_type(node)
          when "interpreted_string_literal", "raw_string_literal", "selector_expression"
            verb = decode_method_token(node, source)
            verbs << verb unless verb.empty?
          end
        end
      end
      verbs.join('|')
    end

    private def decode_handle_call(call : LibTreeSitter::TSNode,
                                   source : String,
                                   groups : Hash(String, String),
                                   handle_method : String | Array(String),
                                   group_method : String = "Group",
                                   group_aliases : Array(String) = [] of String,
                                   string_values : Hash(String, String) = Hash(String, String).new,
                                   router_fields : Set(String) = Set(String).new,
                                   method_reader : MethodValueReader? = nil) : Route?
      function = Noir::TreeSitter.field(call, "function")
      return unless function
      return unless Noir::TreeSitter.node_type(function) == "selector_expression"

      operand = Noir::TreeSitter.field(function, "operand")
      field = Noir::TreeSitter.field(function, "field")
      return unless operand && field
      name = Noir::TreeSitter.node_text(field, source)
      return unless handle_method.is_a?(String) ? name == handle_method : handle_method.includes?(name)

      router_info = router_operand_info(operand, source, groups, group_method, group_aliases, string_values, router_fields)
      return unless router_info
      router_name, chain_prefix = router_info
      return if non_router_operand?(router_name, groups)

      args = Noir::TreeSitter.field(call, "arguments")
      return unless args

      method_lit = nil
      path_lit = nil
      handler_text = ""
      handler_args = [] of String
      # With `method_reader` the first argument is the method slot: a name
      # it does not read leaves the route unread rather than taking the
      # path for the method.
      slot = !method_reader.nil?
      Noir::TreeSitter.each_named_arg(args) do |arg|
        if slot && method_reader && Noir::TreeSitter.node_type(arg) == "identifier"
          slot = false
          value = method_reader.read(arg)
          method_lit = value.verbs.first if value && !value.slice
          # A name that spells a verb (`MethodGet`), read as before.
          method_lit ||= decode_method_token(arg, source).presence
          next if method_lit
          return
        end
        slot = false
        # A route table's field (`r.Handle(rt.method, rt.path, rt.handler)`),
        # bound by `table_routes`.
        if path_lit.nil? && Noir::TreeSitter.node_type(arg) == "selector_expression" &&
           (bound = string_values[Noir::TreeSitter.node_text(arg, source)]?)
          method_lit.nil? ? (method_lit = bound) : (path_lit = bound)
          next
        end
        case Noir::TreeSitter.node_type(arg)
        when "interpreted_string_literal", "raw_string_literal"
          if method_lit.nil?
            method_lit = decode_string_literal(arg, source)
          elsif path_lit.nil?
            path_lit = decode_string_literal(arg, source)
          end
        when "selector_expression"
          # The idiomatic constant form `router.Handle(http.MethodPut,
          # "/x", h)` — resolve via the shared http.MethodX helper.
          if method_lit.nil?
            candidate = decode_method_token(arg, source)
            method_lit = candidate unless candidate.empty?
          end
          collect_handler_arg_texts(arg, source, handler_args) unless path_lit.nil?
        else
          if method_lit.nil?
            candidate = if Noir::TreeSitter.node_type(arg) == "composite_literal"
                          method_list(arg, source)
                        else
                          decode_method_token(arg, source)
                        end
            method_lit = candidate unless candidate.empty?
          end
          unless path_lit.nil?
            handler_text = Noir::TreeSitter.node_text(arg, source) if handler_text.empty?
            collect_handler_arg_texts(arg, source, handler_args)
          end
        end
      end

      return unless method_lit && path_lit
      return if method_lit.empty? || path_lit.empty?

      base_prefix = groups[router_name]? || ""
      base_prefix = group_join(base_prefix, chain_prefix) unless chain_prefix.empty?
      resolved = base_prefix.empty? ? (path_lit.empty? ? "/" : path_lit) : group_join(base_prefix, path_lit)

      Route.new(
        router_name,
        method_lit.upcase,
        resolved,
        path_lit,
        handler_text,
        Noir::TreeSitter.node_start_row(call),
        offset: LibTreeSitter.ts_node_end_byte(call).to_i,
        handler_args: handler_args,
      )
    end

    # Like `decode_handle_call` but the method argument lists several
    # verbs at once — Iris's `app.HandleMany("GET POST", "/x", h)` (and
    # the comma-separated `"GET,POST"` form) or Echo's `e.Match([]string{"GET", "QUERY"}, "/x", h)`.
    # Fans out into one Route per verb so each surfaces as its own endpoint.
    private def decode_handle_many_call(call : LibTreeSitter::TSNode,
                                        source : String,
                                        groups : Hash(String, String),
                                        handle_many_methods : Array(String),
                                        group_method : String = "Group",
                                        group_aliases : Array(String) = [] of String,
                                        string_values : Hash(String, String) = Hash(String, String).new,
                                        router_fields : Set(String) = Set(String).new,
                                        methods_var : Proc(String, Array(String)?)? = nil,
                                        method_reader : MethodValueReader? = nil) : Array(Route)
      empty = [] of Route
      function = Noir::TreeSitter.field(call, "function")
      return empty unless function
      return empty unless Noir::TreeSitter.node_type(function) == "selector_expression"
      operand = Noir::TreeSitter.field(function, "operand")
      field = Noir::TreeSitter.field(function, "field")
      return empty unless operand && field
      return empty unless handle_many_methods.includes?(Noir::TreeSitter.node_text(field, source))

      router_info = router_operand_info(operand, source, groups, group_method, group_aliases, string_values, router_fields)
      return empty unless router_info
      router_name, chain_prefix = router_info
      return empty if non_router_operand?(router_name, groups)

      args = Noir::TreeSitter.field(call, "arguments")
      return empty unless args

      verbs = [] of String
      path_lit = nil
      handler_text = ""
      handler_row = nil
      handler_args = [] of String
      # With `methods_var` the first argument is the methods slot: a value
      # it does not read leaves the route unread rather than taking the
      # path for a verb.
      first = !methods_var.nil?
      slot = !method_reader.nil?
      Noir::TreeSitter.each_named_arg(args) do |arg|
        type = Noir::TreeSitter.node_type(arg)
        if slot && method_reader && type == "identifier"
          value = method_reader.read(arg)
          return empty unless value && value.slice
          verbs = value.verbs.dup
          slot = false
          next
        end
        slot = false
        string_arg = type == "interpreted_string_literal" || type == "raw_string_literal"
        if first && type == "identifier" && methods_var && echo_receiver?(operand, source) &&
           (resolved = methods_var.call(Noir::TreeSitter.node_text(arg, source)))
          verbs = resolved.dup
          first = false
          next
        end
        # Every argument after the path is a handler (middleware first).
        if !path_lit.nil? && !string_arg
          handler_text = Noir::TreeSitter.node_text(arg, source) if handler_text.empty?
          handler_row = Noir::TreeSitter.node_start_row(arg)
          collect_handler_arg_texts(arg, source, handler_args)
          next
        end
        case type
        when "interpreted_string_literal", "raw_string_literal"
          if verbs.empty? && path_lit.nil?
            s = decode_string_literal(arg, source)
            verbs = s.split(/[\s,]+/).map(&.strip.upcase).reject(&.empty?)
          elsif path_lit.nil?
            path_lit = decode_string_literal(arg, source)
          end
        when "composite_literal"
          if verbs.empty? && path_lit.nil?
            body = Noir::TreeSitter.field(arg, "body") || arg
            Noir::TreeSitter.each_named_child(body) do |elem|
              v = decode_method_token(elem, source)
              verbs << v unless v.empty?
            end
          end
        when "selector_expression"
          if verbs.empty? && path_lit.nil?
            candidate = decode_method_token(arg, source)
            verbs << candidate unless candidate.empty?
          end
        end
        return empty if first && verbs.empty?
        first = false
      end

      return empty if verbs.empty? || path_lit.nil?
      return empty if path_lit.empty?

      base_prefix = groups[router_name]? || ""
      base_prefix = group_join(base_prefix, chain_prefix) unless chain_prefix.empty?
      resolved = base_prefix.empty? ? (path_lit.empty? ? "/" : path_lit) : group_join(base_prefix, path_lit)

      verbs.map do |verb|
        route = Route.new(router_name, verb, resolved, path_lit, handler_text,
          Noir::TreeSitter.node_start_row(call), offset: LibTreeSitter.ts_node_end_byte(call).to_i, handler_args: handler_args)
        route.handler_row = handler_row
        route
      end
    end

    # A closure-scoped route group: the inner routes are registered on
    # the closure's first parameter, with the prefix supplied to the
    # enclosing `Party`/`PartyFunc` call.
    private struct ClosureGroup
      getter start_byte : UInt32
      getter end_byte : UInt32
      getter param : String
      getter prefix : String

      def initialize(@start_byte, @end_byte, @param, @prefix)
      end
    end

    # Collect closure-scoped groups: `<recv>.<method>("/x", func(p
    # ...){...})`. Records each closure body's byte-range, its first
    # param name, and the resolved prefix. The receiver prefix is
    # resolved against the flat group map or an enclosing closure group
    # (so nested groups stack). Byte-range scoping keeps repeated param
    # names (`p`, `r`) from cross-contaminating — the inner-most body
    # containing a verb call wins — without touching the package-level
    # group map.
    private def collect_closure_groups(root : LibTreeSitter::TSNode,
                                       source : String,
                                       methods : Array(String),
                                       groups : Hash(String, String)) : Array(ClosureGroup)
      result = [] of ClosureGroup
      Noir::TreeSitter.walk(root) do |node|
        next unless Noir::TreeSitter.node_type(node) == "call_expression"
        function = Noir::TreeSitter.field(node, "function")
        next if function.nil?
        next unless Noir::TreeSitter.node_type(function) == "selector_expression"
        fld = Noir::TreeSitter.field(function, "field")
        next if fld.nil?
        next unless methods.includes?(Noir::TreeSitter.node_text(fld, source))

        args = Noir::TreeSitter.field(node, "arguments")
        next if args.nil?
        prefix_str = nil
        closure = nil
        Noir::TreeSitter.each_named_arg(args) do |arg|
          case Noir::TreeSitter.node_type(arg)
          when "interpreted_string_literal", "raw_string_literal"
            prefix_str ||= decode_string_literal(arg, source)
          when "func_literal"
            closure ||= arg
          end
        end
        ps = prefix_str
        cl = closure
        next if ps.nil? || cl.nil?
        body = Noir::TreeSitter.field(cl, "body")
        next if body.nil?
        param = extract_closure_first_param_name(cl, source)
        next if param.nil?

        recv_prefix = ""
        recv = Noir::TreeSitter.field(function, "operand")
        if recv && Noir::TreeSitter.node_type(recv) == "identifier"
          rname = Noir::TreeSitter.node_text(recv, source)
          recv_prefix = groups[rname]? ||
                        closure_prefix_for(result, LibTreeSitter.ts_node_start_byte(node), rname) || ""
        end

        full = recv_prefix.empty? ? ps : group_join(recv_prefix, ps)
        result << ClosureGroup.new(
          LibTreeSitter.ts_node_start_byte(body),
          LibTreeSitter.ts_node_end_byte(body),
          param,
          full,
        )
      end
      result
    end

    # Innermost closure-group prefix for a verb call at byte offset
    # `pos` whose receiver is `name` — the smallest body that both
    # contains `pos` and binds `name`. Returns nil when none match.
    private def closure_prefix_for(groups : Array(ClosureGroup), pos : UInt32, name : String) : String?
      best : ClosureGroup? = nil
      groups.each do |g|
        next unless g.param == name
        next unless pos >= g.start_byte && pos < g.end_byte
        if best.nil? || (g.end_byte - g.start_byte) < (best.end_byte - best.start_byte)
          best = g
        end
      end
      best.try &.prefix
    end

    # Decode mux route chains:
    #
    #   * `<router>.HandleFunc("/path", handler).Methods(...)`
    #   * `<router>.Handle("/path", handler).Methods(...)`
    #   * `<router>.Methods(...).Path("/path").HandlerFunc(handler)`
    #   * `<router>.Path("/path").Methods(...).Handler(handler)`
    #   * `<router>.NewRoute().Path("/path").Methods(...).HandlerFunc(handler)`
    #
    # Each `.Path` / `.PathPrefix` / `.HandleFunc` path on one route
    # appends to the template before it (mux's `addRegexpMatcher`), so
    # `r.PathPrefix("/a").Path("/b")` serves `/a/b`.
    # Returns one Route per method listed, so `.Methods("GET", "POST")`
    # emits both endpoints. Further chained calls like `.Queries(...)`,
    # `.Name(...)`, `.Host(...)`, etc. are peeled back while collecting
    # route metadata.
    private def decode_handlefunc_methods_call(call : LibTreeSitter::TSNode,
                                               source : String,
                                               groups : Hash(String, String),
                                               string_values : Hash(String, String),
                                               subrouters : Array(SubrouterDecl) = [] of SubrouterDecl) : Array(Route)
      empty = [] of Route

      current = call
      raw_path = nil
      handler_text = ""
      verbs = [] of String
      query_params = [] of String
      saw_registration = false
      saw_methods = false
      build_only = false
      registration_line = Noir::TreeSitter.node_start_row(call)
      offset = LibTreeSitter.ts_node_end_byte(call).to_i
      router_name = nil
      unread = false
      path_prefix = false
      registration_args = nil
      inline_prefix = nil
      # Every path the chain sets, outermost first; nil when one is unread.
      path_segments = [] of {String, Bool}?

      loop do
        fn = Noir::TreeSitter.field(current, "function")
        return empty unless fn
        return empty unless Noir::TreeSitter.node_type(fn) == "selector_expression"
        fld = Noir::TreeSitter.field(fn, "field")
        return empty unless fld
        field_name = Noir::TreeSitter.node_text(fld, source)

        case field_name
        when "Methods"
          saw_methods = true
          mux_methods_verbs(current, source, verbs)
        when "Queries"
          if q_args = Noir::TreeSitter.field(current, "arguments")
            idx = 0
            Noir::TreeSitter.each_named_child(q_args) do |arg|
              case Noir::TreeSitter.node_type(arg)
              when "interpreted_string_literal", "raw_string_literal"
                query_params << decode_string_literal(arg, source) if idx.even?
                idx += 1
              end
            end
          end
        when "HandleFunc", "Handle"
          saw_registration = true
          registration_line = Noir::TreeSitter.node_start_row(current)
          offset = LibTreeSitter.ts_node_end_byte(current).to_i
          if args = Noir::TreeSitter.field(current, "arguments")
            path_segments << Noir::TreeSitter.first_named_arg(args).try { |arg| mux_path_segment(arg, source, string_values) }
            Noir::TreeSitter.each_named_arg(args) do |arg|
              case Noir::TreeSitter.node_type(arg)
              when "interpreted_string_literal", "raw_string_literal"
                raw_path ||= decode_string_literal(arg, source)
              else
                # A constant or wrapper path (`s.prefixedPath("/version")`),
                # read the way chi's `BindHandler` reads one.
                if raw_path.nil? && (resolved_path = route_path_text(arg, source, string_values))
                  raw_path = resolved_path
                  unread = unread_base?(arg, source, string_values)
                elsif handler_text.empty? && !raw_path.nil?
                  handler_text = Noir::TreeSitter.node_text(arg, source)
                end
              end
            end
          end
        when "HandlerFunc", "Handler"
          saw_registration = true
          registration_line = Noir::TreeSitter.node_start_row(current)
          offset = LibTreeSitter.ts_node_end_byte(current).to_i
          if args = Noir::TreeSitter.field(current, "arguments")
            registration_args = args
            Noir::TreeSitter.each_named_arg(args) do |arg|
              case Noir::TreeSitter.node_type(arg)
              when "interpreted_string_literal", "raw_string_literal"
                # Handler/HandlerFunc don't carry a path in mux's builder
                # API, but ignore string args defensively.
              else
                handler_text = Noir::TreeSitter.node_text(arg, source) if handler_text.empty?
              end
            end
          end
        when "Path", "PathPrefix"
          # `r.PathPrefix("/proxy/").Handler(h)` serves everything under it.
          path_prefix ||= raw_path.nil? && field_name == "PathPrefix"
          if args = Noir::TreeSitter.field(current, "arguments")
            path_segments << Noir::TreeSitter.first_named_arg(args).try { |arg| mux_path_segment(arg, source, string_values) }
            Noir::TreeSitter.each_named_arg(args) do |arg|
              if raw_path.nil? && (path_text = route_path_text(arg, source, string_values))
                raw_path = path_text
                unread = unread_base?(arg, source, string_values)
              end
              break
            end
          end
        when "Subrouter"
          # `r.PathPrefix("/x").Subrouter().HandleFunc("/p", h)`: the
          # subrouter used inline is the receiver.
          return empty unless saw_registration && raw_path
          chain = Noir::TreeSitter.field(fn, "operand") || return empty
          inline_prefix = subrouter_chain_prefix(chain, source, groups, string_values) || return empty
          verbs = chain_methods(chain, source) if verbs.empty?
          root = chain
          while Noir::TreeSitter.node_type(root) == "call_expression"
            root = Noir::TreeSitter.field(root, "function").try { |f| Noir::TreeSitter.field(f, "operand") } || return empty
          end
          router_name = receiver_key(root, source) || return empty
          break
        when "BuildOnly"
          # gorilla/mux guarantees a BuildOnly route never matches a real
          # request — it exists solely to reverse-build URLs elsewhere.
          # Suppress the whole chain rather than emit a phantom endpoint.
          build_only = true
        when "Host", "Schemes", "Headers", "HeadersRegexp", "Name", "MatcherFunc", "NewRoute"
          # Metadata/matcher chain; keep peeling. `NewRoute()` starts an
          # empty route on the router it is called on.
        else
          return empty
        end

        operand = Noir::TreeSitter.field(fn, "operand")
        return empty unless operand
        if Noir::TreeSitter.node_type(operand) == "call_expression"
          current = operand
        else
          # `r.HandleFunc(...)` or a struct-field router `api.BaseRoutes.Users.Handle(...)`.
          router_name = receiver_key(operand, source) || return empty
          break
        end
      end

      return empty if build_only
      if path_segments.size > 1 && (read = path_segments.reverse.compact) && read.size == path_segments.size &&
         read.skip(1).all?(&.[0].starts_with?('/'))
        raw_path = read.map(&.[0]).reduce { |acc, seg| group_join(acc, seg) }
        unread = read.any?(&.[1])
      end
      return empty unless router_name && raw_path && saw_registration
      return empty if handler_text.empty?
      # A file server under a prefix is a static mount (`extract_mux_statics`).
      return empty if path_prefix && registration_args && find_http_dir_arg(registration_args, source)
      if verbs.empty? && !saw_methods && inline_prefix.nil? && !subrouters.empty?
        # The subrouter's latest declaration before the route in a block around it.
        at = LibTreeSitter.ts_node_start_byte(call)
        decl = subrouters.select { |d| d.name == router_name && d.start < at && d.scope.includes?(at) }.max_by?(&.start)
        verbs = decl.verbs.dup if decl
      end
      verbs << (saw_methods ? "GET" : "ANY") if verbs.empty?

      return [] of Route if NON_ROUTER_OPERANDS.includes?(router_name.rpartition('.').last)
      resolved = if inline_prefix
                   group_join(inline_prefix, raw_path)
                 elsif prefix = groups[router_name]?
                   group_join(prefix, raw_path)
                 else
                   raw_path
                 end

      verbs.uniq.map do |verb|
        Route.new(router_name, verb, resolved, raw_path, handler_text, registration_line, query_params.dup, offset: offset, prefix_unresolved: unread)
      end
    end

    # The template of one mux path step and whether its base is unread.
    private def mux_path_segment(arg : LibTreeSitter::TSNode, source : String, values : Hash(String, String)) : {String, Bool}?
      if Noir::TreeSitter.node_type(arg).in?("interpreted_string_literal", "raw_string_literal")
        {decode_string_literal(arg, source), false}
      elsif text = route_path_text(arg, source, values)
        {text, unread_base?(arg, source, values)}
      end
    end

    # The verbs of the `.Methods(...)` calls in `call` (a mux chain step).
    private def mux_methods_verbs(call : LibTreeSitter::TSNode, source : String, verbs : Array(String))
      return unless methods_args = Noir::TreeSitter.field(call, "arguments")
      Noir::TreeSitter.each_named_child(methods_args) do |arg|
        case Noir::TreeSitter.node_type(arg)
        when "interpreted_string_literal", "raw_string_literal"
          verbs << decode_string_literal(arg, source).upcase
        when "selector_expression"
          # The idiomatic constant form `.Methods(http.MethodGet,
          # http.MethodPut)` — `http.MethodPut` → "PUT". Without this
          # every constant-verb route silently fell back to GET.
          verb = decode_method_token(arg, source)
          verbs << verb unless verb.empty?
        end
      end
    end

    # The verbs of every `.Methods(...)` matcher on a mux route-builder
    # chain (`r.PathPrefix("/ro").Methods("GET", "HEAD")`).
    private def chain_methods(chain : LibTreeSitter::TSNode, source : String) : Array(String)
      verbs = [] of String
      current = chain
      while Noir::TreeSitter.node_type(current) == "call_expression"
        function = Noir::TreeSitter.field(current, "function")
        break unless function && Noir::TreeSitter.node_type(function) == "selector_expression"
        mux_methods_verbs(current, source, verbs) if Noir::TreeSitter.field(function, "field").try { |f| Noir::TreeSitter.node_text(f, source) } == "Methods"
        current = Noir::TreeSitter.field(function, "operand") || break
      end
      verbs
    end

    # A mux subrouter declaration (`ro := r.PathPrefix("/ro").Methods("GET").Subrouter()`):
    # its name, where it starts, the block it is visible in, and the verbs
    # of the `.Methods(...)` matchers it is scoped to.
    record SubrouterDecl, name : String, start : UInt32, scope : Range(UInt32, UInt32), verbs : Array(String)

    # Follow assignments only. Subrouters declared with `var` or in another file keep every verb.
    private def collect_subrouter_decl(node : LibTreeSitter::TSNode, source : String, subrouters : Array(SubrouterDecl))
      type = Noir::TreeSitter.node_type(node)
      return unless type == "short_var_declaration" || type == "assignment_statement"
      left = Noir::TreeSitter.field(node, "left")
      right = Noir::TreeSitter.field(node, "right")
      return unless left && right && (block = Noir::TreeSitter.parent(node))
      right = Noir::TreeSitter.first_named_child(right) || right if Noir::TreeSitter.node_type(right) == "expression_list"
      return unless Noir::TreeSitter.node_type(right) == "call_expression"
      function = Noir::TreeSitter.field(right, "function")
      return unless function && Noir::TreeSitter.node_type(function) == "selector_expression"
      return unless Noir::TreeSitter.field(function, "field").try { |f| Noir::TreeSitter.node_text(f, source) } == "Subrouter"
      chain = Noir::TreeSitter.field(function, "operand") || return
      subrouters << SubrouterDecl.new(Noir::TreeSitter.node_text(left, source), LibTreeSitter.ts_node_start_byte(node),
        LibTreeSitter.ts_node_start_byte(block)...LibTreeSitter.ts_node_end_byte(block), chain_methods(chain, source))
    end

    private def dedupe_routes(routes : Array(Route)) : Array(Route)
      deduped = [] of Route
      seen = Set(String).new
      routes.each do |route|
        key = String.build do |io|
          io << route.line << '\0'
          io << route.verb << '\0'
          io << route.path << '\0'
          io << route.handler << '\0'
          route.query_params.each do |param|
            io << param << '\0'
          end
        end
        next if seen.includes?(key)
        seen << key
        deduped << route
      end
      deduped
    end

    # The group-map key for a receiver: an identifier (`users`) or a
    # field path made only of identifiers (`api.BaseRoutes.Users`, the
    # struct-field subrouters mattermost registers on). Nil for anything
    # computed (`s.Router()`, `routes[i]`).
    private def receiver_key(node : LibTreeSitter::TSNode, source : String) : String?
      current = node
      while Noir::TreeSitter.node_type(current) == "selector_expression"
        current = Noir::TreeSitter.field(current, "operand") || return
      end
      return unless Noir::TreeSitter.node_type(current) == "identifier"
      Noir::TreeSitter.node_text(node, source)
    end

    # Return the first named child of `node`, or nil if there isn't one.
    private def identifier_or_first_child(node : LibTreeSitter::TSNode) : LibTreeSitter::TSNode?
      return node if Noir::TreeSitter.node_type(node) == "identifier"
      Noir::TreeSitter.first_named_child(node)
    end

    # `depth` bounds the descent: this walks operand-by-operand through
    # `+` chains and parentheses, which nest one AST level per term. It
    # recurses on `field`/`first_named_child` rather than through
    # `each_named_child`, so the shared guard there does not see it and a
    # generated Go file — a 20k-term string concatenation, `((((...))))`
    # — would run the fiber stack out. A stack overflow aborts the whole
    # process, so the scan dies rather than the file.
    #
    # `partial` keeps the `/`-rooted literal tail of a `+` chain whose
    # leading operands do not resolve; see `route_path_text`.
    private def string_expr_text(node : LibTreeSitter::TSNode,
                                 source : String,
                                 values : Hash(String, String),
                                 depth : Int32 = 0,
                                 partial : Bool = false) : String?
      return if depth > Noir::TreeSitter::MAX_AST_DEPTH

      case Noir::TreeSitter.node_type(node)
      when "interpreted_string_literal", "raw_string_literal"
        decode_string_literal(node, source)
      when "identifier"
        name = Noir::TreeSitter.node_text(node, source)
        if values.has_key?(ENV_BINDINGS) && values.has_key?("env:#{name}") && (scoped = environment_binding(node, name, source, values))
          return scoped
        end
        return lexical_string(node, name, source, values, depth, partial) if values.has_key?(LEXICAL_BINDINGS)
        values[name]?
      when "binary_expression"
        left = Noir::TreeSitter.field(node, "left")
        right = Noir::TreeSitter.field(node, "right")
        return unless left && right
        left_text = string_expr_text(left, source, values, depth + 1, partial)
        right_text = string_expr_text(right, source, values, depth + 1)
        if left_text && right_text
          "#{left_text}#{right_text}"
        elsif partial && right_text && right_text.starts_with?('/') && unresolved_operand?(left, source, values, depth + 1)
          # Only when nothing on the left resolves: `"/a/" + id + "/b"`
          # has a gap in the middle, and `/b` alone would be a wrong path.
          right_text
        end
      when "parenthesized_expression"
        child = Noir::TreeSitter.first_named_child(node)
        child ? string_expr_text(child, source, values, depth + 1, partial) : nil
      when "selector_expression"
        if values.has_key?(BOUND_SELECTORS) && (bound = values[selector_binding_key(node)]?)
          return bound
        end
        # Another package's constant (`config.ApiUri`), when the analyzer
        # seeded it (see `extract_string_exports`).
        values[Noir::TreeSitter.node_text(node, source)]?
      when "call_expression"
        # A one-string-argument wrapper whose definition the analyzer
        # seeded as a template (`conf.BaseUri("/s")` -> `/s`).
        function = Noir::TreeSitter.field(node, "function")
        args = Noir::TreeSitter.field(node, "arguments")
        return unless function && args
        # `path.Join(uriAdmin, "/lists")`: the stdlib join, every element
        # resolved, joined with `/` and cleaned of doubled and trailing ones.
        fn_text = Noir::TreeSitter.node_text(function, source)
        if values.has_key?(ENV_BINDINGS)
          if fallback = values["env:#{fn_text}()"]?
            return fallback
          end
          if index = values["env-arg:#{fn_text}()"]?
            position = 0
            Noir::TreeSitter.each_named_arg(args) do |arg|
              if position == index.to_i
                fallback = string_expr_text(arg, source, values, depth + 1)
                return fallback.try { |path| "#{path}#{HEURISTIC_PREFIX}" }
              end
              position += 1
            end
          end
        end
        if fn_text == "path.Join"
          parts = [] of String
          Noir::TreeSitter.each_named_arg(args) do |a|
            part = string_expr_text(a, source, values, depth + 1)
            return unless part
            parts << part
          end
          joined = parts.reject(&.empty?).join('/').squeeze('/')
          return joined.size > 1 ? joined.rchop('/') : joined
        end
        # `g.Group(fmt.Sprintf("/admin/%s", name))`. A path-shaped format
        # keeps its literal parts; a verb whose argument resolves is that
        # text, and one that does not is a `{name}` placeholder. Without
        # this the group is dropped and its routes lose the whole prefix
        # chain. Formats with no `/` (log lines) stay unresolved.
        if fn_text == "fmt.Sprintf" || fn_text == "Sprintf"
          return sprintf_format(args, source, values, depth)
        end
        name = Noir::TreeSitter.node_type(function) == "selector_expression" ? Noir::TreeSitter.field(function, "field") : function
        return unless name && (template = values["#{Noir::TreeSitter.node_text(name, source)}()"]?)
        arg = nil
        count = 0
        Noir::TreeSitter.each_named_arg(args) do |a|
          arg = a
          count += 1
        end
        return template if count == 0 && !template.includes?(WRAPPER_ARG)
        return unless count == 1 && arg
        value = string_expr_text(arg, source, values, depth + 1)
        value ? template.sub(WRAPPER_ARG, value) : nil
      end
    end

    # A route's path argument. A leading operand the scan cannot read
    # (`options.BaseURL+"/status"`, which oapi-codegen's chi server emits
    # for every operation) is a runtime base, and the literal after it is
    # still the route, so it is kept. Not when a string literal follows the
    # path: no router takes one there, and an `http.Client` does
    # (`c.Post(c.baseURL+"/x", "application/json", body)`). Values that are
    # stored and reused (constants, exports, wrapper templates) stay
    # strict: they resolve to a fixed point, and a tail recorded before a
    # forward-declared constant is seen would later disagree with the full
    # value and drop it as ambiguous.
    private def route_path_text(arg : LibTreeSitter::TSNode, source : String, values : Hash(String, String)) : String?
      partial = true
      if args = Noir::TreeSitter.parent(arg)
        start = LibTreeSitter.ts_node_start_byte(arg)
        Noir::TreeSitter.each_named_arg(args) do |sibling|
          next unless LibTreeSitter.ts_node_start_byte(sibling) > start
          type = Noir::TreeSitter.node_type(sibling)
          partial = false if type == "interpreted_string_literal" || type == "raw_string_literal"
        end
      end
      path_expr_text(arg, source, values, partial: partial)
    end

    # Keep the spelling supplied by a partial wrapper template. Its readable
    # return is a candidate, even when the argument itself is a literal.
    private def path_expr_text(arg, source, values, partial : Bool = false) : String?
      text = string_expr_text(arg, source, values, partial: partial) || return
      uses_unread_wrapper?(arg, source, values) ? "#{text}#{HEURISTIC_PREFIX}" : text
    end

    # A group registration can sandwich a runtime name between two literal
    # path segments: g.PUT("/" + importer.Name() + "/upload", handler).
    # Keep both sides of that gap. The caller marks the incomplete read.
    private def path_with_dynamic_segment(arg, source, values) : String?
      return unless Noir::TreeSitter.node_type(arg) == "binary_expression"
      head = Noir::TreeSitter.field(arg, "left") || return
      tail = Noir::TreeSitter.field(arg, "right") || return
      return unless Noir::TreeSitter.node_type(head) == "binary_expression"
      prefix = Noir::TreeSitter.field(head, "left").try { |n| string_expr_text(n, source, values) }
      return unless prefix && prefix.starts_with?('/') && prefix.ends_with?('/')
      suffix = string_expr_text(tail, source, values)
      return unless suffix && suffix.starts_with?('/')
      gap = Noir::TreeSitter.field(head, "right") || return
      name = case Noir::TreeSitter.node_type(gap)
             when "identifier" then Noir::TreeSitter.node_text(gap, source)
             when "call_expression"
               if fn = Noir::TreeSitter.field(gap, "function")
                 call_basename(fn, source)
               end
             end
      "#{prefix}{#{name}}#{suffix}" if name && name.matches?(Noir::GoBinding::IDENT)
    end

    # Whether the path `route_path_text` read from `arg` is only its literal
    # tail. The strict read needs every operand and is the partial one
    # everywhere else, so it fails exactly where the tail was kept.
    private def unread_base?(arg : LibTreeSitter::TSNode, source : String, values : Hash(String, String)) : Bool
      string_expr_text(arg, source, values).nil?
    end

    # A wrapper may contribute its literal default while another return
    # adds a runtime prefix. Follow that evidence through path variables.
    private def uses_unread_wrapper?(expr : LibTreeSitter::TSNode, source : String, values : Hash(String, String)) : Bool
      return false unless values.has_key?(UNREAD_WRAPPERS)
      found = false
      Noir::TreeSitter.walk(expr) do |node|
        case Noir::TreeSitter.node_type(node)
        when "identifier"
          found = true if values.has_key?("#{UNREAD_PREFIX}#{Noir::TreeSitter.node_text(node, source)}")
        when "call_expression"
          if function = Noir::TreeSitter.field(node, "function")
            found = true if values.has_key?("#{UNREAD_PREFIX}#{call_basename(function, source)}()")
          end
        end
      end
      found
    end

    # The prefix of a group whose prefix argument `arg` the strict read
    # failed on: `UNREAD_PREFIX`, then the tail `route_path_text` keeps
    # under the same rules as a route path (`base+"/v1"` -> `/v1`; none for
    # `cfg.BasePath` or a name bound from a literal). Nil for a closure,
    # which is a scope (`r.Group(func(r chi.Router) {...})`), not a prefix.
    private def unread_group_prefix(arg : LibTreeSitter::TSNode?, source : String, values : Hash(String, String)) : String?
      return unless arg && Noir::TreeSitter.node_type(arg) != "func_literal"
      "#{UNREAD_PREFIX}#{route_path_text(arg, source, values)}"
    end

    # No operand of the `+` chain resolves: one runtime value, not a
    # literal with a gap in it.
    private def unresolved_operand?(node : LibTreeSitter::TSNode, source : String, values : Hash(String, String), depth : Int32) : Bool
      return false if depth > Noir::TreeSitter::MAX_AST_DEPTH
      case Noir::TreeSitter.node_type(node)
      when "binary_expression"
        left = Noir::TreeSitter.field(node, "left")
        right = Noir::TreeSitter.field(node, "right")
        !!(left && right && unresolved_operand?(left, source, values, depth + 1) && unresolved_operand?(right, source, values, depth + 1))
      when "parenthesized_expression"
        child = Noir::TreeSitter.first_named_child(node)
        child ? unresolved_operand?(child, source, values, depth + 1) : false
      when "identifier"
        name = Noir::TreeSitter.node_text(node, source)
        return false unless string_expr_text(node, source, values, depth + 1).nil?
        # A range variable shadows any same-named literal around it.
        return true if values.has_key?(LEXICAL_BINDINGS) && lexical_binding(node, name, source).try(&.range)
        !literal_bound?(node, name, source)
      else
        string_expr_text(node, source, values, depth + 1).nil?
      end
    end

    # Whether a scope around `node` binds `name` from an expression with a
    # string literal in it. Such a name is a path built here that did not
    # resolve, or one with two values, not a runtime base: gitea's
    # `packageId := "/<id:(@" + npm_module.RegexpNamePart + ...` in
    # `g.MatchPath("GET", packageId+"/<version>", ...)` would otherwise
    # report `/<version>` for `/<id>/<version>`.
    private def literal_bound?(node : LibTreeSitter::TSNode, name : String, source : String) : Bool
      scope = Noir::TreeSitter.parent(node)
      depth = 0
      while scope && depth < Noir::TreeSitter::MAX_AST_DEPTH
        Noir::TreeSitter.each_named_child(scope) do |stmt|
          case Noir::TreeSitter.node_type(stmt)
          when "short_var_declaration", "assignment_statement"
            left = Noir::TreeSitter.field(stmt, "left")
            right = Noir::TreeSitter.field(stmt, "right")
            return true if left && right && identifier_in?(left, name, source) && literal_operand_in?(right)
          when "var_declaration", "const_declaration"
            return true if literal_spec?(stmt, name, source)
          end
        end
        scope = Noir::TreeSitter.parent(scope)
        depth += 1
      end
      false
    end

    # A `var`/`const` spec for `name` whose value has a literal operand.
    private def literal_spec?(decl : LibTreeSitter::TSNode, name : String, source : String) : Bool
      Noir::TreeSitter.each_named_child(decl) do |spec|
        case Noir::TreeSitter.node_type(spec)
        when "var_spec", "const_spec"
          value = Noir::TreeSitter.field(spec, "value")
          return true if value && identifier_in?(spec, name, source) && literal_operand_in?(value)
        when "var_spec_list"
          return true if literal_spec?(spec, name, source)
        end
      end
      false
    end

    # A string literal among the `+` operands of an expression list, not
    # inside a call: `os.Getenv("BASE")` is still a runtime value.
    private def literal_operand_in?(list : LibTreeSitter::TSNode) : Bool
      Noir::TreeSitter.each_named_child(list) do |expr|
        return true if literal_operand?(expr, 0)
      end
      false
    end

    private def literal_operand?(node : LibTreeSitter::TSNode, depth : Int32) : Bool
      return false if depth > Noir::TreeSitter::MAX_AST_DEPTH
      case Noir::TreeSitter.node_type(node)
      when "interpreted_string_literal", "raw_string_literal"
        true
      when "binary_expression"
        left = Noir::TreeSitter.field(node, "left")
        right = Noir::TreeSitter.field(node, "right")
        !!((left && literal_operand?(left, depth + 1)) || (right && literal_operand?(right, depth + 1)))
      when "parenthesized_expression"
        child = Noir::TreeSitter.first_named_child(node)
        child ? literal_operand?(child, depth + 1) : false
      else
        false
      end
    end

    # `%s` / `%d` / `%v` / `%q` (optional flags and a numeric width) and
    # `%%`. A resolved argument is substituted; anything else becomes
    # `{name}` from the argument (`strings.ToLower(name)` → `{name}`,
    # `n.GetName()` → `{GetName}`). Formats with no `/` stay unresolved.
    private def sprintf_format(args : LibTreeSitter::TSNode, source : String, values : Hash(String, String), depth : Int32) : String?
      format_node = nil
      arg_nodes = [] of LibTreeSitter::TSNode
      Noir::TreeSitter.each_named_arg(args) do |arg|
        if format_node.nil?
          format_node = arg
        else
          arg_nodes << arg
        end
      end
      return unless format_node
      format = string_expr_text(format_node, source, values, depth + 1)
      return unless format && format.includes?('/')
      seen = Hash(String, Int32).new
      slot = 0
      i = 0
      String.build do |io|
        while i < format.bytesize
          if format.byte_at(i) != 37_u8
            j = i
            while j < format.bytesize && format.byte_at(j) != 37_u8
              j += 1
            end
            io << format.byte_slice(i, j - i)
            i = j
            next
          end
          if i + 1 < format.bytesize && format.byte_at(i + 1) == 37_u8
            io << '%'
            i += 2
            next
          end
          verb = format.byte_slice(i).match(SPRINTF_VERB)
          return unless verb
          node = arg_nodes[slot]?
          return unless node
          io << sprintf_slot(node, source, values, depth, seen)
          slot += 1
          i += verb[0].size
        end
      end
    end

    # One conversion, not an indexed `%[1]s` or a `*` width.
    # `U` sits at the end of the class: next to `e` it spells a word the
    # spell checker rejects, and order inside a class does not matter.
    SPRINTF_VERB = /\A%[#+\- 0]*\d*(?:\.\d+)?[vTtbcdoOqxXeEfFgGspU]/

    private def sprintf_slot(node : LibTreeSitter::TSNode, source : String, values : Hash(String, String), depth : Int32, seen : Hash(String, Int32)) : String
      if text = string_expr_text(node, source, values, depth + 1)
        return text
      end
      case Noir::TreeSitter.node_type(node)
      when "int_literal", "float_literal", "imaginary_literal", "rune_literal"
        return Noir::TreeSitter.node_text(node, source)
      end
      name = safe_placeholder(placeholder_name(node, source))
      n = seen[name]?
      seen[name] = (n || 0) + 1
      "{#{n ? "#{name}#{n + 1}" : name}}#{UNREAD_PREFIX}"
    end

    # The identifier a dynamic segment is named for: the variable, the
    # selector's field, or the single argument of a wrapper call.
    private def placeholder_name(node : LibTreeSitter::TSNode, source : String, depth : Int32 = 0) : String
      return "param" if depth > 8
      case Noir::TreeSitter.node_type(node)
      when "identifier"
        Noir::TreeSitter.node_text(node, source)
      when "selector_expression"
        field = Noir::TreeSitter.field(node, "field")
        field ? Noir::TreeSitter.node_text(field, source) : "param"
      when "parenthesized_expression"
        child = Noir::TreeSitter.first_named_child(node)
        child ? placeholder_name(child, source, depth + 1) : "param"
      when "call_expression"
        function = Noir::TreeSitter.field(node, "function")
        call_args = Noir::TreeSitter.field(node, "arguments")
        return "param" unless function && call_args
        only = nil
        count = 0
        Noir::TreeSitter.each_named_arg(call_args) do |arg|
          only = arg
          count += 1
        end
        if count == 1 && (arg = only)
          placeholder_name(arg, source, depth + 1)
        else
          call_basename(function, source)
        end
      else
        "param"
      end
    end

    private def call_basename(function : LibTreeSitter::TSNode, source : String) : String
      if Noir::TreeSitter.node_type(function) == "selector_expression"
        field = Noir::TreeSitter.field(function, "field")
        return Noir::TreeSitter.node_text(field, source) if field
      end
      Noir::TreeSitter.node_text(function, source).split('.').last
    end

    private def safe_placeholder(name : String) : String
      name.matches?(/\A[A-Za-z_][A-Za-z0-9_]*\z/) ? name : "param"
    end

    # Stands for a wrapper's argument in its seeded template.
    UNREAD_WRAPPERS = "\u{FDD0}wrappers"
    WRAPPER_ARG     = "\u0000"

    # A `func [(recv)] Name(p string) string {` head: the only shape
    # `extract_string_exports` reads as a wrapper.
    WRAPPER_SIGNATURE = /\bfunc\b[^\n{]*\(\s*\w+\s+string\s*\)\s*string\s*\{/

    # An exported name bound to a string literal at a line start: the gate
    # for an exported string constant.
    EXPORTED_STRING_CONST = /^\s*(?:const\s+)?[A-Z]\w*\s*(?:string\s*)?=\s*["`]/m

    # What this file lets other files resolve a path expression through:
    # `pkg.Name` for each exported top-level string constant, and `Name()`
    # for each function or method taking one string and returning a string,
    # mapped to the template its returns build from the argument
    # (`return res` -> `WRAPPER_ARG`, `return "/api" + p` -> `/api` +
    # `WRAPPER_ARG`). A return not computable from the argument and the
    # file's constants (`return c.BasePath() + res`) is skipped, so a
    # wrapper that only adds a runtime-configured prefix reads as its
    # default. One whose computable returns disagree, or with none, maps to
    # nil, so the caller can drop a name defined both ways.
    def extract_string_exports(source : String) : Hash(String, String?)
      exports = Hash(String, String?).new
      Noir::TreeSitter.parse_go(source) do |root|
        values = collect_string_values(root, source)
        package = nil
        Noir::TreeSitter.each_named_child(root) do |decl|
          case Noir::TreeSitter.node_type(decl)
          when "package_clause"
            package = Noir::TreeSitter.first_named_child(decl).try { |n| Noir::TreeSitter.node_text(n, source) }
          when "const_declaration"
            next unless pkg = package
            Noir::TreeSitter.each_named_child(decl) do |spec|
              next unless Noir::TreeSitter.node_type(spec) == "const_spec"
              name = Noir::TreeSitter.field(spec, "name")
              value = Noir::TreeSitter.field(spec, "value").try { |v| Noir::TreeSitter.first_named_child(v) }
              next unless name && value
              text = Noir::TreeSitter.node_text(name, source)
              next unless text[0]?.try(&.uppercase?)
              if literal = string_expr_text(value, source, values)
                exports["#{pkg}.#{text}"] = literal
              end
            end
          when "function_declaration", "method_declaration"
            name = Noir::TreeSitter.field(decl, "name")
            body = Noir::TreeSitter.field(decl, "body")
            next unless name && body && (param = sole_string_param(decl, source))
            key = "#{Noir::TreeSitter.node_text(name, source)}()"
            template, incomplete = wrapper_template(body, source, values.merge({param => WRAPPER_ARG}))
            exports[key] = template
            exports["#{UNREAD_PREFIX}#{key}"] = "" if template && incomplete
          end
        end
      end
      exports
    end

    # The name of `decl`'s only parameter when it is a `string` and the
    # result is a single `string`.
    private def sole_string_param(decl : LibTreeSitter::TSNode, source : String) : String?
      result = Noir::TreeSitter.field(decl, "result")
      params = Noir::TreeSitter.field(decl, "parameters")
      return unless result && params && Noir::TreeSitter.node_text(result, source) == "string"
      found = nil
      count = 0
      Noir::TreeSitter.each_named_child(params) do |param|
        count += 1
        type = Noir::TreeSitter.field(param, "type")
        names = 0
        Noir::TreeSitter.each_named_child(param) { |child| names += 1 if Noir::TreeSitter.node_type(child) == "identifier" }
        if type && names == 1 && Noir::TreeSitter.node_text(type, source) == "string"
          found = Noir::TreeSitter.field(param, "name").try { |n| Noir::TreeSitter.node_text(n, source) }
        end
      end
      count == 1 ? found : nil
    end

    private def wrapper_template(body : LibTreeSitter::TSNode, source : String, values : Hash(String, String)) : Tuple(String?, Bool)
      templates = Set(String).new
      incomplete = false
      each_return_value(body) do |expr|
        text = string_expr_text(expr, source, values)
        if text && text.count(WRAPPER_ARG) == 1
          templates << text
        else
          incomplete = true
        end
      end
      {templates.size == 1 ? templates.first : nil, incomplete}
    end

    # The single returned expression of every `return` in `node`, closures
    # left out.
    private def each_return_value(node : LibTreeSitter::TSNode, depth : Int32 = 0, &block : LibTreeSitter::TSNode ->)
      return if depth > Noir::TreeSitter::MAX_AST_DEPTH
      Noir::TreeSitter.each_named_child(node) do |child|
        case Noir::TreeSitter.node_type(child)
        when "func_literal"
          next
        when "return_statement"
          list = Noir::TreeSitter.first_named_child(child)
          next unless list
          count = 0
          Noir::TreeSitter.each_named_child(list) { count += 1 }
          next unless count == 1
          Noir::TreeSitter.first_named_child(list).try { |expr| block.call(expr) }
        else
          each_return_value(child, depth + 1, &block)
        end
      end
    end

    # Tree-sitter splits string literals into quote and content nodes. Interpreted
    # literals (`"foo"`) expose an `interpreted_string_literal_content`
    # named child; raw literals (`` `foo` ``) keep their contents as the
    # whole node text minus the backticks. We concatenate content children
    # for interpreted literals (decoding their `escape_sequence` children,
    # so `"[\\_\\-]"` is the `[\_\-]` Go builds) and strip backticks for
    # raw literals.
    private def decode_string_literal(node : LibTreeSitter::TSNode, source : String) : String
      case Noir::TreeSitter.node_type(node)
      when "interpreted_string_literal"
        buf = String.build do |io|
          Noir::TreeSitter.each_named_child(node) do |child|
            case Noir::TreeSitter.node_type(child)
            when "interpreted_string_literal_content"
              io << Noir::TreeSitter.node_text(child, source)
            when "escape_sequence"
              decode_escape(Noir::TreeSitter.node_text(child, source), io)
            end
          end
        end
        buf
      when "raw_string_literal"
        text = Noir::TreeSitter.node_text(node, source)
        text.starts_with?('`') && text.ends_with?('`') ? text[1..-2] : text
      else
        ""
      end
    end

    GO_SIMPLE_ESCAPES = {'n' => "\n", 't' => "\t", 'r' => "\r", 'a' => "\a", 'b' => "\b", 'f' => "\f", 'v' => "\v"}

    # Writes what one Go escape sequence (`\\`, `\"`, `\n`, `\x41`, `\u00e9`)
    # stands for to `io`. `\xNN` and octal escapes are single bytes, as in Go
    # (`"\xc3\xa9"` is `é`); `\u`/`\U` are code points.
    private def decode_escape(text : String, io : IO)
      kind = text[1]?
      if kind.nil?
        io << text
      elsif simple = GO_SIMPLE_ESCAPES[kind]?
        io << simple
      elsif kind == 'x' || kind.ascii_number?
        byte = kind == 'x' ? text[2..].to_u8?(16) : text[1..].to_u8?(8)
        byte ? io.write_byte(byte) : (io << text)
      elsif kind == 'u' || kind == 'U'
        code = text[2..].to_i?(16)
        code && code <= 0x10FFFF && !(0xD800..0xDFFF).includes?(code) ? (io << code.chr) : (io << text)
      else
        io << text[1..] # `\\`, `\"`, `\'`
      end
    end

    # An HTTP method written as a string literal ("POST"), a selector expression
    # like `http.MethodGet` or `echo.GET`, or an identifier — including a
    # dot-imported `MethodQuery` constant; collapses to the bare upper-cased
    # verb. Shared across Go extractors.
    private def decode_method_token(node : LibTreeSitter::TSNode, source : String) : String
      target = node
      if Noir::TreeSitter.node_type(target) == "literal_element"
        if child = Noir::TreeSitter.first_named_child(target)
          target = child
        end
      end

      case Noir::TreeSitter.node_type(target)
      when "interpreted_string_literal", "raw_string_literal"
        decode_string_literal(target, source).upcase
      when "selector_expression"
        text = Noir::TreeSitter.node_text(target, source)
        if idx = text.index("Method")
          text[(idx + "Method".size)..].upcase
        else
          field = Noir::TreeSitter.field(target, "field")
          ftext = field ? Noir::TreeSitter.node_text(field, source).upcase : text.split('.').last.upcase
          if ALLOWED_HTTP_METHODS.includes?(ftext) || HTTP_VERB_METHODS.includes?(ftext)
            ftext
          else
            ""
          end
        end
      when "identifier"
        text = Noir::TreeSitter.node_text(target, source)
        stripped = text.starts_with?("Method") ? text["Method".size..] : text
        id_text = stripped.upcase
        if ALLOWED_HTTP_METHODS.includes?(id_text) || HTTP_VERB_METHODS.includes?(id_text)
          id_text
        else
          ""
        end
      else
        ""
      end
    end

    # Join a group prefix and a route path with exactly one `/` separator,
    # mirroring `GoRouteExtractor#extract_route_path`. Gin accepts paths
    # without a leading `/` under a group, so this also handles that case.
    # An empty path is the group's own path (`api.GET("", h)` serves
    # `/api`, not `/api/`): gin, Echo and Fiber all join it that way.
    # An unread prefix on either side stays in front (`UNREAD_PREFIX`).
    def group_join(prefix : String, path : String) : String
      if prefix.includes?(UNREAD_PREFIX) || path.includes?(UNREAD_PREFIX)
        return "#{UNREAD_PREFIX}#{group_join(prefix.delete(UNREAD_PREFIX), path.delete(UNREAD_PREFIX))}"
      end
      if prefix.includes?(HEURISTIC_PREFIX) || path.includes?(HEURISTIC_PREFIX)
        return "#{group_join(prefix.delete(HEURISTIC_PREFIX), path.delete(HEURISTIC_PREFIX))}#{HEURISTIC_PREFIX}"
      end
      return prefix if path.empty? && !prefix.empty?
      "#{prefix.rstrip('/')}/#{path.lstrip('/')}"
    end

    # A receiver named like a non-router value (`client`, `config`) that the
    # file assigns from a route group (`client := api.Group("/client")`) is
    # that group.
    private def non_router_operand?(name : String, groups : Hash(String, String)) : Bool
      NON_ROUTER_OPERANDS.includes?(name) && !groups.has_key?(name)
    end
  end
end
