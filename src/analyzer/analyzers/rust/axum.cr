require "../../engines/rust_engine"
require "../../../ext/tree_sitter/tree_sitter"
require "../../../miniparsers/rust_callee_extractor_ts"

module Analyzer::Rust
  # Axum analyzer (tree-sitter port). Each `.rs` file is parsed once
  # with the vendored Rust grammar; route registrations are picked up
  # by walking `call_expression` nodes whose function is a
  # `field_expression` named `route`. Handler bodies are matched
  # against a same-file `function_item` index so callee extraction
  # shares the parsed tree instead of re-scanning the file with
  # regexes and a body-text wrapper.
  class Axum < RustEngine
    analyzer_for "rust_axum"

    PATH_SLOTS = {Noir::URLPath::COLON_IDENT, Noir::URLPath::BRACE_REST_IDENT, Noir::URLPath::SLASH_SPLAT_IDENT}

    # Only files inside a crate that depends on `axum`. See
    # `RustEngine#crate_dependencies` — without this every Rust analyzer
    # sees every `.rs` file in the scan.
    protected def crate_dependencies : Array(String)
      ["axum"]
    end

    alias UtoipaScopedKey = Tuple(String, String, String)
    alias UtoipaNestEdge = Tuple(UtoipaScopedKey, String)
    private record UtoipaRoute, leaf : String, mod : String?, prefix : String
    alias NestScopedKey = Tuple(String, String, String)
    private record NestEdge, child : NestScopedKey, prefix : String, local : Bool

    private class NestGraph
      getter edges = Hash(NestScopedKey, Array(NestEdge)).new
      getter factories = [] of Tuple(String, String)
      getter seen = Set(Tuple(String, String)).new
      getter returns = {} of Tuple(String, String) => String
      getter indexed = Set(String).new
    end

    alias HandlerContext = NamedTuple(params: Array(Param), callees: Array(Noir::RustCalleeExtractor::Entry), handler: Handler?)
    alias ByteRange = Tuple(Int32, Int32)
    private alias NestRanges = Array(Tuple(ByteRange, Array(String)))

    # Accept whitespace and comments before arguments, even across files.
    CROSS_NEST_EVIDENCE_RE = /\b(?:nest(?:_api_service)?|merge)\s*[(\/]/

    # Verbs accepted as the inner handler call (`get(...)`, `post(...)`,
    # …). Anything outside this set is treated as `GET` to match the
    # legacy fallback the regex analyzer used. `any` covers
    # `axum::routing::any(handler)` — a verb-agnostic registration
    # commonly used for WebSocket upgrades and reverse-proxy fallbacks.
    HTTP_VERBS = Set{"get", "post", "put", "delete", "patch", "head", "options", "trace", "connect", "any", "query"}

    # Generic services have no method filter. A tower-http filesystem
    # fallback has its own method check before it serves a file.
    SERVICE_METHOD = "ANY"

    # Only the single-threaded prefix pass writes factory summaries.
    @indexing_graph : NestGraph?

    # utoipa-axum routes handlers by attribute, not by a `.route()` call:
    # `#[utoipa::path(get, path = "/x")]` on the handler fn, then
    # `OpenApiRouter::new().routes(routes!(mod::handler))`. The router is
    # mounted with `.nest("/api/v1/x", mod_routes::create_routes())`, so the
    # real URL is the nest prefix + the attribute path. `analyze` builds a
    # `{base_path, module, handler_leaf} => [prefix]` index up front (resolving the
    # cross-file `.nest(prefix, fn())` chain through the `routes!()`
    # collectors); `analyze_file` then emits each `#[utoipa::path]` handler
    # at its composed URL.
    @utoipa_prefix : Hash(UtoipaScopedKey, Array(String))? = nil
    # Cross-file `.nest("/p", router_var)` where `let router_var = mod::fn()`
    # (or `.nest("/p", mod::fn())`) mounts a sub-router whose builder fn lives
    # in another file. Keyed `{base, module, fn_leaf} => [prefix]`; resolved in
    # `analyze` and consumed per-file so the mounted fn's own `.route()` calls
    # pick up the prefix instead of emitting at the root.
    @cross_nest_prefix : Hash(NestScopedKey, Array(String))? = nil
    @external_handler_context_cache = {} of String => HandlerContext
    @external_handler_miss_cache = Set(String).new
    @external_handler_context_cache_mutex = Mutex.new

    # Large handler files can contain several megabytes of unit tests.
    # Prepare only files selected for parsing and share them across passes.
    LARGE_SOURCE_BYTES = 512 * 1024
    @large_sources = {} of String => String
    @large_sources_mutex = Mutex.new

    protected def rust_source(file : String) : String
      production_source(file, super)
    end

    private def production_source(file : String, source : String) : String
      return source if source.bytesize < LARGE_SOURCE_BYTES
      cached = @large_sources_mutex.synchronize { @large_sources[file]? }
      return cached if cached
      return source unless source.includes?("#[cfg(test)]")
      reduced = Noir::RustCfg.without_test_modules(source)
      @large_sources_mutex.synchronize { @large_sources[file] ||= reduced }
    end

    private alias PrefixInput = Tuple(String, Bool, Bool)
    @registration_files : Array(String)?
    @deferred_index : Array(PrefixInput)?

    protected def indexed_scan_files : Array(String)?
      @registration_files || super
    end

    def analyze
      # Classify each file once. A module can mount other routers without
      # registering handlers itself, so the two candidate lists differ.
      registrations = [] of String
      indexes = [] of PrefixInput
      accepted_rust_files.each do |path|
        source = read_file_content(path)
        registrations << path if source.matches?(ROUTE_EVIDENCE_RE)
        cross_nest = source.matches?(CROSS_NEST_EVIDENCE_RE)
        utoipa = source.matches?(UTOIPA_INDEX_EVIDENCE_RE)
        indexes << {path, cross_nest, utoipa} if cross_nest || utoipa
      end
      @registration_files = registrations
      # If only one file contributes to both passes, build the indexes
      # inside its worker so parse_rust can borrow the same live tree.
      if indexes.size == 1 && registrations.size == 1 && registrations.first == indexes.first[0]
        @deferred_index = indexes
      else
        @utoipa_prefix, @cross_nest_prefix = build_cross_file_prefix_indexes(indexes)
      end
      @external_handler_context_cache_mutex.synchronize do
        @external_handler_context_cache.clear
        @external_handler_miss_cache.clear
      end
      super
    ensure
      @registration_files = nil
      @deferred_index = nil
      @large_sources.clear
    end

    ROUTE_EVIDENCE_RE = /(?:\b(?:route|api_route(?:_with)?|route_service|nest_service|fallback(?:_service)?)\s*[(\/]|RouteBuilder|RouterBuilder|utoipa::path)/

    # Skip parsing when only a Rustdoc example or a raw template mentions routes.
    private def evidence_view(source : String) : String?
      return if source.bytesize < 32 * 1024 && !source.includes?("cfg") && !source.includes?("//!") && !source.includes?("r#")
      Noir::RustCodeView.byte_view(source)
    end

    # A cheap raw match can come from documentation, a string, or an
    # entire cfg(test) module. Reuse the byte-aligned view for cfg offsets.
    private def active_evidence?(code : String, pattern : Regex, regions : Array(ByteRange)) : Bool
      return code.matches?(pattern) if regions.empty?
      code.scan(pattern) do |match|
        return true unless Noir::RustCfg.region_contains_byte?(match.byte_begin, regions)
      end
      false
    end

    def analyze_file(path : String) : Array(Endpoint)
      endpoints = [] of Endpoint
      source = read_file_content(path)
      # Direct analyze_file calls have not passed through the project filter.
      return endpoints unless @registration_files || source.matches?(ROUTE_EVIDENCE_RE)
      source = production_source(path, source)
      code = evidence_view(source)
      test_regions = Noir::RustCfg.test_regions(source, code)
      return endpoints if code && !active_evidence?(code, ROUTE_EVIDENCE_RE, test_regions)
      include_callee = callees_needed?

      Noir::TreeSitter.parse_rust(source) do |root|
        if deferred = @deferred_index
          @utoipa_prefix, @cross_nest_prefix = build_cross_file_prefix_indexes(deferred, source)
        end
        function_index = build_function_index(root, source, test_regions)
        handler_context_cache = {} of String => HandlerContext
        local_handlers = {} of Tuple(Int32, String) => LibTreeSitter::TSNode
        # Collect mount arguments during the function walk. Only resolve
        # them once we know which factory names are ambiguous.
        mounts = [] of MountTarget if active_evidence?(code || source, CROSS_NEST_EVIDENCE_RE, test_regions)
        bindings = RouterBindings.new(source, test_regions, function_index)
        router_functions, ambiguous = build_router_function_index(root, source, path, test_regions, local_handlers, mounts, bindings)
        mounts = nil if mounts.try(&.empty?)
        forwarders = route_forwarders(function_index, source, ambiguous)
        merged_router_names = Set(String).new
        if mounts
          mounted_router_names, mounted_router_ranges = collect_router_mounts(mounts, source, path, bindings, ambiguous, merged_router_names)
        else
          mounted_router_names = Set(String).new
          mounted_router_ranges = [] of ByteRange
        end

        # Cross-file nest: a router-builder fn DEFINED in this file is mounted
        # under a path prefix by a `.nest("/p", var=mod::fn())` in another
        # file. Seed it into the same mount machinery (skip its root emission,
        # queue it with the external prefix) so its `.route()` calls compose
        # the prefix exactly like a same-file nested router. Skip duplicate
        # declarations within a scope: the queue can only replay one body.
        # Marked mounted before the nested-prefix pass, so that pass does not
        # also read the fn's body at the root and record its sub-routers there.
        cross_nest = file_cross_nest_prefixes(path)
        relocated = {} of String => Array(String)
        cross_nest.each do |fn_name, prefixes|
          next unless router_functions.has_key?(fn_name)
          next if ambiguous.includes?(fn_name)
          mounted_router_names.add(fn_name)
          relocated[fn_name] = prefixes
        end
        # Inline values are expanded by the builder walk itself. Only
        # named factories need a separate pass to seed the replay queue.
        nested_router_prefixes = if mounts && !mounted_router_names.empty?
                                   collect_nested_router_prefixes(root, source, path, test_regions, "", mounted_router_names, bindings, mounted_router_ranges, merged_router_names)
                                 else
                                   {} of String => Array(String)
                                 end
        relocated.each do |fn_name, prefixes|
          bucket = (nested_router_prefixes[fn_name] ||= [] of String)
          prefixes.each { |p| bucket << p unless bucket.includes?(p) }
        end

        emit = ->(node : LibTreeSitter::TSNode, prefix : String) do
          if route = extract_route(node, source, path, bindings, router_functions)
            path_str, handlers = route
            path_str = nest_join(prefix, path_str) unless prefix.empty?
            handlers.each do |raw_verb, handler_name|
              # `axum::routing::any(handler)` and service mounts emit
              # the verb "ANY" — fan out into the canonical seven so
              # SARIF / Postman / OpenAPI consumers see real HTTP
              # methods rather than a non-HTTP "ANY" string.
              RustEngine.fan_out_verbs(raw_verb).each do |verb|
                details = Details.new(PathInfo.new(path, call_line(node)))
                endpoint = Endpoint.new(path_str, verb, details)
                Noir::URLPath.add_params(endpoint, path_str, *PATH_SLOTS)

                if handler_name
                  if local = local_handler_at(node, handler_name, local_handlers)
                    context = handler_context_for_function(local, source, path, include_callee)
                    endpoint.handler = attach_cached_handler_context(endpoint, context)
                  else
                    name = handler_name
                    if bindings.inline_modules? && (qualified = inline_reference(node, name, source, bindings.immutable)) && function_index.has_key?(qualified)
                      name = qualified
                    end
                    endpoint.handler = attach_handler_context(endpoint, function_index, source, path, name, include_callee, handler_context_cache)
                  end
                end

                endpoints << endpoint
              end
            end
          end
          nil
        end
        walk_router_builders(root, source, path, "", test_regions, mounted_router_names, bindings, mounted_router_ranges, forwarders, &emit)

        processed_mounts = Set(String).new
        mount_queue = [] of Tuple(String, String)
        nested_router_prefixes.each do |router_name, prefixes|
          prefixes.each { |prefix| mount_queue << {router_name, prefix} }
        end

        mount_index = 0
        # Defensive bound: a router graph with a cycle (or a bare-name
        # collision that resolves a nested mount back to its own builder)
        # would otherwise grow the queue forever with an ever-deeper prefix.
        # Real router trees are tiny; this cap only trips on pathological
        # input and keeps the analyzer from hanging.
        mount_limit = 5000
        while mount_index < mount_queue.size && mount_index < mount_limit
          router_name, prefix = mount_queue[mount_index]
          mount_index += 1

          mount_key = "#{router_name}\0#{prefix}"
          next if processed_mounts.includes?(mount_key)
          processed_mounts.add(mount_key)

          router_function = router_functions[router_name]?
          next unless router_function

          walk_router_builders(router_function, source, path, prefix, test_regions, Set(String).new, bindings, mounted_router_ranges, forwarders, &emit)

          next unless mounts
          collect_nested_router_prefixes(router_function, source, path, test_regions, prefix, Set(String).new, bindings, mounted_router_ranges, merged_router_names).each do |nested_name, prefixes|
            # A router whose body nests another router resolved (by bare name)
            # back to itself — e.g. `user_routes::create_routes` nesting
            # `token_routes::create_routes`, both leaf `create_routes` — would
            # re-queue itself at an ever-deeper prefix. Such a same-name
            # self-mount can't be told apart from a true cycle, so skip it;
            # the distinct sub-router is still covered by the utoipa index.
            next if nested_name == router_name
            prefixes.each do |nested_prefix|
              nested_key = "#{nested_name}\0#{nested_prefix}"
              mount_queue << {nested_name, nested_prefix} unless processed_mounts.includes?(nested_key)
            end
          end
        end

        # utoipa-axum `#[utoipa::path(...)]` attribute handlers (registered
        # via `routes!()`, not `.route()`), composed with their OpenApiRouter
        # nest prefix.
        if source.includes?("utoipa::path")
          collect_utoipa_endpoints(root, source, path, test_regions, include_callee, handler_context_cache, endpoints)
        end
      end

      endpoints
    end

    # Field-call names whose extracted shape `extract_route` knows
    # how to read. `route_service`, `nest_service`, and the two
    # `fallback*` variants surface in roughly half of all real-world
    # axum apps (static-file mounts, SPA fallbacks, websocket upgrades).
    ROUTER_EMIT_NAMES = Set{
      "route", "route_service", "nest_service", "fallback", "fallback_service",
      # aide's `ApiRouter` (OpenAPI companion, used by svix and many
      # axum apps) mirrors `.route` with `.api_route(path, mr)` and
      # `.api_route_with(path, mr, transform_closure)`.
      "api_route", "api_route_with",
    }

    BUILDER_ROUTE_EMIT_NAMES = Set{
      "get", "post", "put", "delete", "patch", "head", "options", "any", "query",
      "unauthenticated_get", "unauthenticated_post", "unauthenticated_put",
      "unauthenticated_delete", "unauthenticated_patch", "unauthenticated_head",
      "unauthenticated_options", "unauthenticated_any", "unauthenticated_query",
    }

    # Some apps keep each handler next to a call to a tiny local helper.
    # Verify that both arguments reach Router::new().route unchanged. A
    # function named "route" alone does not establish an HTTP registration.
    private def route_forwarders(index : Hash(String, LibTreeSitter::TSNode), source : String,
                                 ambiguous : Set(String)) : Set(String)
      names = Set(String).new
      return names unless source.includes?("MethodRouter")
      index.each do |name, function|
        next if name.includes?("::") || ambiguous.includes?(name)
        params = Noir::TreeSitter.field(function, "parameters")
        body = Noir::TreeSitter.field(function, "body")
        next unless params && body
        args = named_children(params)
        next unless args.size == 2
        type = Noir::TreeSitter.field(args[1], "type")
        next unless type && Noir::TreeSitter.node_text(type, source).matches?(/(?:^|::)MethodRouter\b/)
        call = block_tail_expression(body)
        next unless call && field_call_name(call, source) == "route"
        receiver = chain_receiver(call)
        next unless receiver && Noir::TreeSitter.node_text(receiver, source).matches?(/(?:^|::)Router::new\(\)$/)
        passed = named_arguments(call)
        next unless passed.size == 2
        forwarded = args.each_with_index.all? do |arg, i|
          pattern = Noir::TreeSitter.field(arg, "pattern")
          pattern && Noir::TreeSitter.node_text(pattern, source) == Noir::TreeSitter.node_text(passed[i], source)
        end
        names << name if forwarded
      end
      names
    end

    private def forwarded_route?(call : LibTreeSitter::TSNode, source : String,
                                 names : Set(String), bindings : Noir::RustBindings) : Bool
      return false if names.empty?
      fn = Noir::TreeSitter.field(call, "function")
      return false unless fn && Noir::TreeSitter.rust_node_type(fn) == "identifier"
      names.includes?(Noir::TreeSitter.node_text(fn, source)) && bindings.lookup(fn).nil?
    end

    private def router_emit?(call : LibTreeSitter::TSNode, source : String) : Bool
      name = field_call_name(call, source)
      return false unless name
      # `fallback`/`fallback_service` are common method names on non-router
      # types and emit a path-less `/*`; require a plausibly-router receiver to
      # avoid phantom endpoints from e.g. `Config{..}.fallback(handler)`.
      if name == "fallback" || name == "fallback_service"
        return router_chain_receiver?(call, source)
      end
      return true if ROUTER_EMIT_NAMES.includes?(name)
      BUILDER_ROUTE_EMIT_NAMES.includes?(name) && route_builder_receiver?(call, source)
    end

    # Conservative receiver check: reject only clearly-non-router receivers
    # (struct literals, arrays, scalar literals); accept router variables,
    # fields, self, and any call chain (real routers are `Router::new()...` or a
    # router variable, so this keeps zero false negatives on those forms).
    private def router_chain_receiver?(call : LibTreeSitter::TSNode, source : String) : Bool
      fn = Noir::TreeSitter.field(call, "function")
      return false unless fn && Noir::TreeSitter.rust_node_type(fn) == "field_expression"
      recv = Noir::TreeSitter.field(fn, "value")
      return false unless recv
      case Noir::TreeSitter.rust_node_type(recv)
      when "struct_expression", "array_expression",
           "integer_literal", "float_literal", "string_literal", "raw_string_literal",
           "boolean_literal", "char_literal", "unit_expression"
        false
      else
        true
      end
    end

    # Walks Axum router builder chains with an active path prefix.
    # This keeps ordinary chained `.route(...)` behaviour while also
    # applying `.nest("/api", Router::new().route(...))` prefixes to
    # inline nested routers instead of emitting those inner routes at
    # the root.
    #
    # Driven by an explicit stack, not recursion: one frame per chained
    # call overflowed the fiber stack on a few thousand `.route()` calls.
    # Work is pushed in reverse so it pops in the old recursive order.
    private def walk_router_builders(node : LibTreeSitter::TSNode,
                                     source : String, path : String,
                                     prefix : String,
                                     test_regions : Array(Tuple(Int32, Int32)),
                                     mounted_router_names : Set(String),
                                     bindings : RouterBindings,
                                     skip_ranges : Array(ByteRange),
                                     forwarders : Set(String),
                                     &block : LibTreeSitter::TSNode, String ->)
      # Let initializers entered through a nest or merge and not yet
      # finished; their `leaving` marker pops once the subtree is done.
      resolving = Set(Int32).new
      # Expand shared initializers once per prefix across multiple merges.
      expanded = Set(Tuple(Int32, String)).new
      stack = [{node, prefix, skip_ranges, nil.as(Int32?), false}]
      while item = stack.pop?
        node, prefix, skip_ranges, binding, leaving = item
        if binding
          if leaving
            resolving.delete(binding)
            next
          end
          resolving.add(binding)
          stack << {node, prefix, skip_ranges, binding, true}
        end

        next if node_inside_byte_ranges?(node, skip_ranges) || RustEngine.inside_test_region?(node, test_regions)

        kind = Noir::TreeSitter.rust_node_type(node)
        next if kind == "token_tree" && !Noir::TreeSitter.node_has_error?(node)
        if prefix.empty? && kind == "function_item"
          if name = router_function_name(node, source)
            next if mounted_router_names.includes?(name)
          end
        end

        if kind == "call_expression"
          receiver = chain_receiver(node)

          # `.route`, `.route_service`, `.nest_service`, and
          # `.fallback` / `.fallback_service` all register endpoints;
          # `extract_route` knows how to read each shape and returns
          # `nil` for anything else. Treating them uniformly here keeps
          # the receiver-chain walk single-pass.
          if router_emit?(node, source) || forwarded_route?(node, source, forwarders, bindings)
            block.call(node, prefix)
            stack << {receiver, prefix, skip_ranges, nil, false} if receiver
            next
          end

          if mount = extract_mount_call(node, source, path, bindings)
            nest_prefix, nested_router = mount
            mount_targets(nested_router, nest_prefix, source, path, bindings).each do |relative, resolved_router|
              next if bindings.forwarded.includes?(node_byte_range(resolved_router))
              resolved_byte = LibTreeSitter.ts_node_start_byte(resolved_router).to_i
              # A let initializer reached by name is entered at most once per
              # path: `api` nesting `admin` nesting `api` is a binding cycle.
              nested_binding = resolved_byte == LibTreeSitter.ts_node_start_byte(nested_router).to_i ? nil : resolved_byte
              mounted_prefix = relative ? nest_join(prefix, relative) : prefix
              if !nested_binding || (!resolving.includes?(nested_binding) && expanded.add?({nested_binding, mounted_prefix}))
                stack << {resolved_router, mounted_prefix, [] of ByteRange, nested_binding, false}
              end
            end
            stack << {receiver, prefix, skip_ranges, nil, false} if receiver
            next
          end
        end

        push_named_children_reversed(stack, node) { |child| {child, prefix, skip_ranges, nil.as(Int32?), false} }
      end
    end

    # `recv` of a method call `recv.name(..)`, or nil for any other node.
    private def chain_receiver(call : LibTreeSitter::TSNode) : LibTreeSitter::TSNode?
      function = Noir::TreeSitter.field(call, "function")
      return unless function && Noir::TreeSitter.rust_node_type(function) == "field_expression"
      Noir::TreeSitter.field(function, "value")
    end

    # Push one work item per named child of `node` so the first child pops
    # first.
    private def push_named_children_reversed(stack : Array(T), node : LibTreeSitter::TSNode, & : LibTreeSitter::TSNode -> T) forall T
      mark = stack.size
      Noir::TreeSitter.each_named_child(node) { |child| stack << yield child }
      i, j = mark, stack.size - 1
      while i < j
        stack.swap(i, j)
        i += 1
        j -= 1
      end
    end

    # A merge mounts at the current prefix (nil), while nest adds a path.
    NEST_NAMES = Set{"nest", "nest_api_service"}

    private def extract_mount_call(call : LibTreeSitter::TSNode,
                                   source : String, path : String, bindings : RouterBindings? = nil) : Tuple(String?, LibTreeSitter::TSNode)?
      name = field_call_name(call, source) || return
      if name == "merge"
        arg = named_arguments(call).first? || return
        return {nil, arg}
      end
      return unless NEST_NAMES.includes?(name)
      args = named_arguments(call)
      return unless args.size >= 2
      prefix = mount_path(args[0], source, path, bindings) || return
      {prefix, args[1]}
    end

    private def mount_path(node : RouterNode, source : String, path : String, bindings : RouterBindings?) : String?
      if bindings && Noir::TreeSitter.rust_node_type(node) == "identifier"
        return bindings.mount_prefix(node) { resolve_rust_str(node, source, path) || local_mount_literal(node, source) }
      end
      resolve_rust_str(node, source, path) || local_mount_literal(node, source)
    end

    # A function-local path constant is invisible to file-level lookup.
    # Only accept literals from the immediate block, never an outer alias.
    private def local_mount_literal(node : RouterNode, source : String) : String?
      return unless Noir::TreeSitter.rust_node_type(node) == "identifier"
      name = Noir::TreeSitter.node_text(node, source)
      while parent = Noir::TreeSitter.parent(node)
        node = parent
        next unless Noir::TreeSitter.rust_node_type(node) == "block"
        imports = Noir::RustUseImports.parse(node, source)
        return if imports.names.has_key?(name) || imports.ambiguous.includes?(name)
        value = imports.consts[name]? || return
        return value.text.presence unless value.alias
        return
      end
    end

    private def collect_router_mounts(mounts : Array(MountTarget),
                                      source : String, path : String,
                                      bindings : RouterBindings,
                                      ambiguous : Set(String),
                                      merged : Set(String)) : Tuple(Set(String), Array(ByteRange))
      names = Set(String).new
      ranges = [] of ByteRange

      mounts.each do |prefix, arg|
        mount_targets(arg, prefix, source, path, bindings).each do |relative, router|
          ranges << node_byte_range(router) unless router == arg
          name = local_router_function_call_name(router, source, bindings) || next
          unless relative
            # A merged function defined twice cannot be queued by bare name.
            next if ambiguous.includes?(name)
            merged.add(name)
          end
          names.add(name)
        end
      end
      ranges.concat(bindings.discarded)

      # AST spans are disjoint or contained. Keep only the outermost spans
      # so both builder walks can check membership by binary search.
      outer = [] of ByteRange
      ranges.sort_by! { |s, e| {s, -e} }.each do |span|
        outer << span if outer.empty? || span[0] >= outer.last[1]
      end
      {names, outer}
    end

    private def collect_nested_router_prefixes(root : LibTreeSitter::TSNode,
                                               source : String, path : String,
                                               test_regions : Array(Tuple(Int32, Int32)),
                                               active_prefix : String,
                                               skip_function_names : Set(String),
                                               bindings : RouterBindings,
                                               skip_ranges : Array(ByteRange),
                                               merged_router_names : Set(String)) : Hash(String, Array(String))
      prefixes = {} of String => Array(String)
      collect_nested_router_prefixes(root, source, path, test_regions, active_prefix, skip_function_names, bindings, skip_ranges, merged_router_names, prefixes)
      prefixes
    end

    # Explicit-stack walk for the same reason as `walk_router_builders`;
    # items are pushed in reverse so they pop in the old recursive order.
    private def collect_nested_router_prefixes(node : LibTreeSitter::TSNode,
                                               source : String, path : String,
                                               test_regions : Array(Tuple(Int32, Int32)),
                                               active_prefix : String,
                                               skip_function_names : Set(String),
                                               bindings : RouterBindings,
                                               skip_ranges : Array(ByteRange),
                                               merged_router_names : Set(String),
                                               prefixes : Hash(String, Array(String)))
      resolving = Set(Int32).new
      # Expand shared initializers once per prefix across multiple merges.
      expanded = Set(Tuple(Int32, String)).new
      stack = [{node, active_prefix, skip_ranges, nil.as(Int32?), false}]
      while item = stack.pop?
        node, active_prefix, skip_ranges, binding, leaving = item
        if binding
          if leaving
            resolving.delete(binding)
            next
          end
          resolving.add(binding)
          stack << {node, active_prefix, skip_ranges, binding, true}
        end

        # A let initializer nested by name is read through its mount, not
        # again by plain descent at the enclosing prefix.
        next if node_inside_byte_ranges?(node, skip_ranges) || RustEngine.inside_test_region?(node, test_regions)

        kind = Noir::TreeSitter.rust_node_type(node)
        next if kind == "token_tree" && !Noir::TreeSitter.node_has_error?(node)
        if kind == "function_item"
          if name = router_function_name(node, source)
            next if skip_function_names.includes?(name)
          end
        end

        if kind == "call_expression"
          receiver = chain_receiver(node)

          if mount = extract_mount_call(node, source, path, bindings)
            nest_prefix, nested_router = mount
            stack << {receiver, active_prefix, skip_ranges, nil, false} if receiver
            mount_targets(nested_router, nest_prefix, source, path, bindings).each do |relative, resolved_router|
              mounted_prefix = relative ? nest_join(active_prefix, relative) : active_prefix
              router_name = local_router_function_call_name(resolved_router, source, bindings)
              if router_name && (relative || merged_router_names.includes?(router_name))
                entries = prefixes[router_name] ||= [] of String
                entries << mounted_prefix unless entries.includes?(mounted_prefix)
              elsif !bindings.forwarded.includes?(node_byte_range(resolved_router))
                resolved_byte = LibTreeSitter.ts_node_start_byte(resolved_router).to_i
                nested_binding = resolved_byte == LibTreeSitter.ts_node_start_byte(nested_router).to_i ? nil : resolved_byte
                if !nested_binding || (!resolving.includes?(nested_binding) && expanded.add?({nested_binding, mounted_prefix}))
                  stack << {resolved_router, mounted_prefix, [] of ByteRange, nested_binding, false}
                end
              end
            end
            next
          end
        end

        push_named_children_reversed(stack, node) { |child| {child, active_prefix, skip_ranges, nil.as(Int32?), false} }
      end
    end

    private def local_router_function_call_name(node : RouterNode, source : String, bindings : RouterBindings) : String?
      call = innermost_router_call(node, source) || return
      fn = Noir::TreeSitter.field(call, "function") || return
      fn = unwrap_generic_function(fn)
      kind = Noir::TreeSitter.rust_node_type(fn)
      return unless kind == "identifier" || (bindings.inline_modules? && kind == "scoped_identifier")
      name = Noir::TreeSitter.node_text(fn, source)
      return name unless bindings.inline_modules?
      return if bindings.lookup(fn)
      inline_factory(fn, name, source, bindings)
    end

    private def inline_factory(fn : RouterNode, ref : String, source : String, bindings : RouterBindings) : String?
      functions = bindings.functions || return
      local = inline_reference(fn, ref, source, bindings.immutable) || return
      return local if functions.has_key?(local)
      if (imported = bindings.resolve_import(fn, ref)) && imported != ref
        qualified = inline_reference(fn, imported, source, bindings.immutable) || return
        return qualified if functions.has_key?(qualified)
      end
      # Block-local functions are not in the top-level function index.
      ref if local == ref && !ref.includes?("::")
    end

    # Rust paths are relative to the enclosing module. Keep the full path
    # in the mount queue so sibling modules can both expose `router()`.
    private def inline_reference(node : RouterNode, ref : String, source : String, scopes : Noir::RustBindings? = nil) : String?
      return ref.lchop("crate::") if ref.starts_with?("crate::")
      modules = [] of String
      while parent = (scopes ? scopes.lexical_parent(node) : Noir::TreeSitter.parent(node))
        node = parent
        next unless Noir::TreeSitter.rust_node_type(node) == "mod_item"
        ident = Noir::TreeSitter.field(node, "name") || return
        modules << Noir::TreeSitter.node_text(ident, source)
      end
      modules.reverse!
      ref = ref.lchop("self::")
      while ref.starts_with?("super::")
        return unless modules.pop?
        ref = ref.lchop("super::")
      end
      return ref if modules.empty?
      modules.push(ref).join("::")
    end

    private def field_call_name(call : LibTreeSitter::TSNode, source : String) : String?
      fn_node = Noir::TreeSitter.field(call, "function")
      return unless fn_node && Noir::TreeSitter.rust_node_type(fn_node) == "field_expression"
      field = Noir::TreeSitter.field(fn_node, "field")
      field ? Noir::TreeSitter.node_text(field, source) : nil
    end

    private def route_builder_receiver?(call : LibTreeSitter::TSNode, source : String) : Bool
      fn_node = Noir::TreeSitter.field(call, "function")
      return false unless fn_node && Noir::TreeSitter.rust_node_type(fn_node) == "field_expression"

      receiver = Noir::TreeSitter.field(fn_node, "value")
      receiver ? route_builder_chain?(receiver, source) : false
    end

    private def route_builder_chain?(node : LibTreeSitter::TSNode, source : String) : Bool
      # Iterative: a long `.get(..).post(..)` chain would overflow a
      # recursive descent.
      while Noir::TreeSitter.rust_node_type(node) == "call_expression"
        return true if route_builder_constructor_call?(node, source)

        fn_node = Noir::TreeSitter.field(node, "function")
        return false unless fn_node && Noir::TreeSitter.rust_node_type(fn_node) == "field_expression"

        field = Noir::TreeSitter.field(fn_node, "field")
        receiver = Noir::TreeSitter.field(fn_node, "value")
        return false unless field && receiver
        return false unless BUILDER_ROUTE_EMIT_NAMES.includes?(Noir::TreeSitter.node_text(field, source))

        node = receiver
      end
      false
    end

    private def route_builder_constructor_call?(call : LibTreeSitter::TSNode, source : String) : Bool
      fn_node = Noir::TreeSitter.field(call, "function")
      # A method call's function spans its whole receiver chain; reading
      # that text at every link of a long chain is quadratic, and it can't
      # end in `RouteBuilder::new` anyway.
      return false unless fn_node && Noir::TreeSitter.rust_node_type(fn_node) != "field_expression"

      text = Noir::TreeSitter.node_text(fn_node, source)
      !!text.match(/(?:^|::)(?:[A-Za-z_]\w*)?(?:RouteBuilder|RouterBuilder)::new$/)
    end

    # Returns `{path, [{http_method, handler_name?}, ...]}` for a valid
    # router-emit call, or `nil` when the shape doesn't match.
    # Dispatches by the field-call name:
    # * `route(path, verb(handler))` — usual case; returns one or
    #   more verbs from the `get(...)`/`post(...)` chain.
    # * `route_service(path, svc)` / `nest_service(prefix, svc)` —
    #   service-shaped mounts default to `ANY`. Known file services
    #   and `get_service` restrict the methods to GET and HEAD.
    # * `fallback(handler)` / `fallback_service(svc)` — catch-all
    #   registration; we emit at `/*` so the endpoint surfaces in
    #   downstream tooling without colliding with a real path.
    private def extract_route(call : LibTreeSitter::TSNode, source : String, file_path : String,
                              bindings : RouterBindings,
                              router_functions : Hash(String, LibTreeSitter::TSNode)) : Tuple(String, Array(Tuple(String, String?)))?
      # The walker only yields free calls to verified forwarding functions.
      kind = field_call_name(call, source) || "route"

      case kind
      when "route", "api_route", "api_route_with"
        # `.route(path, mr)`, aide `.api_route(path, mr)`, and
        # `.api_route_with(path, mr, transform)` all carry the path in
        # arg 0 and the method-router in arg 1 (the trailing transform
        # closure of `api_route_with` is ignored).
        args = Noir::TreeSitter.field(call, "arguments")
        return unless args
        named = named_children(args)
        return if named.size < 2
        path = resolve_rust_str(named[0], source, file_path)
        return unless path
        {path, decode_handler(resolve_method_router(named[1], source, bindings, router_functions), source, bindings)}
      when "route_service", "nest_service"
        named = named_arguments(call)
        return if named.empty?
        path = resolve_rust_str(named[0], source, file_path) || return
        path = nest_join(path, "/*") if kind == "nest_service"
        if named.size == 2 && file_or_get_service?(named[1], source, bindings, file_path)
          return {path, [{"GET", nil.as(String?)}, {"HEAD", nil.as(String?)}]}
        end
        {path, [{SERVICE_METHOD, nil.as(String?)}]}
      when "fallback", "fallback_service"
        named = named_arguments(call)
        # A standalone `let files = ServeDir::new(...).fallback(...)`
        # configures a service. Its mount, if any, supplies the path.
        if kind == "fallback" && (receiver = chain_receiver(call)) && file_or_get_service?(receiver, source, bindings, file_path, receiver_only: true)
          return
        end
        if named.size == 1
          limited = if kind == "fallback_service"
                      file_or_get_service?(named[0], source, bindings, file_path)
                    else
                      get_dispatch?(named[0], source, bindings, allow_handler: true)
                    end
          return {"/*", [{"GET", nil.as(String?)}, {"HEAD", nil.as(String?)}]} if limited
        end
        # Router-level `.fallback(handler)` (one arg) and the rare
        # path-scoped `.fallback("/api/*", handler)` (two args, only
        # available on `MethodRouter`) — bail on anything else.
        handler = named.last?.try { |n| callable_text(n, source) }
        {"/*", [{SERVICE_METHOD, handler}]}
      else
        extract_builder_route(kind, call, source, file_path)
      end
    end

    # A response-header layer leaves the request method alone. Do not
    # look through arbitrary middleware: it could dispatch other methods.
    private def header_only_builder?(builder : RouterNode, source : String, bindings : RouterBindings) : Bool
      16.times do
        case field_call_name(builder, source)
        when "layer"
          layer = named_arguments(builder).first? || return false
          return false unless response_header_layer?(layer, source, bindings)
          builder = chain_receiver(builder) || return false
        when nil
          ref = factory_reference(builder, source) || return false
          return bindings.resolve_import(builder, ref).try(&.lchop("::")) == "tower::ServiceBuilder::new"
        else
          return false
        end
      end
      false
    end

    private def response_header_layer?(layer : RouterNode, source : String, bindings : RouterBindings) : Bool
      ref = factory_reference(layer, source) || return false
      full = bindings.resolve_import(layer, ref) || return false
      full.matches?(/^(?:::)?tower_http::set_header::SetResponseHeaderLayer::(?:overriding|if_not_present|appending)$/)
    end

    private def get_dispatch?(node : RouterNode, source : String, bindings : RouterBindings, *, allow_handler = false) : Bool
      service = bindings.immutable.resolve(node)
      if field_call_name(service, source) == "handle_error"
        service = chain_receiver(service) || return false
      end
      ref = factory_reference(service, source) || return false
      target = bindings.resolve_import(service, ref).try(&.lchop("::"))
      return false unless target == "axum::routing::get_service" || (allow_handler && target == "axum::routing::get")
      fn = Noir::TreeSitter.field(service, "function") || return false
      !bindings.lookup(unwrap_generic_function(fn)) && named_arguments(service).size == 1
    end

    # Follow only straight-line service factories. Even a single early
    # return can bypass the method check in the final expression.
    private def service_factory?(call : RouterNode, ref : String, source : String, bindings : RouterBindings,
                                 path : String, depth : Int32) : Bool
      fn = Noir::TreeSitter.field(call, "function") || return false
      return false if bindings.lookup(unwrap_generic_function(fn))
      return false if !ref.includes?("::") && !bindings.resolve_import(call, ref)
      return false if rust_block_scoped?(call, ref.partition("::")[0], source)
      file, name, line = resolve_rust_fn(ref, path) || return false
      with_rust_function(file, name, line) do |function, code, _|
        body = Noir::TreeSitter.field(function, "body") || next
        tail = block_tail_expression(body) || next
        Noir::TreeSitter.each_named_child(body) do |stmt|
          break if LibTreeSitter.ts_node_end_byte(stmt) > LibTreeSitter.ts_node_start_byte(tail)
          kind = Noir::TreeSitter.rust_node_type(stmt)
          next if kind.ends_with?("comment") || kind == "use_declaration"
          return false unless kind == "let_declaration"
          return false if Noir::TreeSitter.node_text(stmt, code).includes?("return")
        end
        scoped = RouterBindings.new(code, Noir::RustCfg.test_regions(code), nil, rust_imports(file))
        return file_or_get_service?(tail, code, scoped, file, depth + 1)
      end
      false
    end

    # ServeDir and ServeFile reject non-GET/HEAD by default. A custom
    # service can handle those requests if explicitly enabled. Unknown
    # transforms or dynamic settings retain the general service behavior.
    private def file_or_get_service?(node : RouterNode, source : String, bindings : RouterBindings,
                                     path : String, depth = 0, *, receiver_only = false) : Bool
      return false if depth >= 8
      unless receiver_only
        node = bindings.immutable.resolve(node)
        case field_call_name(node, source)
        when "service", "layer"
          builder = chain_receiver(node) || return false
          if field_call_name(node, source) == "service"
            return false unless header_only_builder?(builder, source, bindings)
          else
            return false unless response_header_layer?(builder, source, bindings)
          end
          nested = named_arguments(node).first? || return false
          return file_or_get_service?(nested, source, bindings, path, depth + 1)
        when "nest_service"
          # A router consisting solely of a root get_service mount.
          builder = chain_receiver(node) || return false
          ref = factory_reference(builder, source) || return false
          return false unless bindings.resolve_import(builder, ref).try(&.lchop("::")) == "axum::Router::new"
          args = named_arguments(node)
          return args.size == 2 && string_content(args[0], source) == "/" && get_dispatch?(args[1], source, bindings)
        end
        return true if get_dispatch?(node, source, bindings)
      end
      checked_override = false
      direct_factory = !receiver_only
      32.times do
        node = bindings.immutable.resolve(node)
        return false unless Noir::TreeSitter.rust_node_type(node) == "call_expression"
        if method = field_call_name(node, source)
          # A factory may return a MethodRouter, where .fallback can
          # dispatch additional methods. Only clone is safe for both.
          direct_factory = false unless method == "clone"
          case method
          when "call_fallback_on_method_not_allowed"
            unless receiver_only || checked_override
              arg = named_arguments(node).first? || return false
              return false unless Noir::TreeSitter.node_text(arg, source) == "false"
              checked_override = true
            end
          when "clone", "fallback", "not_found_service", "append_index_html_on_directories",
               "with_buf_chunk_size", "precompressed_gzip", "precompressed_br",
               "precompressed_deflate", "precompressed_zstd"
            # These preserve the method filter.
          else
            return false
          end
          node = chain_receiver(node) || return false
          next
        end
        ref = factory_reference(node, source) || return false
        owner, _, constructor = ref.rpartition("::")
        unless constructor.in?("new", "new_with_mime")
          return direct_factory && service_factory?(node, ref, source, bindings, path, depth)
        end
        owner = bindings.resolve_import(node, owner) || return false
        return owner.matches?(/^(?:::)?tower_http::services::(?:fs::)?Serve(?:Dir|File)$/)
      end
      false
    end

    private def extract_builder_route(kind : String,
                                      call : LibTreeSitter::TSNode,
                                      source : String, file_path : String) : Tuple(String, Array(Tuple(String, String?)))?
      verb = builder_route_verb(kind)
      return unless verb

      named = named_arguments(call)
      return if named.size < 2

      path = resolve_rust_str(named[0], source, file_path)
      return unless path

      handler = callable_text(named[1], source)
      {path, [{verb, handler}]}
    end

    private def builder_route_verb(kind : String) : String?
      name = kind.starts_with?("unauthenticated_") ? kind["unauthenticated_".size..] : kind
      return name.upcase if HTTP_VERBS.includes?(name)
      nil
    end

    # `get(handler)` → `{[{"GET", "handler"}]}`.
    # `get(handler).post(other)` → `{[{"GET", "handler"}, {"POST", "other"}]}`.
    # The chain is left-folded by tree-sitter, so we walk back from
    # the outermost call to the innermost `get(...)` collecting verbs
    # in declaration order. Every verb keeps its own handler so
    # callee / AI-context output does not leak one method's body onto
    # its sibling method at the same path. Falls
    # back to a single GET endpoint when the shape doesn't match.
    private def decode_handler(node : LibTreeSitter::TSNode, source : String, bindings : RouterBindings) : Array(Tuple(String, String?))
      handlers = [] of Tuple(String, String?)

      cursor = node
      while Noir::TreeSitter.rust_node_type(cursor) == "call_expression"
        fn_node = Noir::TreeSitter.field(cursor, "function")
        break unless fn_node
        fn_node = unwrap_generic_function(fn_node)
        case Noir::TreeSitter.rust_node_type(fn_node)
        when "identifier", "scoped_identifier"
          # Innermost: `get(handler)`, `query(handler)`, `on(MethodFilter::QUERY, handler)`, or aide's `get_with(handler, op)`.
          call_name = method_constructor_name(fn_node, source, bindings) || break
          if on_method_filter_call?(call_name)
            verbs, handler_name = extract_on_call(cursor, source)
            verbs.reverse_each do |verb|
              handlers.unshift({verb, handler_name})
            end
          else
            verb = normalize_method_verb(call_name)
            if verb
              handlers.unshift({verb, first_callable_argument(cursor, source)})
            end
          end
          break
        when "field_expression"
          # Chained: `<inner>.post(...)` / `.post_with(...)` / `.on(...)`. Field is
          # the verb. Non-verb layers (`.layer(...)`, `.route_layer(...)`)
          # are transparent.
          field = Noir::TreeSitter.field(fn_node, "field")
          if field
            field_name = Noir::TreeSitter.node_text(field, source)
            if on_method_filter_call?(field_name)
              verbs, handler_name = extract_on_call(cursor, source)
              verbs.reverse_each do |verb|
                handlers.unshift({verb, handler_name})
              end
            else
              verb = normalize_method_verb(field_name)
              if verb
                handlers.unshift({verb, first_callable_argument(cursor, source)})
              end
            end
          end
          inner = Noir::TreeSitter.field(fn_node, "value")
          break unless inner
          cursor = inner
        else
          break
        end
      end

      handlers << {"GET", nil.as(String?)} if handlers.empty?
      handlers
    end

    # Resolve function values at their declaration sites, then expand a lexical
    # import. Module aliases and generic calls preserve the constructor name.
    private def method_constructor_name(node : RouterNode, source : String, bindings : RouterBindings) : String?
      node = bindings.immutable.resolve(node)
      return if bindings.immutable.locally_bound?(node)
      return unless Noir::TreeSitter.rust_node_type(node).in?("identifier", "scoped_identifier")
      ref = Noir::TreeSitter.node_text(node, source)
      target = bindings.resolve_import(node, ref, callable: true) || return
      if target != ref
        full = target.lchop("::")
        return unless full.starts_with?("axum::routing::") || full.starts_with?("axum::handler::") || full.starts_with?("aide::axum::routing::") || full.starts_with?("axum_codec::routing::")
      else
        local = bindings.inline_modules? ? inline_reference(node, ref, source, bindings.immutable) : ref
        return if bindings.functions.try { |functions| local && functions.has_key?(local) }
      end
      target.rpartition("::")[2]
    end

    # `.route("/p", submit)` with `let submit = post(h);`, or
    # `.route("/p", login_routes())` with `fn login_routes() -> MethodRouter { post(h) }`:
    # the method router the name stands for, read from this file. Let aliases
    # are resolved only when their binding's block contains the use, with the
    # nearest preceding declaration winning. The visited-node set also makes
    # recursive helper functions and self-referential aliases terminate.
    private def resolve_method_router(node : LibTreeSitter::TSNode, source : String,
                                      bindings : RouterBindings,
                                      router_functions : Hash(String, LibTreeSitter::TSNode)) : LibTreeSitter::TSNode
      visited = Set(ByteRange).new
      loop do
        break unless visited.add?(node_byte_range(node))
        case Noir::TreeSitter.rust_node_type(node)
        when "parenthesized_expression"
          node = Noir::TreeSitter.first_named_arg(node) || break
        when "identifier"
          node = bindings.lookup(node).try(&.value) || break
        when "call_expression"
          fn_node = Noir::TreeSitter.field(node, "function") || break
          fn_node = bindings.immutable.resolve(unwrap_generic_function(fn_node))
          break if bindings.immutable.locally_bound?(fn_node)
          if method_name = method_constructor_name(fn_node, source, bindings)
            break if normalize_method_verb(method_name) || on_method_filter_call?(method_name)
          end
          unless Noir::TreeSitter.rust_node_type(fn_node) == "identifier"
            node = wrapped_router(node, source) || break
            next
          end
          name = Noir::TreeSitter.node_text(fn_node, source)
          if bindings.inline_modules?
            name = inline_reference(fn_node, name, source, bindings.immutable) || break
          end
          body = router_functions[name]? || break
          node = block_tail_expression(body) || break
        else
          break
        end
      end
      node
    end

    # The value a fn body evaluates to: its trailing expression, or the
    # operand of a final `return`.
    private def block_tail_expression(body : LibTreeSitter::TSNode) : LibTreeSitter::TSNode?
      last = nil.as(LibTreeSitter::TSNode?)
      Noir::TreeSitter.each_named_child(body) do |child|
        last = child unless Noir::TreeSitter.rust_node_type(child).ends_with?("comment")
      end
      {"expression_statement", "return_expression"}.each do |wrapper|
        return unless last
        last = first_named_child(last) if Noir::TreeSitter.rust_node_type(last) == wrapper
      end
      last
    end

    private def first_named_child(node : LibTreeSitter::TSNode) : LibTreeSitter::TSNode?
      Noir::TreeSitter.each_named_child(node) { |child| return child }
      nil
    end

    private def on_method_filter_call?(name : String) : Bool
      verb = name.downcase
      verb == "on" || verb == "on_service" || verb == "on_with" || verb == "on_service_with"
    end

    private def extract_on_call(call : LibTreeSitter::TSNode, source : String) : Tuple(Array(String), String?)
      args = named_arguments(call)
      return {["GET"], nil.as(String?)} if args.empty?

      verbs = extract_method_filter_verbs(args[0], source)
      verbs = ["GET"] if verbs.empty?

      handler_name = args.size > 1 ? callable_text(args[1], source) : nil
      {verbs, handler_name}
    end

    private def extract_method_filter_verbs(node : LibTreeSitter::TSNode, source : String) : Array(String)
      verbs = [] of String
      collect_method_filter_verbs(node, source, verbs)
      verbs.uniq!
      verbs
    end

    private def collect_method_filter_verbs(node : LibTreeSitter::TSNode, source : String, verbs : Array(String))
      # Explicit stack (children pushed in reverse): a long
      # `GET.or(POST).or(..)` / `GET | POST | ..` filter would overflow a
      # recursive descent.
      stack = [node]
      while node = stack.pop?
        case Noir::TreeSitter.rust_node_type(node)
        when "parenthesized_expression"
          push_named_children_reversed(stack, node) { |child| child }
        when "binary_expression"
          right = Noir::TreeSitter.field(node, "right")
          left = Noir::TreeSitter.field(node, "left")
          stack << right if right
          stack << left if left
        when "call_expression"
          fn_node = Noir::TreeSitter.field(node, "function")
          if fn_node
            case Noir::TreeSitter.rust_node_type(fn_node)
            when "field_expression"
              field = Noir::TreeSitter.field(fn_node, "field")
              value = Noir::TreeSitter.field(fn_node, "value")
              field_name = field ? Noir::TreeSitter.node_text(field, source) : ""
              if field_name == "or" || field_name == "union"
                named_arguments(node).reverse_each { |arg| stack << arg }
                stack << value if value
              end
            when "scoped_identifier", "identifier"
              fn_text = Noir::TreeSitter.node_text(fn_node, source)
              if fn_text.ends_with?("::all") || fn_text == "all"
                verbs << "ANY"
              end
            end
          end
        when "scoped_identifier", "identifier"
          text = Noir::TreeSitter.node_text(node, source)
          leaf = text.split("::").last
          case leaf.upcase
          when "GET", "POST", "PUT", "DELETE", "PATCH", "HEAD", "OPTIONS", "TRACE", "CONNECT", "QUERY"
            verbs << leaf.upcase
          when "ALL"
            verbs << "ANY"
          end
        end
      end
    end

    # Map a method-router constructor name to its canonical HTTP verb,
    # or `nil` if it isn't one. Handles plain axum verbs (`get`, `post`,
    # … `any`, `query`) and aide's operation-annotated `*_with` variants
    # (`get_with`, `post_with`, …) and `*_service` variants (`query_service`, …).
    # Returns the upcased verb.
    private def normalize_method_verb(name : String) : String?
      verb = name.downcase
      verb = verb[0...-"_with".size] if verb.ends_with?("_with")
      verb = verb[0...-"_service".size] if verb.ends_with?("_service")
      HTTP_VERBS.includes?(verb) ? verb.upcase : nil
    end

    private def first_callable_argument(call : LibTreeSitter::TSNode, source : String) : String?
      args = Noir::TreeSitter.field(call, "arguments")
      return unless args
      Noir::TreeSitter.each_named_arg(args) do |child|
        if text = callable_text(child, source)
          return text
        end
      end
      nil
    end

    private def callable_text(node : LibTreeSitter::TSNode, source : String) : String?
      # Handler::layer and Handler::with_state wrap the same callable.
      while Noir::TreeSitter.rust_node_type(node) == "call_expression"
        return unless field_call_name(node, source).in?("layer", "with_state")
        node = chain_receiver(node) || return
      end
      case Noir::TreeSitter.rust_node_type(node)
      when "identifier", "scoped_identifier"
        Noir::TreeSitter.node_text(node, source)
      when "generic_function"
        inner = Noir::TreeSitter.field(node, "function")
        inner ? callable_text(inner, source) : nil
      end
    end

    private def named_arguments(call : LibTreeSitter::TSNode) : Array(LibTreeSitter::TSNode)
      args = Noir::TreeSitter.field(call, "arguments")
      return [] of LibTreeSitter::TSNode unless args
      named_children(args)
    end

    private def named_children(node : LibTreeSitter::TSNode) : Array(LibTreeSitter::TSNode)
      named = [] of LibTreeSitter::TSNode
      Noir::TreeSitter.each_named_arg(node) { |c| named << c }
      named
    end

    private def nest_join(prefix : String, path : String) : String
      "#{prefix.rstrip('/')}/#{path.lstrip('/')}"
    end

    private def extract_function_params(function : LibTreeSitter::TSNode,
                                        source : String,
                                        endpoint : Endpoint,
                                        path : String)
      header_vars = Set(String).new
      cookie_vars = Set(String).new

      params = Noir::TreeSitter.field(function, "parameters")
      if params
        generics = fn_type_param_names(function, source)
        Noir::TreeSitter.each_named_child(params) do |param|
          text = Noir::TreeSitter.node_text(param, source)
          extract_function_param_text(text, endpoint, path, generics)
          if binding = param_binding_name(text)
            header_vars.add(binding) if text.includes?("HeaderMap")
            cookie_vars.add(binding) if text.includes?("CookieJar")
          end
        end
      end

      body = Noir::TreeSitter.field(function, "body")
      return unless body

      collect_header_and_cookie_params(body, source, endpoint, header_vars, cookie_vars, path)
    end

    # `Json<T>` / `Query<T>` / `Form<T>` read `T`'s wire field names, `T`
    # resolved from the handler's file (`RustEngine#push_extractor_params`).
    private def extract_function_param_text(text : String, endpoint : Endpoint, path : String, generics : Array(String))
      EXTRACTOR_KINDS.each_key do |kind|
        push_extractor_params(text, kind, endpoint, path, generics) if extractor_param?(text, kind)
      end
      # `TypedHeader<Authorization<Bearer>>` / `TypedHeader<headers::UserAgent>`:
      # the `headers` crate type names its header (`UserAgent` → `User-Agent`).
      if m = text.match(TYPED_HEADER_RE)
        name = TYPED_HEADER_NAMES[m[1]]? || m[1].gsub(/(?<=[a-z0-9])(?=[A-Z])/, "-")
        endpoint.push_param(Param.new(name, "", "header"))
      end
    end

    TYPED_HEADER_RE    = /TypedHeader\s*<\s*(?:[A-Za-z_]\w*::)*([A-Z]\w*)/
    TYPED_HEADER_NAMES = {
      "ETag"                => "ETag",
      "Te"                  => "TE",
      "SecWebsocketKey"     => "Sec-WebSocket-Key",
      "SecWebsocketVersion" => "Sec-WebSocket-Version",
    }

    # Precompiled per extractor type; interpolated regex literals here would
    # be recompiled on every function parameter.
    EXTRACTOR_PARAM_RES = {
      "Query" => {/Query\s*\(\s*[^)]+\s*\)/, /:\s*(?:[A-Za-z_]\w*::)*Query\b/},
      "Json"  => {/Json\s*\(\s*[^)]+\s*\)/, /:\s*(?:[A-Za-z_]\w*::)*Json\b/},
      "Form"  => {/Form\s*\(\s*[^)]+\s*\)/, /:\s*(?:[A-Za-z_]\w*::)*Form\b/},
    }

    private def extractor_param?(text : String, type_name : String) : Bool
      call_re, type_re = EXTRACTOR_PARAM_RES[type_name]
      text.includes?("#{type_name}<") ||
        !!text.match(call_re) ||
        !!text.match(type_re)
    end

    private def param_binding_name(text : String) : String?
      match = text.match(/^\s*(?:mut\s+)?([A-Za-z_]\w*)\s*:/)
      match.try(&.[1])
    end

    private def collect_header_and_cookie_params(body : LibTreeSitter::TSNode,
                                                 source : String,
                                                 endpoint : Endpoint,
                                                 header_vars : Set(String),
                                                 cookie_vars : Set(String),
                                                 path : String)
      walk(body) do |call|
        next unless Noir::TreeSitter.rust_node_type(call) == "call_expression"

        fn_text = call_function_text(call, source)
        next unless fn_text

        if header_read_call?(fn_text, header_vars)
          args = Noir::TreeSitter.field(call, "arguments")
          if name = first_string_arg(args, source)
            endpoint.push_param(Param.new(name, "", "header")) if header_name?(name)
          elsif name = args.try { |a| first_named_child(a) }.try { |arg| header_constant_name(arg, source, path) }
            endpoint.push_param(Param.new(name, "", "header"))
          end
        elsif cookie_read_call?(fn_text, cookie_vars)
          first_string_arg(Noir::TreeSitter.field(call, "arguments"), source).try do |name|
            endpoint.push_param(Param.new(name, "", "cookie"))
          end
        end
      end
    end

    # `AUTHORIZATION` / `header::USER_AGENT` / `http::header::IF_NONE_MATCH`:
    # an `http::header` constant, whose value is its lowercased, dashed name.
    private def header_constant_name(arg : LibTreeSitter::TSNode, source : String, path : String) : String?
      return unless Noir::TreeSitter.rust_node_type(arg).in?("identifier", "scoped_identifier")
      parts = Noir::TreeSitter.node_text(arg, source).gsub(/\s+/, "").split("::")
      leaf = parts.last
      return unless leaf.matches?(/\A[A-Z][A-Z0-9_]*\z/)
      imports = rust_imports(path)
      full = (imports.names[parts[0]]?.try(&.split("::")) || [parts[0]]) + parts[1..]
      from_header_module = full.size >= 2 && full[-2] == "header"
      from_header_module ||= parts.size == 1 && imports.globs.any? { |g| g == "header" || g.ends_with?("::header") }
      leaf.downcase.tr("_", "-") if from_header_module
    end

    private def header_read_call?(fn_text : String, header_vars : Set(String)) : Bool
      return true if fn_text.ends_with?(".headers().get")

      header_vars.any? { |name| fn_text == "#{name}.get" }
    end

    private def cookie_read_call?(fn_text : String, cookie_vars : Set(String)) : Bool
      return true if fn_text.ends_with?(".cookie")

      cookie_vars.any? { |name| fn_text == "#{name}.get" }
    end

    private def header_name?(name : String) : Bool
      name.includes?("-") || name.in?(%w[Authorization Content-Type Accept])
    end

    private def call_function_text(call : LibTreeSitter::TSNode, source : String) : String?
      function = Noir::TreeSitter.field(call, "function")
      function ? Noir::TreeSitter.node_text(function, source) : nil
    end

    # Valid macro arguments are token trees, not Rust calls or function
    # declarations. Keep error recovery and the dedicated macro walkers
    # intact, but skip token-heavy templates during router indexing.
    private def each_router_item(node : RouterNode, depth = 0, &block : RouterNode, String ->) : Nil
      return if depth > Noir::TreeSitter::MAX_AST_DEPTH
      kind = Noir::TreeSitter.rust_node_type(node)
      return if kind == "token_tree" && !Noir::TreeSitter.node_has_error?(node)
      block.call(node, kind) if kind.in?("function_item", "call_expression")
      Noir::TreeSitter.each_named_child(node) do |child|
        each_router_item(child, depth + 1, &block)
      end
    end

    private def build_router_function_index(root : LibTreeSitter::TSNode,
                                            source : String, path : String,
                                            test_regions : Array(Tuple(Int32, Int32)),
                                            local_handlers : Hash(Tuple(Int32, String), LibTreeSitter::TSNode),
                                            mounts : Array(MountTarget)?, bindings : RouterBindings) : Tuple(Hash(String, LibTreeSitter::TSNode), Set(String))
      index = {} of String => LibTreeSitter::TSNode
      # The same walk sees nested functions and duplicate leaf names.
      # Count names before checking the body so incomplete items still
      # prevent an ambiguous cross-file relocation.
      seen = Set(String).new
      ambiguous = Set(String).new
      each_router_item(root) do |node, kind|
        if mounts && kind == "call_expression"
          next if RustEngine.inside_test_region?(node, test_regions)
          if mount = extract_mount_call(node, source, path, bindings)
            mounts << mount
          end
          next
        end
        next unless kind == "function_item"
        next if RustEngine.inside_test_region?(node, test_regions)
        name = router_function_name(node, source) || next
        ambiguous.add(name) unless seen.add?(name)
        body_node = Noir::TreeSitter.field(node, "body")
        next unless body_node
        index[name] = body_node unless index.has_key?(name)
        parent = Noir::TreeSitter.parent(node)
        if parent && Noir::TreeSitter.rust_node_type(parent) == "block"
          local_handlers[{LibTreeSitter.ts_node_start_byte(parent).to_i, name}] = node
        end
      end
      {index, ambiguous}
    end

    # Distinguish inherent factories such as Users::new and Tags::new
    # from each other and from free functions with the same leaf name.
    private def router_function_name(function : LibTreeSitter::TSNode, source : String) : String?
      name = function_name(function, source) || return
      parent = Noir::TreeSitter.parent(function) || return name
      return name unless Noir::TreeSitter.rust_node_type(parent) == "declaration_list"
      owner = Noir::TreeSitter.parent(parent) || return name
      if Noir::TreeSitter.rust_node_type(owner) == "mod_item"
        return inline_reference(function, name, source)
      end
      return name unless Noir::TreeSitter.rust_node_type(owner) == "impl_item"
      return name if Noir::TreeSitter.field(owner, "trait")
      type = Noir::TreeSitter.field(owner, "type") || return name
      return name unless Noir::TreeSitter.rust_node_type(type) == "type_identifier"
      "#{Noir::TreeSitter.node_text(type, source).lchop("r#")}::#{name}"
    end

    private def function_name(function : LibTreeSitter::TSNode, source : String) : String?
      name_node = Noir::TreeSitter.field(function, "name")
      name_node ? Noir::TreeSitter.node_text(name_node, source) : nil
    end

    private def build_function_index(root : LibTreeSitter::TSNode,
                                     source : String,
                                     test_regions : Array(Tuple(Int32, Int32))) : Hash(String, LibTreeSitter::TSNode)
      index = {} of String => LibTreeSitter::TSNode
      build_function_index(root, source, test_regions, [] of String, index)
      index
    end

    private def build_function_index(node : LibTreeSitter::TSNode,
                                     source : String,
                                     test_regions : Array(Tuple(Int32, Int32)),
                                     scope : Array(String),
                                     index : Hash(String, LibTreeSitter::TSNode))
      return if RustEngine.inside_test_region?(node, test_regions)

      case Noir::TreeSitter.rust_node_type(node)
      when "function_item"
        name_node = Noir::TreeSitter.field(node, "name")
        body_node = Noir::TreeSitter.field(node, "body")
        return unless name_node && body_node

        name = Noir::TreeSitter.node_text(name_node, source)
        if scope.empty?
          index[name] = node unless index.has_key?(name)
        else
          qualified_name = "#{scope.join("::")}::#{name}"
          index[qualified_name] = node unless index.has_key?(qualified_name)
        end
      when "mod_item"
        name_node = Noir::TreeSitter.field(node, "name")
        body_node = Noir::TreeSitter.field(node, "body")
        return unless name_node && body_node

        nested_scope = scope + [Noir::TreeSitter.node_text(name_node, source)]
        Noir::TreeSitter.each_named_child(body_node) do |child|
          build_function_index(child, source, test_regions, nested_scope, index)
        end
      when "impl_item", "trait_item"
        # A method is `Type::method`, never reachable by a bare name, so it
        # must not shadow a free fn of the same name.
        return
      else
        Noir::TreeSitter.each_named_child(node) do |child|
          build_function_index(child, source, test_regions, scope, index)
        end
      end
    end

    # Separate builder functions can each declare their own fn handler().
    # Only a block enclosing this call can supply that function.
    private def local_handler_at(node : LibTreeSitter::TSNode, name : String,
                                 handlers : Hash(Tuple(Int32, String), LibTreeSitter::TSNode)) : LibTreeSitter::TSNode?
      return if handlers.empty? || name.includes?("::")
      while parent = Noir::TreeSitter.parent(node)
        case Noir::TreeSitter.rust_node_type(parent)
        when "function_item"
          break
        when "block"
          if handler = handlers[{LibTreeSitter.ts_node_start_byte(parent).to_i, name}]?
            return handler
          end
        end
        node = parent
      end
      nil
    end

    private def attach_handler_context(endpoint : Endpoint,
                                       index : Hash(String, LibTreeSitter::TSNode),
                                       source : String,
                                       path : String,
                                       handler_name : String,
                                       include_callee : Bool,
                                       handler_context_cache : Hash(String, HandlerContext)) : Handler?
      cache_key = "#{path}\0#{handler_name}\0#{include_callee}"
      if context = handler_context_cache[cache_key]?
        return attach_cached_handler_context(endpoint, context)
      end

      if function = function_for_handler(index, handler_name)
        context = handler_context_for_function(function, source, path, include_callee)
        handler_context_cache[cache_key] = context
        return attach_cached_handler_context(endpoint, context)
      end

      # Follow the name to its definition through this file's imports
      # (`use`, `as` aliases, `pub use` re-exports, workspace crates).
      if (target = resolve_rust_fn(handler_name, path)) &&
         (context = cached_external_handler_context(target[0], target[1], include_callee, target[2]))
        handler_context_cache[cache_key] = context
        return attach_cached_handler_context(endpoint, context)
      end

      attach_external_handler_context(endpoint, handler_name, path, include_callee, handler_context_cache)
    end

    private def function_for_handler(index : Hash(String, LibTreeSitter::TSNode), handler_name : String) : LibTreeSitter::TSNode?
      return index[handler_name]? if index.has_key?(handler_name)
      return if handler_name.includes?("::")

      index[handler_name]?
    end

    private def callee_entries_for_function(function : LibTreeSitter::TSNode,
                                            source : String,
                                            path : String) : Array(Noir::RustCalleeExtractor::Entry)
      body = Noir::TreeSitter.field(function, "body")
      return [] of Noir::RustCalleeExtractor::Entry unless body

      Noir::RustCalleeExtractorTS.callees_in_body(body, source, path)
    end

    private def handler_context_for_function(function : LibTreeSitter::TSNode,
                                             source : String,
                                             path : String,
                                             include_callee : Bool) : HandlerContext
      endpoint = Endpoint.new("", "GET")
      extract_function_params(function, source, endpoint, path)
      callees = include_callee ? callee_entries_for_function(function, source, path) : [] of Noir::RustCalleeExtractor::Entry
      {params: endpoint.params, callees: callees, handler: rust_handler(function, source, path)}
    end

    # Returns the context's handler; `Endpoint` is a struct, so the caller assigns it.
    private def attach_cached_handler_context(endpoint : Endpoint, context : HandlerContext) : Handler?
      context[:params].each do |param|
        endpoint.push_param(param)
      end
      attach_rust_callees(endpoint, context[:callees]) unless context[:callees].empty?
      context[:handler]
    end

    private def attach_external_handler_context(endpoint : Endpoint,
                                                handler_name : String,
                                                current_path : String,
                                                include_callee : Bool,
                                                handler_context_cache : Hash(String, HandlerContext)) : Handler?
      parts = handler_name.split("::").reject(&.empty?)
      return if parts.size < 2

      function_name = parts.last
      module_parts = parts[0...-1]

      candidate_module_paths(current_path, module_parts).each do |candidate|
        candidate = walked_path?(candidate) || next

        cache_key = "#{candidate}\0#{function_name}\0#{include_callee}"
        if context = handler_context_cache[cache_key]?
          return attach_cached_handler_context(endpoint, context)
        end

        if context = cached_external_handler_context(candidate, function_name, include_callee)
          handler_context_cache[cache_key] = context
          return attach_cached_handler_context(endpoint, context)
        end
      end
      nil
    end

    private def cached_external_handler_context(candidate : String,
                                                function_name : String,
                                                include_callee : Bool,
                                                line : Int32? = nil) : HandlerContext?
      cache_key = "#{candidate}\0#{function_name}\0#{include_callee}\0#{line}"
      miss_key = "#{candidate}\0#{function_name}\0#{line}"

      @external_handler_context_cache_mutex.synchronize do
        return @external_handler_context_cache[cache_key]? if @external_handler_context_cache.has_key?(cache_key)
        return if @external_handler_miss_cache.includes?(miss_key)

        context = parse_external_handler_context(candidate, function_name, include_callee, line)
        if context
          @external_handler_context_cache[cache_key] = context
        else
          @external_handler_miss_cache.add(miss_key)
        end
        context
      end
    end

    # The fn `function_name` of `candidate`; with `line` (a resolved
    # definition), the top-level fn whose name sits on that line.
    private def parse_external_handler_context(candidate : String,
                                               function_name : String,
                                               include_callee : Bool,
                                               line : Int32? = nil) : HandlerContext?
      context = nil.as(HandlerContext?)
      if line
        with_rust_function(candidate, function_name, line) do |function, source, row|
          item = handler_context_for_function(function, source, candidate, include_callee)
          item[:callees].map! { |name, path, local| {name, path, local + row} }
          # Keep raw identifier spelling from the declaration.
          item[:handler].try(&.line=(line))
          context = item
        end
      else
        source = rust_source(candidate)
        test_regions = RustEngine.collect_cfg_test_regions(source)
        Noir::TreeSitter.parse_rust(source) do |root|
          if function = build_function_index(root, source, test_regions)[function_name]?
            context = handler_context_for_function(function, source, candidate, include_callee)
          end
        end
      end
      context
    end

    # ── utoipa-axum #[utoipa::path] support ──────────────────────────

    UTOIPA_VERBS = Set{"get", "post", "put", "delete", "patch", "head", "options", "trace"}

    # Precompiled union for build_utoipa_prefix_index's per-file evidence
    # gate, so it costs a single PCRE2 match instead of two naive substring
    # scans.
    UTOIPA_INDEX_EVIDENCE_RE = Regex.union("OpenApiRouter", ".routes(")

    # Emit an endpoint for every `#[utoipa::path(method, path = "/x")]`
    # handler in the file, composed with the OpenApiRouter nest prefix the
    # handler is registered under.
    private def collect_utoipa_endpoints(root : LibTreeSitter::TSNode, source : String, path : String,
                                         test_regions : Array(Tuple(Int32, Int32)), include_callee : Bool,
                                         handler_context_cache : Hash(String, HandlerContext),
                                         endpoints : Array(Endpoint))
      file_mod = primary_module(path)
      base = crate_scope_for(path)
      each_attribute_pair(root) do |attr_item, function|
        next if RustEngine.inside_test_region?(attr_item, test_regions)
        route = extract_utoipa_attr(attr_item, source)
        next unless route
        methods, attr_path = route
        leaf = function_name(function, source)
        # Only emit handlers actually registered through `routes!()` (so they
        # appear in the nest index). A `#[utoipa::path]` handler wired up with
        # a manual `.route(...)` instead — common when a body-limit layer is
        # needed — is emitted by the builder pass already; emitting it here
        # too would duplicate it at the bare, prefix-less attribute path.
        prefixes = leaf ? @utoipa_prefix.try { |prefixes| prefixes[{base, file_mod, leaf}]? } : nil
        next if prefixes.nil? || prefixes.empty?
        root_path = attr_path.empty? || attr_path == "/"
        urls = prefixes.map do |p|
          if p.empty?
            root_path ? "/" : ensure_leading_slash(attr_path)
          elsif root_path
            p # `path = "/"` registers at the nest root, no trailing slash
          else
            nest_join(p, attr_path)
          end
        end
        attr_row = Noir::TreeSitter.node_start_row(attr_item) + 1
        methods.each do |verb|
          urls.each do |url|
            details = Details.new(PathInfo.new(path, attr_row))
            endpoint = Endpoint.new(url, verb, details)
            Noir::URLPath.add_params(endpoint, url, *PATH_SLOTS)
            # The attribute sits on the handler itself: read that fn, not a
            # name lookup that a same-named fn elsewhere could answer.
            context = handler_context_cache["#{path}\0@#{attr_row}\0#{include_callee}"] ||= handler_context_for_function(function, source, path, include_callee)
            endpoint.handler = attach_cached_handler_context(endpoint, context)
            endpoints << endpoint
          end
        end
      end
    end

    # `#[utoipa::path(get, path = "/x")]` / `#[utoipa::path(method(get, head),
    # path = "/x")]` → `{[VERBS], "/x"}`. Returns nil for other attributes.
    private def extract_utoipa_attr(attr_item : LibTreeSitter::TSNode, source : String) : Tuple(Array(String), String)?
      attr = find_named_child(attr_item, "attribute")
      return unless attr
      name = attr_path_name(attr, source)
      return unless name && (name == "utoipa::path" || name.ends_with?("::utoipa::path") || name == "path")
      args = Noir::TreeSitter.field(attr, "arguments")
      return unless args
      text = Noir::TreeSitter.node_text(args, source)
      path_m = text.match(/\bpath\s*=\s*"([^"]*)"/)
      return unless path_m
      head = text.split(/\bpath\s*=/, 2).first
      methods = extract_utoipa_methods(head)
      return if methods.empty?
      {methods, path_m[1]}
    end

    private def extract_utoipa_methods(head : String) : Array(String)
      verbs = [] of String
      if mm = head.match(/\bmethod\s*\(\s*([^)]*)\)/)
        mm[1].scan(/[A-Za-z]+/) do |m|
          v = m[0].downcase
          verbs << v.upcase if UTOIPA_VERBS.includes?(v)
        end
      end
      if verbs.empty?
        head.scan(/[A-Za-z]+/) do |m|
          v = m[0].downcase
          verbs << v.upcase if verbs.empty? && UTOIPA_VERBS.includes?(v)
        end
      end
      verbs.uniq
    end

    private def attr_path_name(attr : LibTreeSitter::TSNode, source : String) : String?
      result = nil.as(String?)
      Noir::TreeSitter.each_named_child(attr) do |child|
        case Noir::TreeSitter.rust_node_type(child)
        when "identifier", "scoped_identifier"
          result = Noir::TreeSitter.node_text(child, source)
          break
        end
      end
      result
    end

    # Cross-file `.nest*("/p", X)` resolution. `X` is either a direct
    # router-builder call `mod::make_router()` or a `let`-bound variable whose
    # initializer is that call (possibly decorated with `.with_state(...)`).
    # The mounted builder may only merge other routers (svix's
    # `v1::router().merge(endpoints::health::router())...`), so this builds a
    # small function graph and propagates prefixes through `.merge(child)` and
    # nested `.nest("/child", child)` edges.
    # Both indexes can share one parse of each candidate.
    private def build_cross_file_prefix_indexes(files : Array(PrefixInput), single_source : String? = nil) : Tuple(Hash(UtoipaScopedKey, Array(String)), Hash(NestScopedKey, Array(String)))
      graph = NestGraph.new
      @indexing_graph = graph
      utoipa_nest_edges = Hash(UtoipaScopedKey, Array(UtoipaNestEdge)).new
      utoipa_nested_set = Set(UtoipaScopedKey).new
      utoipa_fn_routes = Hash(UtoipaScopedKey, Array(UtoipaRoute)).new

      files.each do |fpath, cross_nest_evidence, utoipa_evidence|
        src = single_source || production_source(fpath, read_file_content(fpath))

        base = crate_scope_for(fpath)
        file_mod = primary_module(fpath)
        begin
          code = evidence_view(src)
          test_regions = Noir::RustCfg.test_regions(src, code)
          if code
            cross_nest_evidence &&= active_evidence?(code, CROSS_NEST_EVIDENCE_RE, test_regions)
            utoipa_evidence &&= active_evidence?(code, UTOIPA_INDEX_EVIDENCE_RE, test_regions)
            next unless cross_nest_evidence || utoipa_evidence
          end

          Noir::TreeSitter.parse_rust(src) do |root|
            ranges = NestRanges.new
            if cross_nest_evidence
              begin
                functions = build_function_index(root, src, test_regions) if src.matches?(/:\s*(?:\w+::)*Router\b|\bmod\s+(?:r#)?\w+\s*\{/)
                bindings = RouterBindings.new(src, test_regions, functions)
                ranges = collect_cross_router_edges(root, src, base, fpath, test_regions, bindings, graph)
              rescue e
                logger.debug "axum cross-nest index error #{fpath}: #{e}"
              end
            end

            if utoipa_evidence
              begin
                collect_utoipa_fns(root, src, base, file_mod, fpath, test_regions, ranges, utoipa_nest_edges, utoipa_nested_set, utoipa_fn_routes)
              rescue e
                logger.debug "axum utoipa index scan error #{fpath}: #{e}"
              end
            end

            # Keep owned import spans for large routers while this tree is
            # live. Resolving a handler from another file later would have
            # to hold both large trees at once. Small files stay lazy.
            rust_imports(fpath, src) if src.bytesize >= LARGE_SOURCE_BYTES
          end
        rescue e
          logger.debug "axum prefix-index parse error #{fpath}: #{e}"
        end
      end

      follow_returned_routers(graph)
      {finalize_utoipa_prefix_index(utoipa_nest_edges, utoipa_nested_set, utoipa_fn_routes), finalize_cross_nest_index(graph.edges)}
    ensure
      @indexing_graph = nil
    end

    private def finalize_cross_nest_index(edges : Hash(NestScopedKey, Array(NestEdge))) : Hash(NestScopedKey, Array(String))
      # Seed only from routers nobody nests or merges: a `.nest("/users", …)`
      # inside `api_router()` is not a root mount when `main` nests
      # `api_router()` under `/api/v1`, so seeding it directly emitted a
      # phantom prefix-less `/users/...` copy of every route.
      nested = Set(NestScopedKey).new
      edges.each_value { |children| children.each { |edge| nested.add(edge.child) } }
      index = Hash(NestScopedKey, Array(String)).new
      edges.each_key do |parent|
        propagate_cross_prefix(parent, edges, index) unless nested.includes?(parent)
      end
      index
    end

    private def collect_cross_router_edges(root : LibTreeSitter::TSNode,
                                           source : String,
                                           base : String,
                                           fpath : String,
                                           test_regions : Array(Tuple(Int32, Int32)),
                                           bindings : RouterBindings,
                                           graph : NestGraph) : NestRanges
      # Record owners and targets in one depth-first pass. Prefixes can
      # depend on a later mount of a let initializer, so join them only
      # after collecting all of the inline spans.
      owners = [] of Tuple(UInt32, NestScopedKey)
      pending = [] of Tuple(NestScopedKey, RouterNode, String?, RouterNode)
      ranges = {} of ByteRange => Array(Tuple(RouterNode, String))
      each_router_item(root) do |node, kind|
        case kind
        when "function_item"
          next if RustEngine.inside_test_region?(node, test_regions)
          name = router_function_name(node, source) || next
          parent = {base, fpath, name}
          while !owners.empty? && owners.last[0] <= LibTreeSitter.ts_node_start_byte(node)
            owners.pop
          end
          owners << {LibTreeSitter.ts_node_end_byte(node), parent}
        when "call_expression"
          next if RustEngine.inside_test_region?(node, test_regions)
          prefix, arg = extract_mount_call(node, source, fpath) || next
          while !owners.empty? && owners.last[0] <= LibTreeSitter.ts_node_start_byte(node)
            owners.pop
          end
          mount_targets(arg, prefix, source, fpath, bindings).each do |relative, target|
            next unless Noir::TreeSitter.rust_node_type(target) == "call_expression"
            pending << {owners.last[1], node, relative, target} unless owners.empty?
            # A factory or a block can also be the receiver of a nested
            # mount. Its child routers share the enclosing argument's prefix.
            method = field_call_name(target, source)
            if method == "merge" || (method && NEST_NAMES.includes?(method)) || bindings.updates.includes?(node_byte_range(target)) || inline_router_chain?(target, source)
              (ranges[node_byte_range(target)] ||= [] of Tuple(RouterNode, String)) << {node, relative || ""}
            elsif relative && !bindings.forwarded.includes?(node_byte_range(target))
              # A router factory can receive a composed sub-router, e.g.
              # nest("/api", app(state, core().merge(extra::routes()))).
              # Limit the prefix to that argument, excluding other factory inputs.
              named_arguments(target).each do |input|
                next unless field_call_name(input, source) == "merge"
                (ranges[node_byte_range(input)] ||= [] of Tuple(RouterNode, String)) << {node, relative}
              end
            end
          end
        end
      end
      inline_ranges = compose_inline_ranges(ranges)
      pending.each do |parent, call, relative, child|
        enclosing_nest_prefixes(call, inline_ranges).each do |outer|
          mounted = relative ? Noir::URLPath.join(outer, relative, :trim_seam) : outer
          receiver = router_factory(child, source, bindings) || next
          ref = factory_reference(receiver, source) || next
          # Keep an inline bridge in the graph for its cross-file descendants.
          # Its own endpoints are emitted by the local mount queue.
          local = inline_factory(receiver, ref, source, bindings) if bindings.inline_modules?
          if local && (local.includes?("::") || local != ref)
            record_cross_edge(graph, parent, {base, fpath, local}, mounted, true)
          else
            add_cross_edge(graph, parent, ref, mounted, base, fpath)
          end
        end
      end
      inline_ranges
    end

    # A let initializer can be merged into a later initializer which
    # is itself mounted. Visit later ranges first, so their prefixes are
    # available at the use site. Lexically enclosing ranges are already
    # applied at emission and must not be counted twice.
    private def compose_inline_ranges(ranges : Hash(ByteRange, Array(Tuple(RouterNode, String)))) : NestRanges
      result = ranges.keys.sort!.map { |range| {range, [] of String} }
      result.reverse_each do |range, prefixes|
        ranges[range].each do |call, relative|
          enclosing_nest_prefixes(call, result, range[1]).each do |outer|
            prefixes << Noir::URLPath.join(outer, relative, :trim_seam)
          end
        end
        prefixes.uniq!
      end
      result
    end

    # A chain that starts from a constructor (`Router::new()`,
    # `OpenApiRouter::new()`), not from a call to a router-builder fn.
    private def inline_router_chain?(call : LibTreeSitter::TSNode, source : String) : Bool
      base_call = innermost_router_call(call, source)
      return false unless base_call
      fn = Noir::TreeSitter.field(base_call, "function")
      return false unless fn
      fn = unwrap_generic_function(fn)
      Noir::TreeSitter.rust_node_type(fn) == "scoped_identifier" && Noir::TreeSitter.node_text(fn, source).ends_with?("::new")
    end

    # Every prefix the inline nests enclosing `call` compose to, outermost
    # first; `[""]` outside any. A chain nested under two prefixes yields two.
    private def enclosing_nest_prefixes(call : LibTreeSitter::TSNode, ranges : NestRanges, from_byte = 0) : Array(String)
      result = [""]
      return result if ranges.empty?
      start_byte = LibTreeSitter.ts_node_start_byte(call).to_i
      return result if start_byte < from_byte
      ranges.each do |(s, e), prefixes|
        break if s > start_byte
        next if s < from_byte || start_byte >= e
        # Bound the product on repeated mounts of a shared initializer.
        return result if result.size * prefixes.size.to_i64 > 5000
        result = result.flat_map { |outer| prefixes.map { |p| Noir::URLPath.join(outer, p, :trim_seam) } }.uniq!
      end
      result
    end

    # Follow the value of a block, not every factory mentioned in it.
    # In `let r = r.route(...)` the receiver sees the previous binding.
    private def router_factory(node : RouterNode, source : String, bindings : Noir::RustBindings) : RouterNode?
      256.times do
        node = bindings.resolve(node)
        case Noir::TreeSitter.rust_node_type(node)
        when "block"
          node = block_tail_expression(node) || return
        when "call_expression"
          receiver = chain_receiver(node)
          unless receiver
            fn = Noir::TreeSitter.field(node, "function") || return
            return if bindings.lookup(unwrap_generic_function(fn))
            return node
          end
          method = field_call_name(node, source) || return
          return unless ROUTER_EMIT_NAMES.includes?(method) || NEST_NAMES.includes?(method) ||
                        method.in?("merge", "with_state", "clone", "layer", "route_layer")
          node = receiver
        else
          return
        end
      end
      nil
    end

    private def factory_reference(receiver : RouterNode, source : String) : String?
      fn = Noir::TreeSitter.field(receiver, "function") || return
      fn = unwrap_generic_function(fn)
      return unless Noir::TreeSitter.rust_node_type(fn).in?("identifier", "scoped_identifier")
      Noir::TreeSitter.node_text(fn, source)
    end

    private def returned_factory(function : RouterNode, source : String, bindings : Noir::RustBindings) : String?
      body = Noir::TreeSitter.field(function, "body") || return
      tail = block_tail_expression(body) || return
      receiver = router_factory(tail, source, bindings) || return
      factory_reference(receiver, source)
    end

    # Record only the callee spelling. Resolving it here could recursively
    # request this same import index before the engine has cached it.
    protected def parse_rust_imports(file : String, source : String) : Noir::RustUseImports::Imports
      graph = @indexing_graph
      return super unless graph
      graph.indexed.add(file)
      return super unless source.includes?("Router")

      Noir::TreeSitter.parse_rust(source) do |root|
        imports = Noir::RustUseImports.parse(root, source)
        bindings = nil.as(Noir::RustBindings?)
        Noir::TreeSitter.each_named_child(root) do |function|
          next unless Noir::TreeSitter.rust_node_type(function) == "function_item"
          next unless router_type?(Noir::TreeSitter.field(function, "return_type"), source)
          name = function_name(function, source).try(&.lchop("r#")) || next
          span = imports.fns[name]? || next
          next unless span.start == LibTreeSitter.ts_node_start_byte(function)
          bindings ||= Noir::RustBindings.new(source, Noir::RustCfg.test_regions(source), immutable_only: true)
          if ref = returned_factory(function, source, bindings)
            graph.returns[{file, name}] = ref
          end
        end
        return imports
      end
      Noir::RustUseImports::Imports.new
    end

    # Only expand factories reached by a mount. An analyzer reused with
    # warm imports may have no live tree for this scan's prefix index.
    private def follow_returned_routers(graph : NestGraph)
      while entry = graph.factories.pop?
        file, name = entry
        begin
          ref = graph.returns[entry]?
          unless graph.indexed.includes?(file)
            span = rust_imports(file).fns[name]? || next
            with_rust_function(file, name, span.line) do |function, source, _|
              next unless router_type?(Noir::TreeSitter.field(function, "return_type"), source)
              bindings = Noir::RustBindings.new(source, Noir::RustCfg.test_regions(source), immutable_only: true)
              ref = returned_factory(function, source, bindings)
            end
          end
          next unless ref
          base = crate_scope_for(file)
          add_cross_edge(graph, {base, file, name}, ref, "", base, file, returned: true)
        rescue e
          logger.debug "axum returned router error #{file}::#{name}: #{e}"
        end
      end
    end

    private def add_cross_edge(graph : NestGraph,
                               parent : NestScopedKey,
                               ref : String,
                               prefix : String,
                               base : String,
                               fpath : String, *, returned = false)
      local = false
      if target = resolve_rust_fn(ref, fpath)
        file, leaf, _ = target
        # Keep a local factory as a bridge to its cross-file descendants.
        # Its own registrations are still handled by the per-file walk.
        local = !returned && Noir::PathScope.expand(file) == Noir::PathScope.expand(fpath)
        child = {crate_scope_for(file), file, leaf}
        key = {file, leaf}
        graph.factories << key if graph.seen.add?(key)
      elsif target = associated_router_fn(ref, fpath)
        file, name = target
        child = {crate_scope_for(file), file, name}
      else
        return if returned
        parts = ref.split("::")
        return if parts.size < 2 || parts.last == "new"
        mod, leaf = parts[-2], parts.last
        child = {base, mod, leaf}
      end

      record_cross_edge(graph, parent, child, prefix, local)
    end

    private def record_cross_edge(graph : NestGraph, parent : NestScopedKey, child : NestScopedKey, prefix : String, local : Bool)
      return if parent == child
      edge = NestEdge.new(child, prefix, local)
      bucket = (graph.edges[parent] ||= [] of NestEdge)
      bucket << edge unless bucket.includes?(edge)
    end

    # Resolve the owner through imports and re-exports. The receiving
    # file's function index still has to contain this exact inherent method.
    private def associated_router_fn(ref : String, fpath : String) : Tuple(String, String)?
      owner, _, method = ref.rpartition("::")
      return if owner.empty?
      file, type = resolve_rust_type(owner, fpath) || return
      {file, "#{type}::#{method}"}
    end

    # `{file, leaf}` of the fn a router-builder call names, followed through
    # `use` imports, aliases, re-exports and workspace crate names.
    private def resolve_router_fn(call : LibTreeSitter::TSNode, source : String, fpath : String) : Tuple(String, String)?
      base_call = innermost_router_call(call, source) || return
      fn = Noir::TreeSitter.field(base_call, "function") || return
      fn = unwrap_generic_function(fn)
      return unless Noir::TreeSitter.rust_node_type(fn).in?("identifier", "scoped_identifier")
      file, leaf, _ = resolve_rust_fn(Noir::TreeSitter.node_text(fn, source), fpath) || return
      {file, leaf}
    end

    private def propagate_cross_prefix(root : NestScopedKey,
                                       edges : Hash(NestScopedKey, Array(NestEdge)),
                                       index : Hash(NestScopedKey, Array(String)))
      # Local and imported builders can now alternate at arbitrary depth.
      # Keep cycle detection path-local and share work across diamond paths.
      active = Set(NestScopedKey).new
      seen = Set(Tuple(NestScopedKey, String)).new
      stack = [{root, "", false}]
      while entry = stack.pop?
        parent, prefix, leaving = entry
        if leaving
          active.delete(parent)
          next
        end
        next if active.includes?(parent) || !seen.add?({parent, prefix})
        children = edges[parent]? || next
        active.add(parent)
        stack << {parent, prefix, true}
        children.each do |edge|
          composed = if edge.prefix.empty?
                       prefix
                     elsif prefix.empty?
                       edge.prefix
                     else
                       nest_join(prefix, edge.prefix)
                     end
          add_cross_prefix(index, edge.child, composed) unless edge.local
          stack << {edge.child, composed, false}
        end
      end
    end

    private def add_cross_prefix(index : Hash(NestScopedKey, Array(String)),
                                 key : NestScopedKey,
                                 prefix : String)
      return if prefix.empty?
      bucket = (index[key] ||= [] of String)
      bucket << prefix unless bucket.includes?(prefix)
    end

    # Use exact files for resolved mounts. Separate modules can each
    # re-export a routes.rs with the same factory name. Only unresolved
    # scoped calls still use the module basename as a fallback.
    private def file_cross_nest_prefixes(path : String) : Hash(String, Array(String))
      result = Hash(String, Array(String)).new
      idx = @cross_nest_prefix
      return result if idx.nil? || idx.empty?
      base = crate_scope_for(path)
      mod = primary_module(path)
      idx.each do |key, prefixes|
        kbase, kmod, kleaf = key
        next unless kbase == base && (kmod == path || kmod == mod)
        (result[kleaf] ||= [] of String).concat(prefixes).uniq!
      end
      result
    end

    private def node_byte_range(node : LibTreeSitter::TSNode) : ByteRange
      {
        LibTreeSitter.ts_node_start_byte(node).to_i,
        LibTreeSitter.ts_node_end_byte(node).to_i,
      }
    end

    private def node_inside_byte_ranges?(node : LibTreeSitter::TSNode, ranges : Array(ByteRange)) : Bool
      return false if ranges.empty?

      start_byte = LibTreeSitter.ts_node_start_byte(node).to_i
      Noir::RustCfg.region_contains_byte?(start_byte, ranges)
    end

    private def innermost_router_call(call : LibTreeSitter::TSNode, source : String) : LibTreeSitter::TSNode?
      return unless Noir::TreeSitter.rust_node_type(call) == "call_expression"

      # Iterative: a long receiver chain would overflow a recursive descent.
      loop do
        fn = Noir::TreeSitter.field(call, "function")
        return call unless fn

        fn = unwrap_generic_function(fn)
        return call unless Noir::TreeSitter.rust_node_type(fn) == "field_expression"

        receiver = Noir::TreeSitter.field(fn, "value")
        return call unless receiver && Noir::TreeSitter.rust_node_type(receiver) == "call_expression"

        call = receiver
      end
    end

    private def unwrap_generic_function(node : LibTreeSitter::TSNode) : LibTreeSitter::TSNode
      return node unless Noir::TreeSitter.rust_node_type(node) == "generic_function"

      Noir::TreeSitter.field(node, "function") || node
    end

    # A mounted value can combine an initializer, later assignments, and
    # router inputs forwarded through local factories. All nodes borrow the
    # current parse tree, including the cache shared by the builder walks.
    private alias RouterNode = LibTreeSitter::TSNode
    private alias MountTarget = Tuple(String?, RouterNode)

    private class RouterBindings < Noir::RustBindings
      getter mounts = {} of ByteRange => Array(MountTarget)
      getter forwarded = Set(ByteRange).new
      getter updates = Set(ByteRange).new
      getter discarded = [] of ByteRange
      getter functions : Hash(String, RouterNode)?
      getter? inline_modules : Bool

      def initialize(source : String, regions : Array(ByteRange), @functions : Hash(String, RouterNode)?,
                     @file_imports : Noir::RustUseImports::Imports? = nil)
        super(source, regions)
        @has_mut = source.includes?("mut")
        @inline_modules = !!@functions.try(&.each_key.any?(&.includes?("::")))
      end

      # Repeated walks of the same tree see the same lexical scope at
      # this position. Cache misses too, without sharing across files.
      @mount_prefixes : Hash(Int32, String?)?

      def mount_prefix(node : RouterNode, &) : String?
        memo = @mount_prefixes ||= {} of Int32 => String?
        key = LibTreeSitter.ts_node_start_byte(node).to_i
        memo.fetch(key) { memo[key] = yield }
      end

      @imports : Hash(ByteRange, Noir::RustUseImports::Imports)?

      # `use` declarations in a block take precedence over the module's,
      # and imports in the parent module are not inherited.
      def resolve_import(node : RouterNode, ref : String, *, callable = false) : String?
        return ref if ref.starts_with?("::")
        head, _, tail = ref.partition("::")
        scopes = @imports ||= {} of ByteRange => Noir::RustUseImports::Imports
        while parent = immutable.lexical_parent(node)
          node = parent
          kind = Noir::TreeSitter.rust_node_type(node)
          if tail.empty? && kind.in?("function_item", "closure_expression")
            if params = Noir::TreeSitter.field(node, "parameters")
              Noir::TreeSitter.each_named_child(params) do |param|
                pattern = Noir::TreeSitter.field(param, "pattern") || param
                return if Noir::TreeSitter.node_text(pattern, @source) == head
              end
            end
          end
          if kind == "declaration_list"
            owner = Noir::TreeSitter.parent(node) || return
            next unless Noir::TreeSitter.rust_node_type(owner) == "mod_item"
          elsif kind != "block" && kind != "source_file"
            next
          end
          key = {LibTreeSitter.ts_node_start_byte(node).to_i, LibTreeSitter.ts_node_end_byte(node).to_i}
          # A re-parsed function slice lacks the module's use declarations.
          imports = scopes[key] ||= (kind == "source_file" ? @file_imports : nil) || Noir::RustUseImports.parse(node, @source)
          return if tail.empty? && kind == "block" && (imports.fns.has_key?(head) || imports.ambiguous_fns.includes?(head))
          return if imports.ambiguous.includes?(head) || imports.declared_types.includes?(head) || (imports.mods.includes?(head) && !(callable && tail.empty?))
          if imported = imports.names[head]?
            return tail.empty? ? imported : "#{imported}::#{tail}"
          end
          break if kind == "declaration_list"
        end
        ref
      end

      @immutable : Noir::RustBindings?

      def immutable : Noir::RustBindings
        @immutable ||= Noir::RustBindings.new(@source, @test_regions, immutable_only: true)
      end

      # Only direct sibling assignments are unconditional. A clone used
      # earlier must not see a write made later to the original binding.
      @writes = {} of Int32 => Array(RouterNode)
      @indexed = Set(Int32).new

      def test_only?(node : RouterNode) : Bool
        RustEngine.inside_test_region?(node, @test_regions)
      end

      def writes(binding : Binding, value : RouterNode) : Array(RouterNode)?
        return unless @has_mut
        declaration = Noir::TreeSitter.parent(value) || return
        mutable = false
        Noir::TreeSitter.each_named_child(declaration) do |child|
          mutable = true if Noir::TreeSitter.rust_node_type(child) == "mutable_specifier"
        end
        return unless mutable
        owner = Noir::TreeSitter.parent(declaration) || return
        index_writes(owner) if @indexed.add?(LibTreeSitter.ts_node_start_byte(owner).to_i)
        @writes[binding.id]?
      end

      private def index_writes(owner : RouterNode)
        Noir::TreeSitter.each_named_child(owner) do |statement|
          next unless Noir::TreeSitter.rust_node_type(statement) == "expression_statement"
          next if RustEngine.inside_test_region?(statement, @test_regions)
          assignment = Noir::TreeSitter.first_named_arg(statement) || next
          next unless Noir::TreeSitter.rust_node_type(assignment) == "assignment_expression"
          left = Noir::TreeSitter.field(assignment, "left") || next
          binding = lookup(left) || next
          next if binding.id < LibTreeSitter.ts_node_start_byte(owner).to_i
          right = Noir::TreeSitter.field(assignment, "right") || next
          (@writes[binding.id] ||= [] of RouterNode) << right
        end
      end
    end

    private class RouterInputs
      getter arguments : Hash(String, RouterNode)
      getter caller : RouterInputs?
      getter function : String

      def initialize(@arguments : Hash(String, RouterNode), @caller : RouterInputs?, @function : String)
      end
    end

    # Match parameters by position, then follow only those reached from the
    # returned builder. State values and unused arguments are not routers.
    private def router_inputs(call : RouterNode, source : String, bindings : RouterBindings,
                              caller : RouterInputs?) : Tuple(RouterNode, RouterInputs)?
      functions = bindings.functions || return
      fn = Noir::TreeSitter.field(call, "function") || return
      fn = unwrap_generic_function(fn)
      kind = Noir::TreeSitter.rust_node_type(fn)
      return unless kind == "identifier" || (bindings.inline_modules? && kind == "scoped_identifier")
      name = Noir::TreeSitter.node_text(fn, source)
      if bindings.inline_modules?
        name = inline_factory(fn, name, source, bindings) || return
      end
      function = functions[name]? || return
      return if bindings.lookup(fn)
      router_parameters(function, args: named_arguments(call), source: source, name: name, caller: caller)
    end

    private def router_type?(node : RouterNode?, source : String) : Bool
      !!node && Noir::TreeSitter.node_text(node, source).matches?(/^(?:\w+::)*Router\b/)
    end

    private def router_parameters(function : RouterNode, args : Array(RouterNode), source : String,
                                  name : String, caller : RouterInputs?) : Tuple(RouterNode, RouterInputs)?
      return unless router_type?(Noir::TreeSitter.field(function, "return_type"), source)
      cursor = caller
      while cursor
        return if cursor.function == name
        cursor = cursor.caller
      end

      parameters = Noir::TreeSitter.field(function, "parameters") || return
      params = named_children(parameters)
      return unless params.size == args.size
      inputs = {} of String => RouterNode
      params.each_with_index do |param, i|
        next unless router_type?(Noir::TreeSitter.field(param, "type"), source)
        pattern = Noir::TreeSitter.field(param, "pattern") || next
        next unless Noir::TreeSitter.rust_node_type(pattern) == "identifier"
        inputs[Noir::TreeSitter.node_text(pattern, source)] = args[i]
      end
      return if inputs.empty?
      body = Noir::TreeSitter.field(function, "body") || return
      tail = block_tail_expression(body) || return
      {tail, RouterInputs.new(inputs, caller, name)}
    end

    # Mutually exclusive feature blocks can each be the tail expression
    # after cfg expansion. Tree-sitter wraps earlier blocks as statements.
    private def each_block_result(block : RouterNode, source : String, bindings : RouterBindings, &)
      tail = block_tail_expression(block) || return
      conditional = false
      Noir::TreeSitter.each_named_child(block) do |statement|
        case Noir::TreeSitter.rust_node_type(statement)
        when "attribute_item"
          conditional ||= Noir::TreeSitter.node_text(statement, source).matches?(/\bcfg\s*[(\/]/)
          next
        when "line_comment", "block_comment"
          next
        end
        if conditional
          candidate = Noir::TreeSitter.rust_node_type(statement) == "expression_statement" ? first_named_child(statement) : statement
          if candidate && candidate != tail && Noir::TreeSitter.rust_node_type(candidate) == "block" && !bindings.test_only?(candidate)
            yield candidate
          end
        end
        conditional = false
      end
      yield tail unless bindings.test_only?(tail)
    end

    private def mount_targets(arg : RouterNode, prefix : String?, source : String, path : String,
                              bindings : RouterBindings) : Array(MountTarget)
      key = node_byte_range(arg)
      if cached = bindings.mounts[key]?
        return cached
      end
      targets = [] of MountTarget
      stack = [{arg, prefix, nil.as(RouterInputs?)}]
      # Bound alias chains and branching helper graphs independently of the
      # file-wide work queue. A frame always resolves its own formal names.
      256.times do
        node, current, frame = stack.pop? || break
        case Noir::TreeSitter.rust_node_type(node)
        when "block"
          each_block_result(node, source, bindings) { |value| stack << {value, current, frame} }
        when "parenthesized_expression"
          inner = Noir::TreeSitter.first_named_arg(node) || next
          stack << {inner, current, frame}
        when "identifier"
          if binding = bindings.lookup(node)
            value = binding.value || next
            writes = bindings.writes(binding, value)
            unless writes
              # A shadowing declaration can extend the previous value.
              # Its receiver is outside the returned call's subtree.
              if (first = innermost_router_call(value, source)) && (receiver = chain_receiver(first))
                if (previous = bindings.lookup(receiver)) && extends_router?(value, previous, source, bindings)
                  stack << {receiver, current, frame}
                end
              end
              stack << {value, current, frame}
              next
            end
            parts = [value]
            writes.each do |rhs|
              break if LibTreeSitter.ts_node_end_byte(rhs) > LibTreeSitter.ts_node_start_byte(node)
              if extends_router?(rhs, binding, source, bindings)
                bindings.updates.add(node_byte_range(rhs))
                parts << rhs
              elsif replaces_router?(rhs, binding, bindings)
                parts.each { |old| bindings.discarded << node_byte_range(old) }
                parts = [rhs]
              end
            end
            parts.reverse_each { |part| stack << {part, current, frame} }
          elsif frame && (input = frame.arguments[Noir::TreeSitter.node_text(node, source)]?)
            stack << {input, current, frame.caller}
          end
        when "call_expression"
          if receiver = wrapped_router(node, source)
            stack << {receiver, current, frame}
          elsif forwarded = router_inputs(node, source, bindings, frame)
            tail, inputs = forwarded
            bindings.forwarded.add(node_byte_range(node))
            targets << {current, node}
            stack << {tail, current, inputs}
          elsif frame
            # Local helper registrations are emitted by the normal function
            # queue. Here only trace inputs back to their caller.
            each_router_input(node, source, path, current) { |child, nested| stack << {child, nested, frame} }
          else
            targets << {current, node}
            if inputs = external_router_inputs(node, current, source, path, bindings)
              bindings.forwarded.add(node_byte_range(node))
              inputs.each { |nested, input| stack << {input, nested, frame} }
            end
          end
        else
          targets << {current, node} unless frame
        end
      end
      bindings.mounts[key] = targets
    end

    private def each_router_input(node : RouterNode, source : String, path : String, current : String?, &)
      if mount = extract_mount_call(node, source, path)
        suffix, child = mount
        yield child, suffix ? nest_join(current || "", suffix) : current
      end
      if receiver = chain_receiver(node)
        yield receiver, current
      end
    end

    # Inspect only the resolved function, never the entire external file.
    # Return caller arguments and owned prefixes, not nodes from the callee.
    private def external_router_inputs(call : RouterNode, prefix : String?, source : String, path : String, caller : RouterBindings) : Array(MountTarget)?
      fn = Noir::TreeSitter.field(call, "function") || return
      return unless Noir::TreeSitter.rust_node_type(fn).in?("identifier", "scoped_identifier")
      args = named_arguments(call)
      return if args.empty? || caller.lookup(fn)
      name = Noir::TreeSitter.node_text(fn, source)
      file, leaf, line = resolve_rust_fn(name, path) || return
      return if file == path
      with_rust_function(file, leaf, line) do |function, text, _|
        tail, inputs = router_parameters(function, args, text, leaf, nil) || next
        bindings = Noir::RustBindings.new(text, Noir::RustCfg.test_regions(text))
        result = [] of MountTarget
        stack = [{tail, prefix}]
        256.times do
          node, current = stack.pop? || break
          node = bindings.resolve(node)
          case Noir::TreeSitter.rust_node_type(node)
          when "identifier"
            if input = inputs.arguments[Noir::TreeSitter.node_text(node, text)]?
              result << {current, input}
            end
          when "call_expression"
            each_router_input(node, text, file, current) { |child, nested| stack << {child, nested} }
          end
        end
        return result
      end
      nil
    end

    # A new binding or a factory call replaces the old value. If the
    # factory takes the previous router, the input walk reaches it again
    # at the earlier use site. A state or layer change alone keeps it.
    private def replaces_router?(node : RouterNode, binding : Noir::RustBindings::Binding, bindings : RouterBindings) : Bool
      while Noir::TreeSitter.rust_node_type(node) == "call_expression"
        receiver = chain_receiver(node) || return true
        node = receiver
      end
      Noir::TreeSitter.rust_node_type(node) == "identifier" && bindings.lookup(node).try(&.id) != binding.id
    end

    private def extends_router?(node : RouterNode, binding : Noir::RustBindings::Binding, source : String, bindings : RouterBindings) : Bool
      adds_routes = false
      while Noir::TreeSitter.rust_node_type(node) == "call_expression"
        name = field_call_name(node, source) || return false
        if ROUTER_EMIT_NAMES.includes?(name) || NEST_NAMES.includes?(name) || name == "merge"
          adds_routes = true
        elsif !name.in?("layer", "route_layer", "with_state", "clone")
          return false
        end
        node = chain_receiver(node) || return false
      end
      adds_routes && bindings.lookup(node).try(&.id) == binding.id
    end

    # Both Router and MethodRouter keep their registrations through
    # clone, state injection and middleware. Never visit the state as a router.
    private def wrapped_router(call : LibTreeSitter::TSNode, source : String) : LibTreeSitter::TSNode?
      case field_call_name(call, source)
      when "clone"                              then chain_receiver(call) if named_arguments(call).empty?
      when "with_state", "layer", "route_layer" then chain_receiver(call) if named_arguments(call).size == 1
      end
    end

    # Build `{base_path, module, handler_leaf} => [nest prefix]` from the OpenApiRouter
    # composition: `.nest("/p", mod_routes::create_routes())` mounts a
    # collector fn, whose `.routes(routes!(mod::handler))` calls list the
    # handlers. The nest chain is threaded across files (and through nested
    # `.nest()` inside collectors).
    private def finalize_utoipa_prefix_index(nest_edges : Hash(UtoipaScopedKey, Array(UtoipaNestEdge)),
                                             nested_set : Set(UtoipaScopedKey),
                                             fn_routes : Hash(UtoipaScopedKey, Array(UtoipaRoute))) : Hash(UtoipaScopedKey, Array(String))
      ext = Hash(UtoipaScopedKey, Array(String)).new
      nested_set.each { |f| resolve_nest_external(f, nest_edges, nested_set, ext, Set(UtoipaScopedKey).new) }

      index = Hash(UtoipaScopedKey, Array(String)).new
      fn_routes.each do |fnkey, leaves|
        prefixes = ext[fnkey]? || [""]
        leaves.each do |route|
          key = {fnkey[0], route.mod || fnkey[1], route.leaf}
          bucket = (index[key] ||= [] of String)
          prefixes.each do |outer|
            path = route.prefix.empty? ? outer : Noir::URLPath.join(outer, route.prefix, :trim_seam)
            bucket << path unless bucket.includes?(path)
          end
        end
      end
      index
    end

    private def collect_utoipa_fns(root : LibTreeSitter::TSNode, source : String, base : String, file_mod : String, fpath : String,
                                   test_regions : Array(Tuple(Int32, Int32)),
                                   ranges : NestRanges,
                                   nest_edges : Hash(UtoipaScopedKey, Array(UtoipaNestEdge)),
                                   nested_set : Set(UtoipaScopedKey),
                                   fn_routes : Hash(UtoipaScopedKey, Array(UtoipaRoute)))
      walk(root) do |n|
        next unless Noir::TreeSitter.rust_node_type(n) == "function_item"
        next if RustEngine.inside_test_region?(n, test_regions)
        name_node = Noir::TreeSitter.field(n, "name")
        body = Noir::TreeSitter.field(n, "body")
        next unless name_node && body
        fn_key = {base, file_mod, Noir::TreeSitter.node_text(name_node, source)}
        walk(body) do |c|
          case Noir::TreeSitter.rust_node_type(c)
          when "macro_invocation"
            next if RustEngine.inside_test_region?(c, test_regions)
            # Each routes! collector can belong to a different local router.
            enclosing_nest_prefixes(c, ranges).each do |prefix|
              collect_utoipa_routes_leaves(c, source, prefix, fn_key, fn_routes)
            end
          when "call_expression"
            fnf = Noir::TreeSitter.field(c, "function")
            next unless fnf && Noir::TreeSitter.rust_node_type(fnf) == "field_expression"
            fld = Noir::TreeSitter.field(fnf, "field")
            next unless fld && Noir::TreeSitter.node_text(fld, source) == "nest"
            args = Noir::TreeSitter.field(c, "arguments")
            next unless args
            named = [] of LibTreeSitter::TSNode
            Noir::TreeSitter.each_named_arg(args) { |a| named << a }
            next if named.size < 2
            prefix = resolve_rust_str(named[0], source, fpath)
            next unless prefix
            child_key = nest_child_key(named[1], source, base, file_mod, fpath)
            next unless child_key
            (nest_edges[fn_key] ||= [] of UtoipaNestEdge) << {child_key, prefix}
            nested_set.add(child_key)
          end
        end
      end
    end

    private def nest_child_key(node : LibTreeSitter::TSNode, source : String, base : String, file_mod : String, fpath : String) : UtoipaScopedKey?
      return unless Noir::TreeSitter.rust_node_type(node) == "call_expression"
      if target = resolve_router_fn(node, source, fpath)
        file, leaf = target
        return {crate_scope_for(file), primary_module(file), leaf}
      end
      fn = Noir::TreeSitter.field(node, "function")
      return unless fn
      case Noir::TreeSitter.rust_node_type(fn)
      when "scoped_identifier"
        segs = Noir::TreeSitter.node_text(fn, source).split("::")
        segs.size >= 2 ? {base, segs[-2], segs[-1]} : {base, file_mod, segs[-1]}
      when "identifier"
        {base, file_mod, Noir::TreeSitter.node_text(fn, source)}
      end
    end

    private def collect_utoipa_routes_leaves(macro_node : LibTreeSitter::TSNode, source : String, prefix : String,
                                             fn_key : UtoipaScopedKey, fn_routes : Hash(UtoipaScopedKey, Array(UtoipaRoute)))
      mname = Noir::TreeSitter.field(macro_node, "macro")
      return unless mname && Noir::TreeSitter.node_text(mname, source).split("::").last == "routes"
      tt = nil.as(LibTreeSitter::TSNode?)
      Noir::TreeSitter.each_named_child(macro_node) { |c| tt = c if Noir::TreeSitter.rust_node_type(c) == "token_tree" }
      return unless token_tree = tt
      text = Noir::TreeSitter.node_text(token_tree, source)
      inner = text.strip
      inner = inner[1..] if inner.starts_with?('(') || inner.starts_with?('[')
      inner = inner[0...-1] if inner.ends_with?(')') || inner.ends_with?(']')
      inner = inner.gsub(/\/\/[^\n]*/, " ").gsub(%r{/\*.*?\*/}m, " ")
      bucket = (fn_routes[fn_key] ||= [] of UtoipaRoute)
      inner.split(',').each do |raw|
        m = raw.match(/([A-Za-z_]\w*(?:\s*::\s*[A-Za-z_]\w*)*)/)
        next unless m
        segs = m[1].split("::").map(&.strip)
        bucket << UtoipaRoute.new(segs[-1], segs.size >= 2 ? segs[-2] : nil, prefix)
      end
    end

    private def resolve_nest_external(name : UtoipaScopedKey,
                                      edges : Hash(UtoipaScopedKey, Array(UtoipaNestEdge)),
                                      nested_set : Set(UtoipaScopedKey),
                                      ext : Hash(UtoipaScopedKey, Array(String)),
                                      stack : Set(UtoipaScopedKey)) : Array(String)
      if cached = ext[name]?
        return cached
      end
      return [""] unless nested_set.includes?(name)
      return [] of String if stack.includes?(name)
      stack.add(name)
      result = [] of String
      edges.each do |parent, lst|
        lst.each do |child, prefix|
          next unless child == name
          resolve_nest_external(parent, edges, nested_set, ext, stack).each do |pe|
            joined = Noir::URLPath.join(pe, prefix, :trim_seam)
            result << joined unless result.includes?(joined)
          end
        end
      end
      stack.delete(name)
      final = result.empty? ? [""] : result
      ext[name] = final
      final
    end

    # Walk `node`'s children pairing each `attribute_item` with the
    # `function_item` it decorates (skipping doc comments / other attrs).
    private def each_attribute_pair(node : LibTreeSitter::TSNode, &block : LibTreeSitter::TSNode, LibTreeSitter::TSNode ->)
      named = [] of LibTreeSitter::TSNode
      Noir::TreeSitter.each_named_child(node) { |c| named << c }
      named.each_with_index do |child, idx|
        if Noir::TreeSitter.rust_node_type(child) == "attribute_item"
          (idx + 1...named.size).each do |i|
            nxt = named[i]
            case Noir::TreeSitter.rust_node_type(nxt)
            when "function_item"
              block.call(child, nxt)
              break
            when "attribute_item", "line_comment", "block_comment"
              next
            else
              break
            end
          end
        end
        each_attribute_pair(child, &block)
      end
    end
  end
end
