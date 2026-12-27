require "../../engines/rust_engine"
require "../../../ext/tree_sitter/tree_sitter"
require "../../../miniparsers/rust_callee_extractor_ts"
require "../../../miniparsers/rust_routes_macro_extractor"
require "../../../miniparsers/rust_code_view"

module Analyzer::Rust
  # actix-web analyzer (tree-sitter port). actix-web wires routes via
  # `#[get("/path")]` / `#[post(...)]` attribute macros that sit as
  # **siblings** of the `function_item` they decorate (this is how
  # tree-sitter-rust models outer attributes — they aren't children of
  # the item they attach to). The analyzer walks every container and
  # pairs each routing attribute with the function_item that follows
  # it, skipping intermediate attribute_items and doc comments.
  class ActixWeb < RustEngine
    analyzer_for "rust_actix_web"

    def extract_path_params(route : String, endpoint : Endpoint)
      Noir::URLPath.add_params(endpoint, route, Noir::URLPath::BRACE_FLAT_CONSTRAINT)
    end

    # Only files inside a crate that depends on `actix-web`. See
    # `RustEngine#crate_dependencies` — without this every Rust analyzer
    # sees every `.rs` file in the scan.
    protected def crate_dependencies : Array(String)
      ["actix-web"]
    end

    alias GlobalFunctionEntry = NamedTuple(name: String, path: String, hints: Array(String), params_text: String?, callees: Array(Noir::RustCalleeExtractor::Entry))

    # Whitespace and comments can separate a method from its arguments.
    # Leave confirmation of the receiver and call to the syntax tree.
    CONFIGURE_CALL_RE = /\bconfigure\s*[(\/]/
    SERVICE_CALL_RE   = /\bservice\s*[(\/]/
    SCOPE_CALL_RE     = /\bscope\s*[(\/]/

    BUILDER_PASS_EVIDENCE_RE = /\b(?:route|resource)\s*[(\/]/

    # Cross-file scope registrations: `web::scope("/auth").service(mod::handler)`
    # frequently mounts a `#[get("/x")]` handler that lives in a *different*
    # file (the scope tree sits in `main.rs` / a router-setup module, the
    # `#[get]` handler in `api/<mod>.rs`). The per-file scope pass below only
    # sees same-file registrations, so those handlers lose their prefix
    # (`/x` instead of `/auth/v1/x`). `analyze` walks every file once up
    # front to record each **module-qualified** `.service(mod::handler)`
    # registration's fully composed prefix; `analyze_file` then falls back to
    # this index when a handler isn't registered in its own file. Only
    # qualified (`mod::handler`) refs are globalised — bare `.service(handler)`
    # refs stay file-local so identically named handlers across the standalone
    # sub-apps of an example monorepo don't cross-contaminate.
    @cross_file_scope_regs : Array(NamedTuple(base: String, ref: String, prefix: String))? = nil
    # Registrations whose ref resolved (`RustEngine#resolve_rust_fn`) to a fn:
    # `target_key(file, fn)` => prefixes. Matched exactly, so a bare name
    # brought in by `use` keeps its scope and no other file borrows it.
    @cross_file_scope_targets = {} of String => Array(String)

    alias ConfigureEntry = NamedTuple(base: String, ref: String, target: String?, prefix: String, source_path: String, encl: String?)

    # Cross-file `.configure()` prefixes. A scope delegates its body to a
    # function in another file: `web::scope("/auth").configure(|cfg|
    # auth_service::configure_server(cfg, ...))` /
    # `web::scope("/api").configure(graphql_server::configure_endpoint)`. The
    # builder routes (`cfg.service(web::resource("/x").route(...))`) live in
    # that function's file, with no visible scope, so they lose the `/auth` /
    # `/api` prefix. `analyze` records each configured fn's scope prefix(es)
    # up front; the builder pass prepends them to routes emitted inside the fn.
    # Unresolved refs live in the array, resolved ones in the target index.
    @configure_fn_prefix : Array(ConfigureEntry)? = nil
    @configure_targets = {} of String => Array(ConfigureEntry)
    @global_function_index : Array(GlobalFunctionEntry)? = nil

    # `#[routes::routes(...)]` tables (Meilisearch): table owner => the full
    # prefixes it is mounted at, composed through `sub(Owner)` entries.
    @routes_macro_prefixes : Hash(String, Array(String))? = nil

    # Keep decoded entries only for this scan. Both mount resolution and
    # endpoint emission consume the same tables.
    @routes_macro_tables = {} of String => Array(Noir::RustRoutesMacro::Table)

    def analyze
      # FileScanEngine appends to result. Keep earlier scan results intact.
      @result = [] of Endpoint unless result.empty?
      @resolved_handler_contexts.clear
      @routes_macro_tables.clear
      @routes_macro_prefixes = build_routes_macro_prefixes
      # Configure prefixes first: the scope-registration pass threads them.
      @configure_fn_prefix = build_configure_fn_prefix
      @cross_file_scope_regs = build_cross_file_scope_registrations
      @global_function_index = nil
      super
    ensure
      @routes_macro_tables.clear
      @routes_macro_prefixes = nil
    end

    def analyze_file(path : String) : Array(Endpoint)
      endpoints = [] of Endpoint
      source = read_file_content(path)
      include_callee = callees_needed?
      builder = source.matches?(BUILDER_PASS_EVIDENCE_RE)
      unless builder || route_attribute_candidate?(source)
        return routes_macro_endpoints(path, source, include_callee)
      end
      test_regions = RustEngine.collect_cfg_test_regions(source)
      if builder && source.includes?("macro_rules") && source.includes?("App::new")
        source = app_builder_source(source, test_regions)
      end

      Noir::TreeSitter.parse_rust(source) do |root|
        scoped_services = collect_service_registrations(root, source, test_regions, path)

        each_routing_pair(root) do |attr, function|
          next if RustEngine.inside_test_region?(attr, test_regions)

          route = extract_route(attr, source)
          next unless route
          route_path, methods, attr_row = route

          handler_name = function_name(function, source)
          prefixes = handler_name ? scoped_services[handler_name]? : nil
          # Same-file scope pass found nothing — the handler is mounted
          # cross-file via `.service(mod::handler)`. Resolve its prefix from
          # the global index (module-qualified, so name clashes stay apart).
          if (prefixes.nil? || prefixes.empty?) && handler_name
            prefixes = lookup_cross_file_prefixes(handler_name, path)
          end

          methods.each do |method|
            if prefixes && !prefixes.empty?
              prefixes.each do |prefix|
                endpoint_path = scoped_route_path(prefix, route_path)
                endpoints << build_attribute_endpoint(endpoint_path, method, attr_row, path, function, source, include_callee)
              end
            else
              endpoints << build_attribute_endpoint(route_path, method, attr_row, path, function, source, include_callee)
            end
          end
        end

        # Second pass: `App::new().route("/path", web::<verb>().to(handler))`
        # and `web::resource("/path").route(web::<verb>().to(handler))`
        # registrations. The attribute walk above only catches the
        # `#[get(...)]` macro form, so manual builder-style routes
        # were silently dropped.
        #
        # Real apps nest these under one or more `scope("/api")` /
        # `scope("/v4")` layers (`scope("/a").service(scope("/b")
        # .route(...))`), so a flat receiver-chain walk only sees the
        # innermost scope. `collect_scope_prefixes` threads the prefix
        # top-down through `.service(...)` once per file; the builder
        # pass then looks up each scope/resource call's *fully composed*
        # prefix. Function index lets us follow `.to(handler)` to the
        # handler body for callee enrichment.
        #
        # Skip the whole builder pass (two extra tree walks) on files that
        # have neither a `.route(` nor a `resource(` — the common
        # attribute-macro-only handler file — so the added scope-prefix
        # machinery costs nothing where it can't apply. `resource(` is needed
        # for the verb-less `web::resource("/p").to(handler)` form.
        if builder
          scope_prefixes = collect_scope_prefixes(root, source, path, test_regions)
          function_index = free_function_index(root, source, test_regions)
          # Map each builder route back to the `.configure`d fn that encloses
          # it (only when there is at least one cross-file configure prefix).
          configure_ranges = configure_active? ? build_fn_ranges(root, source) : nil

          walk_calls(root) do |call|
            next if RustEngine.inside_test_region?(call, test_regions)

            if builder_route = extract_builder_route(call, source, path, scope_prefixes)
              route_paths, methods, handler_name = builder_route
              details = Details.new(PathInfo.new(path, call_line(call)))
              route_paths.flat_map { |route_path| configure_route_paths(route_path, call, configure_ranges, path) }.each do |rp|
                canonical = canonicalize_actix_path(rp)
                methods.each do |raw_verb|
                  RustEngine.fan_out_verbs(raw_verb).each do |verb|
                    endpoint = Endpoint.new(canonical, verb, details)
                    extract_path_params(endpoint.url, endpoint)
                    if handler_name
                      endpoint.handler = attach_builder_handler_context(endpoint, handler_name, function_index, source, path, include_callee)
                    end
                    endpoints << endpoint
                  end
                end
              end
              next
            end

            # `web::resource("/p").to(handler)` (optionally with `.wrap(...)`
            # in between) registers `handler` for any method — actix's
            # verb-less resource form. Emit a single GET so the route
            # surfaces without fanning out seven near-duplicate endpoints.
            # `web::resource("/p").get(h).post(h2)` binds one verb each.
            if resource_to = extract_resource_to(call, source, path, scope_prefixes)
              route_paths, verb, handler_name = resource_to
              details = Details.new(PathInfo.new(path, call_line(call)))
              route_paths.flat_map { |route_path| configure_route_paths(route_path, call, configure_ranges, path) }.each do |rp|
                endpoint = Endpoint.new(canonicalize_actix_path(rp), verb, details)
                extract_path_params(endpoint.url, endpoint)
                if handler_name
                  endpoint.handler = attach_builder_handler_context(endpoint, handler_name, function_index, source, path, include_callee)
                end
                endpoints << endpoint
              end
            end
          end
        end
      end

      endpoints.concat(routes_macro_endpoints(path, source, include_callee))
      endpoints
    end

    # A same-file factory macro may return the entire App. Tree-sitter
    # otherwise treats its routes as opaque tokens. Expose only a single
    # unambiguous arm with a live, unqualified invocation after it. Keep
    # the original byte positions so cfg regions and source locations work.
    private def app_builder_source(source : String, test_regions : Array(Tuple(Int32, Int32))) : String
      masks = [] of Tuple(Int32, Int32)
      Noir::TreeSitter.parse_rust(source) do |root|
        used = {} of String => Int32
        definitions = Hash(String, Int32).new(0)
        Noir::TreeSitter.walk(root) do |node|
          case Noir::TreeSitter.node_type(node)
          when "macro_definition"
            name = Noir::TreeSitter.field(node, "name") || next
            definitions[Noir::TreeSitter.node_text(name, source)] += 1
          when "macro_invocation"
            next if RustEngine.inside_test_region?(node, test_regions)
            name = Noir::TreeSitter.field(node, "macro") || next
            used[Noir::TreeSitter.node_text(name, source)] = node_byte(node)
          end
        end

        Noir::TreeSitter.each_named_child(root) do |node|
          next unless Noir::TreeSitter.node_type(node) == "macro_definition"
          next if RustEngine.inside_test_region?(node, test_regions)
          name = Noir::TreeSitter.field(node, "name") || next
          key = Noir::TreeSitter.node_text(name, source)
          next unless definitions[key] == 1
          finish = LibTreeSitter.ts_node_end_byte(node).to_i
          next unless (used[key]? || -1) >= finish
          arm = app_builder_arm(node, source) || next
          masks << {node_byte(node), node_byte(arm)}
          masks << {LibTreeSitter.ts_node_end_byte(arm).to_i, finish}
        end
      end
      return source if masks.empty?

      String.new(source.bytesize) do |buffer|
        bytes = Slice.new(buffer, source.bytesize)
        source.to_slice.copy_to(bytes)
        masks.each do |start, finish|
          (start...finish).each do |i|
            bytes[i] = ' '.ord.to_u8 unless bytes[i].in?('\n'.ord, '\r'.ord)
          end
        end
        {source.bytesize, 0}
      end
    end

    private def app_builder_arm(node : LibTreeSitter::TSNode, source : String) : LibTreeSitter::TSNode?
      rules = [] of LibTreeSitter::TSNode
      Noir::TreeSitter.each_named_child(node) do |child|
        rules << child if Noir::TreeSitter.node_type(child) == "macro_rule"
      end
      return unless rules.size == 1
      arm = Noir::TreeSitter.field(rules.first, "right") || return
      body = Noir::TreeSitter.node_text(arm, source)
      return unless body.matches?(/\A\{\s*(?:actix_web::)?App::new\s*\(/)
      return if body.includes?("$(")
      arm
    end

    # Resolve sub mounts once in their Cargo scope. A workspace may mount
    # across members, but an unrelated crate's same-named table stays a root.
    private def build_routes_macro_prefixes : Hash(String, Array(String))
      tables = [] of Tuple(String, String, Noir::RustRoutesMacro::Table)
      by_owner = Hash(Tuple(String, String), Array(Tuple(String, String))).new { |h, k| h[k] = [] of Tuple(String, String) }
      accepted_rust_files.each do |file|
        parsed = Noir::RustRoutesMacro.extract(read_file_content(file))
        next if parsed.empty?
        @routes_macro_tables[file] = parsed
        scope = crate_scope_for(file)
        parsed.each do |table|
          key = "#{file}\0#{table.owner}"
          tables << {scope, key, table}
          by_owner[{scope, table.owner}] << {file, key}
        end
      end
      prefixes = Hash(String, Array(String)).new { |h, k| h[k] = [] of String }
      return prefixes if tables.empty?

      edges = Hash(String, Array(Tuple(String, String))).new { |h, k| h[k] = [] of Tuple(String, String) }
      mounted = Set(String).new
      tables.each do |scope, key, table|
        table.entries.each do |entry|
          ref = entry.sub || next
          found = by_owner[{scope, ref.rpartition("::")[2]}]? || next
          if found.size > 1
            narrowed = found.select { |(file, _)| ref_matches_file?(ref, file) }
            found = narrowed unless narrowed.empty?
          end
          found.each do |_, child|
            edges[key] << {entry.path, child}
            mounted << child
          end
        end
      end

      # Cut a back edge before it can manufacture repeated URL segments.
      # A sibling branch may still mount the same table at another prefix.
      active = Set(String).new
      mount = uninitialized Proc(String, String, Int32, Nil)
      mount = ->(key : String, prefix : String, depth : Int32) do
        return if depth > 8 || prefixes[key].size >= 16 || prefixes[key].includes?(prefix)
        return unless active.add?(key)
        prefixes[key] << prefix
        edges[key]?.try &.each { |(path, child)| mount.call(child, prefix + path, depth + 1) }
        active.delete(key)
        nil
      end
      tables.each { |_, key, _| mount.call(key, "", 0) unless mounted.includes?(key) }
      prefixes
    end

    private def routes_macro_endpoints(path : String, source : String, include_callee : Bool) : Array(Endpoint)
      result = [] of Endpoint
      prefixes = @routes_macro_prefixes
      return result if prefixes.nil? || prefixes.empty?
      tables = @routes_macro_tables[path]? || return result
      tables.each do |table|
        owner_prefixes = prefixes["#{path}\0#{table.owner}"]?
        next unless owner_prefixes
        table.entries.each do |entry|
          verb = entry.verb || next
          handler = entry.handler || next
          owner_prefixes.each do |prefix|
            route = prefix + entry.path
            route = "/" if route.empty?
            endpoint = Endpoint.new(canonicalize_actix_path(route), verb, Details.new(PathInfo.new(path, entry.line)))
            extract_path_params(endpoint.url, endpoint)
            if context = resolved_handler_context(handler, path, include_callee)
              context[:params].each { |param| endpoint.push_param(param) }
              attach_rust_callees(endpoint, context[:callees]) if include_callee
              endpoint.handler = context[:handler]
            else
              endpoint.handler = macro_generated_handler(handler, path, source) if entry.generated
            end
            result << endpoint
          end
        end
      end
      result
    end

    # `attr::get` where `pub mod $attr { pub async fn get(..) }` lives in a
    # `macro_rules!` transcriber of this file: the handler is that fn.
    private def macro_generated_handler(ref : String, path : String, source : String) : Handler?
      parts = ref.split("::")
      return unless parts.size == 2 && source.includes?("macro_rules!")
      fn_re = Regex.new("\\bfn\\s+#{Regex.escape(parts[1])}\\b")
      source.scan(/macro_rules!\s+\w+/) do |m|
        rest = source.byte_slice(m.byte_begin)
        stop = rest.index("macro_rules!", 1) || rest.size
        body = rest[0, stop]
        if (fm = fn_re.match(body)) && body.includes?("mod $")
          line = source.byte_slice(0, m.byte_begin).count('\n') + body[0, fm.begin].count('\n') + 1
          return Handler.new(parts[1], path, line)
        end
      end
      nil
    end

    private def build_attribute_endpoint(route_path : String,
                                         method : String,
                                         attr_row : Int32,
                                         file_path : String,
                                         function : LibTreeSitter::TSNode,
                                         source : String,
                                         include_callee : Bool) : Endpoint
      details = Details.new(PathInfo.new(file_path, attr_row))
      endpoint = Endpoint.new(canonicalize_actix_path(route_path), method, details)

      extract_path_params(endpoint.url, endpoint)
      endpoint.handler = rust_handler(function, source, file_path)
      extract_function_params(function, source, endpoint, file_path)
      attach_handler_callees(function, source, file_path, endpoint) if include_callee

      endpoint
    end

    # Actix attribute routes are commonly mounted with
    # `web::scope("/api").service(handler)`. The attribute itself only
    # carries the local path, so the service registration is needed to
    # avoid emitting `/posts` when the real endpoint is `/api/posts`.
    private def collect_service_registrations(root : LibTreeSitter::TSNode,
                                              source : String,
                                              test_regions : Array(Tuple(Int32, Int32)),
                                              file_path : String) : Hash(String, Array(String))
      registrations = {} of String => Array(String)
      return registrations unless source.matches?(SERVICE_CALL_RE)
      collect_service_registrations(root, source, test_regions, file_path, "", registrations)
      registrations
    end

    # `depth` bounds the descent. Most of this walk recurses inside
    # `each_named_child`, whose own guard would catch it, but the
    # `.service(...)` branch recurses on the *receiver* — one level per
    # link of an `App::new().service(a).service(b)...` chain, outside any
    # `each_named_child` block. A generated or adversarial `.rs` file with
    # thousands of chained links would run the fiber stack out, and a
    # stack overflow aborts the whole scan rather than failing one file.
    private def collect_service_registrations(node : LibTreeSitter::TSNode,
                                              source : String,
                                              test_regions : Array(Tuple(Int32, Int32)),
                                              file_path : String,
                                              active_prefix : String,
                                              registrations : Hash(String, Array(String)),
                                              depth : Int32 = 0)
      return if depth > Noir::TreeSitter::MAX_AST_DEPTH

      if Noir::TreeSitter.node_type(node) == "function_item"
        if name = function_name(node, source)
          if prefixes = lookup_configure_prefixes(name, file_path)
            Noir::TreeSitter.each_named_child(node) do |child|
              prefixes.each do |prefix|
                collect_service_registrations(child, source, test_regions, file_path, scoped_route_path(active_prefix, prefix), registrations, depth + 1)
              end
            end
            return
          end
        end
      end

      if Noir::TreeSitter.node_type(node) == "call_expression"
        return if RustEngine.inside_test_region?(node, test_regions)

        if field_call_name(node, source) == "service"
          args = Noir::TreeSitter.field(node, "arguments")
          return unless args
          named = named_children(args)
          return unless named.size == 1

          function = Noir::TreeSitter.field(node, "function")
          return unless function
          receiver = Noir::TreeSitter.field(function, "value")
          receiver_prefix = receiver ? (extract_scope_prefix(receiver, source, file_path) || "") : ""
          service_prefix = scoped_route_path(active_prefix, receiver_prefix)

          service_items(named[0]).each do |item|
            if handler_name = service_handler_name(item, source)
              push_registration(registrations, handler_name, service_prefix)
            else
              collect_service_registrations(item, source, test_regions, file_path, service_prefix, registrations, depth + 1)
            end
          end

          collect_service_registrations(receiver, source, test_regions, file_path, active_prefix, registrations, depth + 1) if receiver
          return
        end
      end

      Noir::TreeSitter.each_named_child(node) do |child|
        collect_service_registrations(child, source, test_regions, file_path, active_prefix, registrations, depth + 1)
      end
    end

    private def push_registration(registrations : Hash(String, Array(String)),
                                  handler_name : String,
                                  prefix : String)
      prefixes = registrations[handler_name] ||= [] of String
      prefixes << prefix unless prefixes.includes?(prefix)
    end

    # `.service(handler)` takes one service; `.service((a, b, scope(...)))`
    # registers a tuple of them at once (actix-web 4 and ntex both implement
    # the service factory for tuples, and ntex code uses the tuple form almost
    # exclusively). Flatten the tuple so each element is treated like a
    # single-service argument.
    private def service_items(node : LibTreeSitter::TSNode) : Array(LibTreeSitter::TSNode)
      return [node] unless Noir::TreeSitter.node_type(node) == "tuple_expression"
      named_children(node)
    end

    private def service_handler_name(node : LibTreeSitter::TSNode, source : String) : String?
      case Noir::TreeSitter.node_type(node)
      when "identifier"
        Noir::TreeSitter.node_text(node, source)
      when "scoped_identifier"
        Noir::TreeSitter.node_text(node, source).split("::").last
      end
    end

    # First pass over the whole project: collect every module-qualified
    # `.service(mod::handler)` registration's fully composed scope prefix.
    # Gated to files that actually carry both a `scope(` and a `.service(`
    # (router-setup files) so handler-only files cost nothing here.
    private def build_cross_file_scope_registrations : Array(NamedTuple(base: String, ref: String, prefix: String))
      regs = [] of NamedTuple(base: String, ref: String, prefix: String)
      @cross_file_scope_targets = {} of String => Array(String)
      accepted_rust_files.each do |path|
        src = read_file_content(path)
        next unless src.matches?(SERVICE_CALL_RE) && (configure_active? || src.matches?(SCOPE_CALL_RE))
        base = crate_scope_for(path)
        begin
          glob_contexts = import_glob_contexts(src)
          test_regions = RustEngine.collect_cfg_test_regions(src)
          Noir::TreeSitter.parse_rust(src) do |root|
            collect_qualified_registrations(root, src, test_regions, "", base, glob_contexts, regs, path)
          end
        rescue e
          logger.debug "actix cross-file scope scan error #{path}: #{e}"
        end
      end
      regs
    end

    # Mirror of `collect_service_registrations`' prefix threading (scopes and
    # the prefixes of an enclosing `.configure`d fn), recording the args a
    # handler in another file can be reached by: a `mod::handler` path, or a
    # bare name that resolves through this file's imports.
    private def collect_qualified_registrations(node : LibTreeSitter::TSNode,
                                                source : String,
                                                test_regions : Array(Tuple(Int32, Int32)),
                                                active_prefix : String,
                                                base : String,
                                                glob_contexts : Array(String),
                                                regs : Array(NamedTuple(base: String, ref: String, prefix: String)),
                                                path : String,
                                                depth : Int32 = 0)
      return if depth > Noir::TreeSitter::MAX_AST_DEPTH

      if Noir::TreeSitter.node_type(node) == "function_item" && (name = function_name(node, source))
        if prefixes = lookup_configure_prefixes(name, path)
          Noir::TreeSitter.each_named_child(node) do |child|
            prefixes.each do |prefix|
              collect_qualified_registrations(child, source, test_regions, scoped_route_path(active_prefix, prefix), base, glob_contexts, regs, path, depth + 1)
            end
          end
          return
        end
      end

      if Noir::TreeSitter.node_type(node) == "call_expression"
        return if RustEngine.inside_test_region?(node, test_regions)

        if field_call_name(node, source) == "service"
          args = Noir::TreeSitter.field(node, "arguments")
          return unless args
          named = named_children(args)
          return unless named.size == 1

          function = Noir::TreeSitter.field(node, "function")
          return unless function
          receiver = Noir::TreeSitter.field(function, "value")
          receiver_prefix = receiver ? (extract_scope_prefix(receiver, source, path) || "") : ""
          service_prefix = scoped_route_path(active_prefix, receiver_prefix)

          service_items(named[0]).each do |arg|
            case Noir::TreeSitter.node_type(arg)
            when "scoped_identifier", "identifier"
              ref = Noir::TreeSitter.node_text(arg, source)
              if target = resolved_fn_target(ref, path)
                prefixes = @cross_file_scope_targets[target] ||= [] of String
                prefixes << service_prefix unless prefixes.includes?(service_prefix)
              elsif ref.includes?("::")
                regs << {base: base, ref: ref, prefix: service_prefix}
              elsif !service_prefix.empty?
                glob_contexts.each do |context|
                  regs << {base: base, ref: "#{context}::#{ref}", prefix: service_prefix}
                end
              end
            else
              collect_qualified_registrations(arg, source, test_regions, service_prefix, base, glob_contexts, regs, path, depth + 1)
            end
          end

          collect_qualified_registrations(receiver, source, test_regions, active_prefix, base, glob_contexts, regs, path, depth + 1) if receiver
          return
        end
      end

      Noir::TreeSitter.each_named_child(node) do |child|
        collect_qualified_registrations(child, source, test_regions, active_prefix, base, glob_contexts, regs, path, depth + 1)
      end
    end

    # `"<expanded file>\0<fn>"` of the fn `ref` names from `from_path`.
    private def resolved_fn_target(ref : String, from_path : String) : String?
      resolve_rust_fn(ref, from_path).try { |(file, name, _)| target_key(file, name) }
    end

    private def target_key(file : String, name : String) : String
      "#{Noir::PathScope.expand(file)}\0#{name}"
    end

    # Resolve a handler function's cross-file scope prefix(es). Matches the
    # global index module-aware: the segment before the leaf in the
    # registration ref (`api_keys::get_api_keys` → `api_keys`) must equal the
    # handler file's module (its filename stem, or the parent dir for
    # `mod.rs`/`lib.rs`/`main.rs`). When no module matches we return nil
    # rather than guess, so a leaf shared by two modules never borrows the
    # wrong prefix.
    private def lookup_cross_file_prefixes(name : String, file_path : String) : Array(String)?
      regs = @cross_file_scope_regs
      return unless regs
      base = crate_scope_for(file_path)
      matched = @cross_file_scope_targets[target_key(file_path, name)]?.try(&.dup) || [] of String
      regs.each do |r|
        next unless r[:base] == base
        next unless ref_leaf(r[:ref]) == name
        matched << r[:prefix] if ref_matches_file?(r[:ref], file_path)
      end
      matched.empty? ? nil : matched.uniq
    end

    # Candidate module names a Rust source file can be referred to by. A
    # plain `foo.rs` is module `foo`; nested app modules are often reached
    # through an alias in the router file (`apps::td_controllers`), so keep
    # parent directory names too (`apps/todo/controllers.rs` → `todo`).
    private def module_hints(path : String) : Array(String)
      base = File.basename(path, ".rs")
      hints = [] of String
      if base == "mod" || base == "lib" || base == "main"
        parent = File.basename(File.dirname(path))
        hints << parent unless parent.empty?
      else
        hints << base
      end
      dir = File.dirname(path)
      3.times do
        parent = File.basename(dir)
        break if parent.empty? || parent == "." || parent == "/"
        hints << parent unless hints.includes?(parent)
        dir = File.dirname(dir)
      end
      hints
    end

    # ── cross-file `.configure(fn)` prefixes ─────────────────────────

    private def configure_active? : Bool
      m = @configure_fn_prefix
      !!(m && !m.empty?) || !@configure_targets.empty?
    end

    # Scan the project for `web::scope("/p").configure(fn)` /
    # `.configure(|cfg| mod::fn(cfg, ...))` and record each configured fn's
    # composed scope prefix(es). A `.configure` inside a fn that is itself
    # configured (`main` mounts `routes::config` under `/api`, which mounts
    # `users::config` under `/users`) is composed under that fn's prefixes.
    private def build_configure_fn_prefix : Array(ConfigureEntry)
      raw = [] of ConfigureEntry
      seen = Set(ConfigureEntry).new
      accepted_rust_files.each do |fpath|
        src = read_file_content(fpath)
        next unless src.matches?(CONFIGURE_CALL_RE)
        base = crate_scope_for(fpath)
        begin
          aliases = import_aliases(src)
          test_regions = RustEngine.collect_cfg_test_regions(src)
          Noir::TreeSitter.parse_rust(src) do |root|
            scope_prefixes = collect_scope_prefixes(root, src, fpath, test_regions)
            fn_ranges = build_fn_ranges(root, src)
            walk_calls(root) do |call|
              next if RustEngine.inside_test_region?(call, test_regions)
              fn = Noir::TreeSitter.field(call, "function")
              next unless fn && Noir::TreeSitter.node_type(fn) == "field_expression"
              fld = Noir::TreeSitter.field(fn, "field")
              next unless fld && Noir::TreeSitter.node_text(fld, src) == "configure"
              receiver = Noir::TreeSitter.field(fn, "value")
              next unless receiver
              # No enclosing scope (`cfg.configure(..)`) still passes on the
              # prefixes of the fn this call sits in.
              prefix = enclosing_route_prefix(receiver, src, fpath, scope_prefixes).try(&.[1]) || ""
              args = Noir::TreeSitter.field(call, "arguments")
              next unless args
              first = nil.as(LibTreeSitter::TSNode?)
              Noir::TreeSitter.each_named_arg(args) { |a| first ||= a }
              next unless first
              ref = configure_target_ref(first, src, aliases)
              next unless ref
              raw_ref = configure_target_ref(first, src, {} of String => String) || ref
              target = resolved_fn_target(raw_ref, fpath) || resolved_fn_target(ref, fpath)
              entry = {base: base, ref: ref, target: target, prefix: prefix, source_path: fpath, encl: enclosing_fn_name(call, fn_ranges)}
              raw << entry if seen.add?(entry)
            end
          end
        rescue e
          logger.debug "actix configure scan error #{fpath}: #{e}"
        end
      end

      by_target = {} of String => Array(ConfigureEntry)
      unresolved = [] of ConfigureEntry
      raw.each do |e|
        if t = e[:target]
          (by_target[t] ||= [] of ConfigureEntry) << e
        else
          unresolved << e
        end
      end

      result = [] of ConfigureEntry
      targets = {} of String => Array(ConfigureEntry)
      raw.each do |e|
        configure_full_prefixes(e, by_target, unresolved, 0).each do |prefix|
          next if prefix.empty? || prefix == "/"
          entry = e.merge(prefix: prefix)
          list = (t = e[:target]) ? (targets[t] ||= [] of ConfigureEntry) : result
          list << entry unless list.includes?(entry)
        end
      end
      @configure_targets = targets
      result
    end

    # `entry`'s prefix under every prefix its enclosing fn is configured at.
    # The depth cap also bounds cyclic configure calls.
    private def configure_full_prefixes(entry : ConfigureEntry,
                                        by_target : Hash(String, Array(ConfigureEntry)),
                                        unresolved : Array(ConfigureEntry),
                                        depth : Int32) : Array(String)
      encl = entry[:encl]
      return [entry[:prefix]] if encl.nil? || depth >= 8
      parents = configure_matches(encl, entry[:source_path], by_target, unresolved)
      return [entry[:prefix]] if parents.empty?
      parents.flat_map do |parent|
        configure_full_prefixes(parent, by_target, unresolved, depth + 1).map { |p| scoped_route_path(p, entry[:prefix]) }
      end.uniq!
    end

    # Entries that configure fn `name` of `file_path`: exactly by resolved
    # target, else (unresolved ref) by module hints.
    private def configure_matches(name : String, file_path : String,
                                  by_target : Hash(String, Array(ConfigureEntry)),
                                  unresolved : Array(ConfigureEntry)) : Array(ConfigureEntry)
      found = by_target[target_key(file_path, name)]?.try(&.dup) || [] of ConfigureEntry
      return found if unresolved.empty?
      base = crate_scope_for(file_path)
      unresolved.each do |r|
        next unless r[:base] == base && ref_leaf(r[:ref]) == name
        found << r if ref_matches_file?(r[:ref], file_path, r[:source_path])
      end
      found
    end

    # The configured fn ref from a `.configure(arg)` argument: a
    # direct fn reference (`crate::mod::cfg_fn::<T>`) or a closure that calls
    # one (`|cfg| mod::cfg_fn::<T>(cfg, ...)`).
    private def configure_target_ref(arg : LibTreeSitter::TSNode,
                                     source : String,
                                     aliases : Hash(String, String)) : String?
      case Noir::TreeSitter.node_type(arg)
      when "identifier", "scoped_identifier", "generic_function"
        fn_node_ref(arg, source, aliases)
      when "closure_expression"
        body = Noir::TreeSitter.field(arg, "body")
        return unless body
        found = nil.as(String?)
        walk(body) do |c|
          next if found
          next unless Noir::TreeSitter.node_type(c) == "call_expression"
          f = Noir::TreeSitter.field(c, "function")
          found = fn_node_ref(f, source, aliases) if f
        end
        found
      end
    end

    private def fn_node_ref(node : LibTreeSitter::TSNode, source : String, aliases : Hash(String, String)) : String?
      case Noir::TreeSitter.node_type(node)
      when "identifier"
        Noir::TreeSitter.node_text(node, source)
      when "scoped_identifier"
        expand_import_alias(Noir::TreeSitter.node_text(node, source), aliases)
      when "generic_function"
        inner = Noir::TreeSitter.field(node, "function")
        inner ? fn_node_ref(inner, source, aliases) : nil
      end
    end

    private def import_aliases(source : String) : Hash(String, String)
      aliases = {} of String => String
      code = Noir::RustCodeView.mask_comments_and_strings(source)
      code.scan(/\buse\s+([^;{}]+?)\s+as\s+([A-Za-z_]\w*)\s*;/) do |m|
        aliases[m[2]] = m[1].strip
      end
      code.scan(/\buse\s+([A-Za-z_]\w*(?:::[A-Za-z_]\w*)+)\s*;/) do |m|
        ref = m[1].strip
        aliases[ref_leaf(ref)] = ref unless ref.includes?("::*")
      end
      aliases
    end

    private def import_glob_contexts(source : String) : Array(String)
      contexts = [] of String
      code = Noir::RustCodeView.mask_comments_and_strings(source)
      code.scan(/([A-Za-z_]\w*(?:::[A-Za-z_]\w*)*)::\*/) do |m|
        context = m[1]
        contexts << context unless contexts.includes?(context)
      end
      contexts
    end

    private def expand_import_alias(ref : String, aliases : Hash(String, String)) : String
      parts = ref.split("::")
      if expanded = aliases[parts[0]]?
        ([expanded] + parts[1..]).join("::")
      else
        ref
      end
    end

    private def configure_route_paths(route_path : String,
                                      call : LibTreeSitter::TSNode,
                                      fn_ranges : Array(Tuple(Int32, Int32, String))?,
                                      file_path : String) : Array(String)
      prefixes = configure_prefixes_for(call, fn_ranges, file_path)
      return [route_path] if prefixes.nil? || prefixes.empty?
      prefixes.map { |p| scoped_route_path(p, route_path) }
    end

    private def configure_prefixes_for(call : LibTreeSitter::TSNode,
                                       fn_ranges : Array(Tuple(Int32, Int32, String))?,
                                       file_path : String) : Array(String)?
      return unless fn_ranges
      enclosing_fn_name(call, fn_ranges).try { |name| lookup_configure_prefixes(name, file_path) }
    end

    # Name of the innermost fn whose byte range holds `call`.
    private def enclosing_fn_name(call : LibTreeSitter::TSNode, fn_ranges : Array(Tuple(Int32, Int32, String))) : String?
      start = LibTreeSitter.ts_node_start_byte(call).to_i
      best : Tuple(Int32, Int32, String)? = nil
      fn_ranges.each do |r|
        next unless start >= r[0] && start < r[1]
        best = r if best.nil? || (r[1] - r[0]) < (best[1] - best[0])
      end
      best.try(&.[2])
    end

    private def lookup_configure_prefixes(name : String, file_path : String) : Array(String)?
      regs = @configure_fn_prefix
      return unless regs
      matched = configure_matches(name, file_path, @configure_targets, regs).map(&.[:prefix]).uniq!
      matched.empty? ? nil : matched
    end

    private def ref_leaf(ref : String) : String
      ref.split("::").last
    end

    private def ref_matches_file?(ref : String, file_path : String, source_path : String? = nil) : Bool
      context = ref_context_segments(ref)
      return !!(source_path && Noir::PathScope.expand(file_path) == Noir::PathScope.expand(source_path)) if context.empty?
      hints = module_hints(file_path)
      context.any? { |segment| hints.includes?(segment) }
    end

    private def ref_context_segments(ref : String) : Array(String)
      parts = ref.split("::")
      return [] of String if parts.size == 1
      context = parts[0...-1].reject do |segment|
        {"crate", "self", "super", "controllers", "controller", "routes", "route", "handlers", "handler", "api"}.includes?(segment)
      end
      return context unless context.empty?
      [parts[-2]]
    end

    private def function_name(function : LibTreeSitter::TSNode, source : String) : String?
      name = Noir::TreeSitter.field(function, "name")
      name ? Noir::TreeSitter.node_text(name, source) : nil
    end

    # Walks `call_expression` nodes whose receiver chain looks like
    # `<owner>.route(<path_lit>, <verb>().to(<handler>))` (i.e.,
    # `App::new().route(...)`, `scope("/x").route(...)`,
    # `resource("/y").route(...)`) and returns
    # `{path, [verbs], handler_name?}`. Returns `nil` when the shape
    # doesn't match. The enclosing scope/resource prefix is resolved
    # from `scope_prefixes`, which carries the *fully composed* prefix
    # (so nested `scope("/a").service(scope("/b").route(...))` lands at
    # `/a/b/...`).
    private def extract_builder_route(call : LibTreeSitter::TSNode,
                                      source : String, path : String,
                                      scope_prefixes : Hash(Int32, String)) : Tuple(Array(String), Array(String), String?)?
      function = Noir::TreeSitter.field(call, "function")
      return unless function
      return unless Noir::TreeSitter.node_type(function) == "field_expression"
      field = Noir::TreeSitter.field(function, "field")
      return unless field
      return unless Noir::TreeSitter.node_text(field, source) == "route"

      args = Noir::TreeSitter.field(call, "arguments")
      return unless args

      named = [] of LibTreeSitter::TSNode
      Noir::TreeSitter.each_named_arg(args) { |c| named << c }
      return if named.empty?

      receiver = Noir::TreeSitter.field(function, "value")

      # Two argument shapes:
      #   1. `.route("/path", verb().to(handler))` — path is
      #      positional[0], verb-call is positional[1].
      #   2. `.route(verb().to(handler))` (resource builder) — path
      #      lives on the parent `resource("/x")` call sitting as the
      #      receiver of this field_expression.
      if named.size == 1
        return unless receiver
        enc = enclosing_route_prefix(receiver, source, path, scope_prefixes)
        return unless enc
        path_lit = enc[1]
        methods = extract_web_verbs(named[0], source)
        return if methods.empty?
        paths = find_resource_in_chain(receiver, source, path).try { |(res_node, _)| resource_paths(res_node, path_lit, source) } || [path_lit]
        return {paths, methods, verb_handler_name(named[0], source)}
      end

      # actix uses `.route("", ...)` to register at the scope root; an
      # empty string literal has no `string_content` child, so resolve
      # it to "" explicitly rather than dropping the route.
      path_lit = path_arg_text(named[0], source, path)
      return unless path_lit

      methods = extract_web_verbs(named[1], source)
      return if methods.empty?

      # Every link in a method chain starts at its receiver's first
      # byte. Use the indexed prefix instead of walking back through
      # hundreds of preceding routes for every two-argument call.
      if receiver && (prefix = scope_prefixes[node_byte(receiver)]?)
        path_lit = scoped_route_path(prefix, path_lit)
      end

      {[path_lit], methods, verb_handler_name(named[1], source)}
    end

    # `web::resource("/p").to(handler)` / `resource("/p").wrap(m).to(handler)`
    # → `{composed_path, handler_name?}` or nil. The `.to` must sit on a
    # `resource(...)` chain (not a `web::get().to(...)` verb expression); the
    # resource path is composed with any enclosing scope prefix.
    private def extract_resource_to(call : LibTreeSitter::TSNode,
                                    source : String, path : String,
                                    scope_prefixes : Hash(Int32, String)) : Tuple(Array(String), String, String?)?
      function = Noir::TreeSitter.field(call, "function")
      return unless function && Noir::TreeSitter.node_type(function) == "field_expression"
      field = Noir::TreeSitter.field(function, "field")
      return unless field
      name = Noir::TreeSitter.node_text(field, source)
      verb = if handler_binder?(name)
               "GET"
             elsif HTTP_VERBS.includes?(name) || name == "trace"
               name.upcase
             end
      return unless verb
      receiver = Noir::TreeSitter.field(function, "value")
      return unless receiver
      res = find_resource_in_chain(receiver, source, path)
      return unless res
      res_node, res_path = res
      full = scope_prefixes[node_byte(res_node)]? || res_path
      {resource_paths(res_node, full, source), verb, resource_to_handler(call, source)}
    end

    # `web::resource(["/a", "/b"])` answers every listed pattern; `full` is
    # the first one under its composed scope prefix.
    private def resource_paths(res_node : LibTreeSitter::TSNode, full : String, source : String) : Array(String)
      # Without an enclosing scope the prefix index is empty. Normalize
      # the resource itself, including the explicit empty root path.
      full = ensure_leading_slash(full)
      args = Noir::TreeSitter.field(res_node, "arguments")
      array = args.try { |a| named_children(a).first? }
      return [full] unless array && Noir::TreeSitter.node_type(array) == "array_expression"
      patterns = named_children(array).compact_map { |lit| string_literal_content(lit, source) }
      first = patterns.first?.try(&.lstrip('/'))
      return [full] unless first && patterns.size > 1 && full.ends_with?(first)
      prefix = full.rchop(first).rstrip('/')
      patterns.map { |pattern| scoped_route_path(prefix, pattern) }
    end

    # Walk a `.to` receiver chain to its base `resource("/p")` call, skipping
    # intermediate `.wrap(...)`/`.guard(...)` decorators. Returns the resource
    # call node + its path string, or nil when the chain bottoms out at a verb
    # constructor (`web::get()`) or anything that isn't a resource.
    private def find_resource_in_chain(node : LibTreeSitter::TSNode, source : String, path : String) : Tuple(LibTreeSitter::TSNode, String)?
      cursor = node
      256.times do
        return unless Noir::TreeSitter.node_type(cursor) == "call_expression"
        fn = Noir::TreeSitter.field(cursor, "function")
        return unless fn
        case Noir::TreeSitter.node_type(fn)
        when "identifier", "scoped_identifier"
          if Noir::TreeSitter.node_text(fn, source).split("::").last == "resource"
            seg = scope_call_segment(cursor, source, path) || return
            return {cursor, seg}
          end
          return
        when "field_expression"
          inner = Noir::TreeSitter.field(fn, "value")
          return unless inner
          cursor = inner
        else
          return
        end
      end
      nil
    end

    private def resource_to_handler(call : LibTreeSitter::TSNode, source : String) : String?
      args = Noir::TreeSitter.field(call, "arguments")
      return unless args
      first = nil.as(LibTreeSitter::TSNode?)
      Noir::TreeSitter.each_named_arg(args) { |c| first ||= c }
      return unless first
      case Noir::TreeSitter.node_type(first)
      when "identifier", "scoped_identifier"
        Noir::TreeSitter.node_text(first, source)
      end
    end

    # Build a map of each `scope(...)`/`resource(...)` call's start byte
    # to its fully composed path prefix, threading the prefix top-down
    # through `.service(...)` arguments. Chains rooted on a non-scope
    # base (`cfg`, `App::new()`, a variable) carry no inherited prefix;
    # chains rooted *directly* at a `scope(...)`/`resource(...)` (a
    # helper that returns a configured `Scope`) are entered too so their
    # own segment seeds the prefix. A nested scope is reached both as a
    # `.service` argument of its parent (composed prefix) and as its own
    # standalone chain root (bare segment); `register_scope_chain` keeps
    # whichever produced the longer prefix, so the composed one wins.
    private def collect_scope_prefixes(root : LibTreeSitter::TSNode,
                                       source : String, path : String,
                                       test_regions : Array(Tuple(Int32, Int32))) : Hash(Int32, String)
      map = {} of Int32 => String
      # A standalone resource already carries its own path. Only an
      # enclosing scope can give it a different composed prefix.
      return map unless source.matches?(SCOPE_CALL_RE)
      walk_calls(root) do |call|
        next if RustEngine.inside_test_region?(call, test_regions)
        next unless router_chain_root?(call, source)
        register_scope_chain(call, "", map, source, path)
      end
      map
    end

    # The outermost method of a builder chain we want to enter as a
    # root: `cfg.service(...)`, `App::new().service(...).route(...)`,
    # `.configure(...)`. Anything else is ignored (the config-fn body
    # is walked independently, so we don't follow the reference).
    private def router_chain_root?(call : LibTreeSitter::TSNode, source : String) : Bool
      fn = Noir::TreeSitter.field(call, "function")
      return false unless fn && Noir::TreeSitter.node_type(fn) == "field_expression"
      field = Noir::TreeSitter.field(fn, "field")
      return false unless field
      name = Noir::TreeSitter.node_text(field, source)
      name == "service" || name == "route" || name == "configure"
    end

    # Record this chain's scope/resource prefix and recurse into every
    # `.service(arg)` argument with the composed prefix.
    private def register_scope_chain(expr : LibTreeSitter::TSNode,
                                     inherited : String,
                                     map : Hash(Int32, String),
                                     source : String, path : String)
      kind, seg, base_node = resolve_chain_base(expr, source, path)
      prefix =
        if (kind == :scope || kind == :resource) && seg
          scoped_route_path(inherited, seg)
        else
          inherited
        end
      if (kind == :scope || kind == :resource) && base_node
        key = node_byte(base_node)
        # Longest-prefix-wins: the same scope is registered both as its
        # parent's `.service` argument (fully composed) and as its own
        # standalone chain root (bare segment). Keep the composed one so
        # the standalone walk can't overwrite it with a shorter prefix.
        existing = map[key]?
        map[key] = prefix if existing.nil? || prefix.size > existing.size
      end

      cursor = expr
      256.times do
        break unless Noir::TreeSitter.node_type(cursor) == "call_expression"
        fn = Noir::TreeSitter.field(cursor, "function")
        break unless fn && Noir::TreeSitter.node_type(fn) == "field_expression"
        field = Noir::TreeSitter.field(fn, "field")
        if field && Noir::TreeSitter.node_text(field, source) == "service"
          if sargs = Noir::TreeSitter.field(cursor, "arguments")
            Noir::TreeSitter.each_named_arg(sargs) do |sarg|
              service_items(sarg).each do |arg|
                register_scope_chain(arg, prefix, map, source, path) if Noir::TreeSitter.node_type(arg) == "call_expression"
              end
            end
          end
        end
        receiver = Noir::TreeSitter.field(fn, "value")
        break unless receiver
        cursor = receiver
      end
    end

    # Walk a builder chain down its receiver spine to the base call and
    # classify it: `{:scope|:resource|:other, path_segment?, base_node}`.
    private def resolve_chain_base(expr : LibTreeSitter::TSNode, source : String, path : String) : Tuple(Symbol, String?, LibTreeSitter::TSNode?)
      cursor = expr
      256.times do
        return {:other, nil, nil} unless Noir::TreeSitter.node_type(cursor) == "call_expression"
        fn = Noir::TreeSitter.field(cursor, "function")
        return {:other, nil, nil} unless fn
        case Noir::TreeSitter.node_type(fn)
        when "field_expression"
          receiver = Noir::TreeSitter.field(fn, "value")
          return {:other, nil, nil} unless receiver
          cursor = receiver
        when "identifier", "scoped_identifier"
          name = Noir::TreeSitter.node_text(fn, source).split("::").last
          case name
          when "scope"
            return {:scope, scope_call_segment(cursor, source, path), cursor}
          when "resource"
            return {:resource, scope_call_segment(cursor, source, path), cursor}
          else
            return {:other, nil, cursor}
          end
        else
          return {:other, nil, nil}
        end
      end
      {:other, nil, nil}
    end

    # Find the nearest enclosing `scope(...)` / `resource(...)` call in a
    # `.route` receiver chain and return its `{kind, full_prefix}`, where
    # `full_prefix` is the composed prefix from `scope_prefixes` (falling
    # back to the call's own path segment for standalone chains not
    # reached via `.service`).
    private def enclosing_route_prefix(receiver : LibTreeSitter::TSNode,
                                       source : String, path : String,
                                       scope_prefixes : Hash(Int32, String)) : Tuple(Symbol, String)?
      cursor = receiver
      256.times do
        return unless Noir::TreeSitter.node_type(cursor) == "call_expression"
        fn = Noir::TreeSitter.field(cursor, "function")
        return unless fn
        case Noir::TreeSitter.node_type(fn)
        when "field_expression"
          inner = Noir::TreeSitter.field(fn, "value")
          return unless inner
          cursor = inner
        when "identifier", "scoped_identifier"
          name = Noir::TreeSitter.node_text(fn, source).split("::").last
          if name == "scope" || name == "resource"
            seg = scope_call_segment(cursor, source, path)
            # An unresolved resource is not a registration at its parent.
            # A literal empty segment still explicitly selects that root.
            return if name == "resource" && seg.nil?
            full = scope_prefixes[node_byte(cursor)]? || seg
            return unless full
            return {name == "scope" ? :scope : :resource, full}
          end
          return
        else
          return
        end
      end
      nil
    end

    # The `.to(handler)` / `.to(handler).method(...)` handler name from a
    # `<verb>().to(handler)` expression, for callee enrichment.
    private def verb_handler_name(node : LibTreeSitter::TSNode, source : String) : String?
      found : String? = nil
      walk(node) do |call|
        next if found
        next unless Noir::TreeSitter.node_type(call) == "call_expression"
        fn = Noir::TreeSitter.field(call, "function")
        next unless fn
        binder = case Noir::TreeSitter.node_type(fn)
                 when "field_expression"
                   Noir::TreeSitter.field(fn, "field").try { |field| handler_binder?(Noir::TreeSitter.node_text(field, source)) }
                 when "identifier", "scoped_identifier"
                   # `web::to(handler)`
                   Noir::TreeSitter.node_text(fn, source).split("::").last == "to"
                 end
        next unless binder
        cargs = Noir::TreeSitter.field(call, "arguments")
        next unless cargs
        Noir::TreeSitter.each_named_arg(cargs) do |arg|
          case Noir::TreeSitter.node_type(arg)
          when "identifier", "scoped_identifier"
            found = Noir::TreeSitter.node_text(arg, source)
          when "generic_function"
            inner = Noir::TreeSitter.field(arg, "function")
            found = Noir::TreeSitter.node_text(inner, source) if inner
          end
          break if found
        end
      end
      found
    end

    # The builder method that binds a handler to a route or resource:
    # `web::get().to(handler)` / `web::resource("/p").to(handler)`.
    protected def handler_binder?(name : String) : Bool
      name == "to"
    end

    private def node_byte(node : LibTreeSitter::TSNode) : Int32
      LibTreeSitter.ts_node_start_byte(node).to_i
    end

    private def attach_builder_handler_context(endpoint : Endpoint,
                                               handler_name : String,
                                               function_index : Hash(String, LibTreeSitter::TSNode),
                                               source : String,
                                               path : String,
                                               include_callee : Bool) : Handler?
      # Follow the name to its definition: a top-level fn of this file, or
      # through this file's imports into another module or crate.
      if context = resolved_handler_context(handler_name, path, include_callee)
        context[:params].each { |param| endpoint.push_param(param) }
        attach_rust_callees(endpoint, context[:callees]) if include_callee
        return context[:handler]
      end

      # A bare name nothing imports: a free fn of this file in a nested
      # (inline `mod`) scope. Never an impl method or a test fn.
      if !handler_name.includes?("::") && !rust_imported?(handler_name, path) && (fn = function_index[handler_name]?)
        extract_function_params(fn, source, endpoint, path)
        attach_handler_callees(fn, source, path, endpoint) if include_callee
        return rust_handler(fn, source, path)
      end

      # Unresolved: no handler, so no params read off a fn that may not be it.
      if include_callee && (entry = lookup_global_function(handler_name))
        attach_rust_callees(endpoint, entry[:callees])
      end
      nil
    end

    # `name => function_item` of every free fn (not an impl / trait method,
    # not nested in another fn, not under `#[cfg(test)]`), first one winning.
    private def free_function_index(root : LibTreeSitter::TSNode, source : String,
                                    test_regions : Array(Tuple(Int32, Int32))) : Hash(String, LibTreeSitter::TSNode)
      index = {} of String => LibTreeSitter::TSNode
      collect_free_functions(root, source, test_regions, index, 0)
      index
    end

    private def collect_free_functions(node : LibTreeSitter::TSNode, source : String,
                                       test_regions : Array(Tuple(Int32, Int32)),
                                       index : Hash(String, LibTreeSitter::TSNode), depth : Int32)
      return if depth > Noir::TreeSitter::MAX_AST_DEPTH
      Noir::TreeSitter.each_named_child(node) do |child|
        case Noir::TreeSitter.node_type(child)
        when "function_item"
          next if RustEngine.inside_test_region?(child, test_regions)
          if name = Noir::TreeSitter.field(child, "name")
            index[Noir::TreeSitter.node_text(name, source).lchop("r#")] ||= child
          end
        when "mod_item"
          Noir::TreeSitter.field(child, "body").try { |body| collect_free_functions(body, source, test_regions, index, depth + 1) }
        end
      end
    end

    alias ResolvedHandlerContext = NamedTuple(handler: Handler, params: Array(Param), callees: Array(Noir::RustCalleeExtractor::Entry))

    @resolved_handler_contexts = {} of String => ResolvedHandlerContext?
    @resolved_handler_mutex = Mutex.new

    private def resolved_handler_context(handler_name : String, from_path : String, include_callee : Bool) : ResolvedHandlerContext?
      target = resolve_rust_fn(handler_name, from_path) || return
      file, name, line = target
      key = "#{file}\0#{name}\0#{include_callee}"
      cached = @resolved_handler_mutex.synchronize do
        @resolved_handler_contexts.has_key?(key) ? {@resolved_handler_contexts[key]} : nil
      end
      return cached[0] if cached

      context = nil.as(ResolvedHandlerContext?)
      with_rust_function(file, name, line) do |item, source, row|
        scratch = Endpoint.new("", "GET")
        extract_function_params(item, source, scratch, file)
        callees = include_callee ? (Noir::TreeSitter.field(item, "body").try { |b| Noir::RustCalleeExtractorTS.callees_in_body(b, source, file) } || [] of Noir::RustCalleeExtractor::Entry) : [] of Noir::RustCalleeExtractor::Entry
        callees.map! { |callee, path, local| {callee, path, local + row} }
        context = {handler: Handler.new(name, file, line), params: scratch.params, callees: callees}
      end
      @resolved_handler_mutex.synchronize { @resolved_handler_contexts[key] = context }
      context
    end

    private def lookup_global_function(ref : String)
      return if ref_context_segments(ref).empty?
      leaf = ref_leaf(ref)
      global_function_index.find do |entry|
        entry[:name] == leaf && ref_matches_function_entry?(ref, entry)
      end
    end

    private def ref_matches_function_entry?(ref : String, entry) : Bool
      context = ref_context_segments(ref)
      return false if context.empty?
      context.any? { |segment| entry[:hints].includes?(segment) }
    end

    private def global_function_index
      if cached = @global_function_index
        return cached
      end

      entries = [] of GlobalFunctionEntry
      accepted_rust_files.each do |fpath|
        src = read_file_content(fpath)
        begin
          Noir::TreeSitter.parse_rust(src) do |root|
            walk(root) do |node|
              next unless Noir::TreeSitter.node_type(node) == "function_item"
              name_node = Noir::TreeSitter.field(node, "name")
              next unless name_node
              body = Noir::TreeSitter.field(node, "body")
              params = Noir::TreeSitter.field(node, "parameters")
              callees = if callees_needed? && body
                          Noir::RustCalleeExtractorTS.callees_in_body(body, src, fpath)
                        else
                          [] of Noir::RustCalleeExtractor::Entry
                        end
              entries << {
                name:        Noir::TreeSitter.node_text(name_node, src),
                path:        fpath,
                hints:       module_hints(fpath),
                params_text: params ? Noir::TreeSitter.node_text(params, src) : nil,
                callees:     callees,
              }
            end
          end
        rescue e
          logger.debug "actix global function scan error #{fpath}: #{e}"
        end
      end
      @global_function_index = entries
      entries
    end

    # Normalise actix path-param syntax for the emitted URL:
    #   `{id:\d+}`  -> `{id}`   (typed / regex constraint)
    #   `{tail:.*}` -> `{tail}`
    #   `{rest}*`   -> `{rest}` (tail-match suffix)
    private def canonicalize_actix_path(route : String) : String
      route.gsub(/\{([^{}:]+)(?::(?:[^{}]|\{\d+(?:,\d*)?\})*)?\}\*?/) { "{#{$~[1].strip}}" }
    end

    # Walks the receiver chain looking for the nearest enclosing
    # `web::scope("/x")` call and returns its path argument.
    private def extract_scope_prefix(node : LibTreeSitter::TSNode, source : String, path : String) : String?
      cursor = node
      while Noir::TreeSitter.node_type(cursor) == "call_expression"
        fn = Noir::TreeSitter.field(cursor, "function")
        return unless fn
        case Noir::TreeSitter.node_type(fn)
        when "scoped_identifier", "identifier"
          # `web::scope("/x")` (scoped) or bare `scope("/x")` from a
          # glob / selective import (`use actix_web::web::*` or
          # `use actix_web::web::scope`).
          name = Noir::TreeSitter.node_text(fn, source).split("::").last
          return scope_call_segment(cursor, source, path) if name == "scope"
          return
        when "field_expression"
          inner = Noir::TreeSitter.field(fn, "value")
          return unless inner
          cursor = inner
        else
          return
        end
      end
      nil
    end

    private def field_call_name(call : LibTreeSitter::TSNode, source : String) : String?
      function = Noir::TreeSitter.field(call, "function")
      return unless function && Noir::TreeSitter.node_type(function) == "field_expression"
      field = Noir::TreeSitter.field(function, "field")
      field ? Noir::TreeSitter.node_text(field, source) : nil
    end

    private def named_children(node : LibTreeSitter::TSNode) : Array(LibTreeSitter::TSNode)
      named = [] of LibTreeSitter::TSNode
      Noir::TreeSitter.each_named_arg(node) { |c| named << c }
      named
    end

    private def scoped_route_path(prefix : String, route_path : String) : String
      normalized_prefix = prefix.starts_with?("/") ? prefix : "/#{prefix}"
      normalized_path = route_path.starts_with?("/") ? route_path : "/#{route_path}"

      return normalized_path if normalized_prefix == "/"
      clean_prefix = normalized_prefix.rstrip('/')
      return normalized_path if normalized_path == clean_prefix || normalized_path.starts_with?("#{clean_prefix}/")

      suffix = normalized_path.lstrip('/')
      return clean_prefix if suffix.empty?

      "#{clean_prefix}/#{suffix}"
    end

    # Pulls every `web::<verb>()` call from a chain like
    # `web::get().to(handler)` or
    # `web::get().or(web::post()).to(handler)`. Walks downward
    # through `call_expression` / `field_expression` until exhausted.
    private def extract_web_verbs(node : LibTreeSitter::TSNode, source : String) : Array(String)
      verbs = [] of String
      any = false
      walk_calls(node) do |call|
        function = Noir::TreeSitter.field(call, "function")
        next unless function
        # `web::get()` is a `call_expression` whose function is a
        # `scoped_identifier` ending in a verb. A bare `get()` /
        # `post()` comes from a glob import (`use actix_web::web::*;`);
        # we only reach here through a `.route(...)` verb-expression
        # argument, so a bare verb name is unambiguously a route
        # constructor (not `map.get(k)`, which is a `field_expression`).
        type = Noir::TreeSitter.node_type(function)
        next unless type == "scoped_identifier" || type == "identifier"
        text = Noir::TreeSitter.node_text(function, source)
        last = text.split("::").last
        if HTTP_VERBS.includes?(last)
          verbs << last.upcase
        elsif last == "route" || last == "to"
          # `web::route()` / `web::to(h)` answer every method unless a guard
          # narrows it.
          any = true
        elsif last == "method" || (last == "Method" && text.includes?("guard::"))
          # `web::method(Method::PATCH)` / `guard::Method(Method::PATCH)`.
          if (m = Noir::TreeSitter.node_text(call, source).match(/Method::([A-Z]+)\b/)) && ALLOWED_HTTP_METHODS.includes?(m[1])
            verbs << m[1]
          end
        elsif text.includes?("guard::") && ALLOWED_HTTP_METHODS.includes?(last.upcase)
          # `web::route().guard(guard::Post())`.
          verbs << last.upcase
        end
      end
      verbs.empty? && any ? ["ANY"] : verbs.uniq
    end

    private def walk_calls(node : LibTreeSitter::TSNode, &block : LibTreeSitter::TSNode ->)
      # Each chained method adds both a call and a field expression.
      # Use a work stack so a long ServiceConfig chain still visits its
      # earliest routes. Reverse just the newly pushed children to retain
      # the recursive walk's pre-order and verb order.
      pending = [node]
      while current = pending.pop?
        block.call(current) if Noir::TreeSitter.node_type(current) == "call_expression"
        start = pending.size
        Noir::TreeSitter.each_named_child(current) { |child| pending << child }
        last = pending.size - 1
        while start < last
          pending.swap(start, last)
          start += 1
          last -= 1
        end
      end
    end

    # `#[get("/x")]` → `{"/x", ["GET"], attr_row_1based}`. The generic
    # `#[route("/x", method = "GET", method = "POST")]` form yields one
    # entry per declared method. Returns `nil` for non-routing
    # attributes (`#[derive(...)]`, `#[tokio::main]`, …) so the iterator
    # just skips past them.
    private def extract_route(attr_item : LibTreeSitter::TSNode,
                              source : String) : Tuple(String, Array(String), Int32)?
      attr = find_named_child(attr_item, "attribute")
      return unless attr

      # tree-sitter-rust models the attribute path as the attribute's
      # required positional named child (identifier / scoped_identifier
      # / self / super / crate / metavariable). There is no `path:`
      # field — the named fields are `arguments` (the `(...)` token
      # tree) and `value` (for `#[key = expr]` shapes).
      name = nil.as(String?)
      Noir::TreeSitter.each_named_child(attr) do |child|
        case Noir::TreeSitter.node_type(child)
        when "identifier", "scoped_identifier"
          name = Noir::TreeSitter.node_text(child, source).split("::").last.downcase
          break
        end
      end
      return unless name

      return unless name == "route" || HTTP_VERBS.includes?(name)
      arguments = Noir::TreeSitter.field(attr, "arguments") || return
      # Empty paths register at the scope root. Later literals name guards,
      # methods or routes, and must never substitute for the path.
      first = Noir::TreeSitter.first_named_arg(arguments) || return
      route_path = Noir::RustStringLiteral.from_node(first, source) || return
      route_path = "/" if route_path.empty?
      row = Noir::TreeSitter.node_start_row(attr_item) + 1

      if HTTP_VERBS.includes?(name)
        return {route_path, [name.upcase], row}
      end

      # Generic `#[route("/p", method = "GET", method = "POST")]` /
      # `#[actix_web::route(...)]`: collect each `method = "VERB"`.
      if name == "route"
        methods = extract_route_macro_methods(arguments, source)
        return if methods.empty?
        return {route_path, methods, row}
      end
    end

    # Walk a `#[route("/p", method = "GET", method = "POST")]` argument
    # token tree, collecting every value that follows a `method` key.
    private def extract_route_macro_methods(arguments : LibTreeSitter::TSNode?, source : String) : Array(String)
      methods = [] of String
      return methods unless arguments
      saw_method = false
      Noir::TreeSitter.each_named_child(arguments) do |child|
        case Noir::TreeSitter.node_type(child)
        when "identifier"
          saw_method = Noir::TreeSitter.node_text(child, source) == "method"
        when "string_literal", "raw_string_literal"
          if saw_method
            if v = string_content(child, source)
              methods << v.upcase
            end
            saw_method = false
          end
        end
      end
      methods.uniq
    end

    # The route-path argument of a `.route(path, ...)` call. A bare
    # string literal yields its content, an empty literal `""` yields
    # "" (actix's "register at the scope root" form), and anything that
    # isn't a string literal yields nil so the route is skipped.
    private def path_arg_text(node : LibTreeSitter::TSNode, source : String, path : String) : String?
      case Noir::TreeSitter.node_type(node)
      when "string_literal", "raw_string_literal"
        Noir::RustStringLiteral.from_node(node, source)
      else
        resolve_rust_str(node, source, path)
      end
    end

    # The path a `scope(..)` / `resource(..)` call mounts at: the first
    # string literal among its arguments, or the `&str` constant its first
    # argument names (`web::scope(API_PREFIX)`, `scope(consts::V1)`),
    # resolved through the shared Rust import resolver. A constant that
    # cannot be pinned to one literal stays nil, as before.
    private def scope_call_segment(call : LibTreeSitter::TSNode, source : String, path : String) : String?
      args = Noir::TreeSitter.field(call, "arguments") || return
      first = Noir::TreeSitter.first_named_arg(args) || return
      if Noir::TreeSitter.node_type(first) == "array_expression"
        Noir::TreeSitter.each_named_arg(first) do |pattern|
          if text = string_literal_content(pattern, source)
            return text
          end
        end
        return
      end
      path_arg_text(first, source, path)
    end

    # Walk the function's `parameters` once and tag the endpoint with
    # whichever extractor types appear. Each parameter's *text* is
    # examined as a single slice — equivalent to the per-line scan in
    # the legacy analyzer, bounded to the parameter list and free of
    # comment / string-literal false positives.
    def extract_function_params(function : LibTreeSitter::TSNode,
                                source : String,
                                endpoint : Endpoint,
                                path : String? = nil)
      params_node = Noir::TreeSitter.field(function, "parameters")
      if params_node
        generics = fn_type_param_names(function, source)
        Noir::TreeSitter.each_named_child(params_node) do |param|
          extract_function_param_text(Noir::TreeSitter.node_text(param, source), endpoint, path, generics)
        end
      end

      body_node = Noir::TreeSitter.field(function, "body")
      return unless body_node
      collect_header_and_cookie_params(body_node, source, endpoint)
    end

    # An extractor's fields are the request params: `Json<CreatePost>` reads
    # `CreatePost`'s wire field names from the body (`RustEngine#push_extractor_params`).
    private def extract_function_param_text(text : String, endpoint : Endpoint, path : String? = nil,
                                            generics : Array(String) = [] of String)
      EXTRACTOR_KINDS.each_key do |kind|
        push_extractor_params(text, kind, endpoint, path, generics) if extractor_param?(text, kind, path)
      end
    end

    ACTIX_EXTRACTOR_RES = EXTRACTOR_KINDS.keys.to_h do |kind|
      {kind, /(?<![\w:])(?:(?:actix_web::)?web::)?(?:Aweb)?#{kind}(?:Parameter)?\s*</}
    end
    ACTIX_ALIAS_EXTRACTOR_HINT_RE = /(?<![\w:])(?:[A-Za-z_]\w*::)*(?:Json|Query|Form|MultipartForm)\s*</
    ACTIX_IMPORTED_EXTRACTOR_RES  = {"Json", "Query", "Form"}.to_h do |kind|
      {kind, /(?<![\w:])((?:[A-Za-z_]\w*::)*)#{kind}\s*</}
    end
    ACTIX_MULTIPART_FORM_ALIAS_RE = /(?<![\w:])((?:[A-Za-z_]\w*::)*)MultipartForm\s*</
    ACTIX_MULTIPART_FORM_RE       = /(?<![\w:])actix_multipart::form::MultipartForm\s*</

    # Whether a handler parameter's text uses the `kind` extractor
    # (`Query` / `Json` / `Form`): `web::Json<T>`, or `Json<T>` imported
    # bare. Forks that keep them elsewhere (ntex's `web::types::Query`)
    # override.
    protected def extractor_param?(text : String, kind : String, path : String? = nil) : Bool
      return true if text.matches?(ACTIX_EXTRACTOR_RES[kind])
      return false unless path && text.matches?(ACTIX_ALIAS_EXTRACTOR_HINT_RE)
      return true if imported_actix_extractor?(text, kind, path)
      kind == "Form" && imported_actix_multipart_form?(text, path)
    end

    # Resolve module and type aliases from the handler's imports, so
    # `use actix_web_validator as valid; valid::Json<T>` is recognized without
    # treating every qualified `other_crate::Json<T>` as an Actix extractor.
    private def imported_actix_extractor?(text : String, kind : String, path : String) : Bool
      regex = ACTIX_IMPORTED_EXTRACTOR_RES[kind]? || return false
      match = text.match(regex) || return false

      full_type = imported_full_type_path(match[1], kind, path) || return false
      full_type == "actix_web::web::#{kind}" || full_type == "actix_web_validator::#{kind}"
    end

    # actix-multipart's `MultipartForm<T>` exposes the named fields of `T` as
    # form inputs. Require the Actix type import before treating it as Form.
    private def imported_actix_multipart_form?(text : String, path : String) : Bool
      return true if text.matches?(ACTIX_MULTIPART_FORM_RE)

      match = text.match(ACTIX_MULTIPART_FORM_ALIAS_RE) || return false

      imported_full_type_path(match[1], "MultipartForm", path) == "actix_multipart::form::MultipartForm"
    end

    private def imported_full_type_path(prefix : String, type_name : String, path : String) : String?
      imports = rust_imports(path).names
      return imports[type_name]? if prefix.empty?

      segments = prefix.rchop("::").split("::")
      local = segments.shift? || return
      imported = imports[local]? || return
      (imported.split("::") + segments + [type_name]).join("::")
    end

    # Scan the body for `req.headers().get("X")` / `req.cookie("X")`
    # — the legacy regex pass, now bounded to `call_expression`
    # function texts so we don't false-positive on comments or string
    # literals containing the same substring.
    private def collect_header_and_cookie_params(body : LibTreeSitter::TSNode,
                                                 source : String,
                                                 endpoint : Endpoint)
      walk(body) do |call|
        next unless Noir::TreeSitter.node_type(call) == "call_expression"
        fn_text = call_function_text(call, source)
        next if fn_text.nil?

        if fn_text.ends_with?(".headers().get")
          args = Noir::TreeSitter.field(call, "arguments")
          (first_string_arg(args, source) || header_constant_name(args, source)).try do |name|
            endpoint.push_param(Param.new(name, "", "header"))
          end
        elsif fn_text.ends_with?(".cookie")
          first_string_arg(Noir::TreeSitter.field(call, "arguments"), source).try do |name|
            endpoint.push_param(Param.new(name, "", "cookie"))
          end
        end
      end
    end

    # `header::USER_AGENT` / `http::header::AUTHORIZATION` → `user-agent` /
    # `authorization`: the `http` crate names each standard header constant
    # after the header itself.
    private def header_constant_name(args : LibTreeSitter::TSNode?, source : String) : String?
      arg = args.try { |a| named_children(a).first? }
      return unless arg && Noir::TreeSitter.node_type(arg) == "scoped_identifier"
      parts = Noir::TreeSitter.node_text(arg, source).split("::")
      return unless parts.size >= 2 && parts[-2] == "header" && parts[-1].matches?(/\A[A-Z][A-Z0-9_]*\z/)
      parts[-1].downcase.tr("_", "-")
    end

    private def find_paired_function(named : Array(LibTreeSitter::TSNode), start : Int32) : LibTreeSitter::TSNode?
      (start...named.size).each do |i|
        next_node = named[i]
        case Noir::TreeSitter.node_type(next_node)
        when "function_item"
          return next_node
        when "attribute_item", "line_comment", "block_comment"
          next
        else
          return # routing attributes only decorate functions
        end
      end
      nil
    end
  end
end
