require "../../engines/rust_engine"
require "../../../ext/tree_sitter/tree_sitter"
require "../../../miniparsers/rust_callee_extractor_ts"

module Analyzer::Rust
  # Rocket analyzer (tree-sitter port). Rocket attaches routes via
  # `#[get("/x")]` / `#[post("/x", data = "<body>")]` outer attribute
  # macros. tree-sitter-rust leaves macro argument lists as
  # `token_tree`, but the lexer still tags `string_literal` /
  # `identifier` children inside — we walk those for the route path,
  # the `data = "<...>"` form, query / path angle-bracket params, and
  # `CookieJar` / `headers().get(...)` body uses.
  class Rocket < RustEngine
    analyzer_for "rust_rocket"

    # Only files inside a crate that depends on `rocket`. See
    # `RustEngine#crate_dependencies` — without this every Rust analyzer
    # sees every `.rs` file in the scan.
    protected def crate_dependencies : Array(String)
      ["rocket"]
    end

    alias ScopedRouteKey = Tuple(String, String, String)
    alias AliasKey = Tuple(String, String)
    # `{ref as written in routes![..], file it is written in}`.
    alias RouteLeaf = Tuple(String, String)
    alias MountEntry = Tuple(String, Symbol, Array(RouteLeaf), String?, String)

    # Precompiled union for build_mount_index's per-file evidence gate, so it
    # costs a single PCRE2 match instead of three naive substring scans.
    MOUNT_INDEX_EVIDENCE_RE = /\b(?:routes\s*(?:!|as\b|\/)|mount\s*[(\/])/

    # Cross-file `.mount()` prefix composition. A Rocket handler's real URL
    # is its `#[get("/x")]` attribute path prefixed by the base it is mounted
    # under — but the `.mount("/api", routes![...])` call lives in `main.rs`
    # while the handler lives in another module, so the per-file pass emits
    # `/x` instead of `/api/x`. `analyze` walks the project once up front to
    # build a `{base_path, module, handler_leaf} => [prefix]` index, resolving:
    #   * direct `.mount("/p", routes![a, mod::b])`,
    #   * `.mount(prefix, route_fn())` where `route_fn` returns `routes![...]`
    #     (and recursively `routes.append(&mut submod::routes())`),
    #   * `use path::routes as alias;` re-export aliases,
    #   * array-concat prefixes (`[basepath, "/api"].concat()`).
    # Each leaf is tagged with the module of the `routes!` it appears in
    # (or the ref's own module when qualified) so a handler only inherits a
    # prefix when it lives in the registering module — names shared across
    # modules never cross-contaminate.
    @mount_index : Hash(ScopedRouteKey, Array(String))? = nil

    @direct_mount_files = Set(String).new

    def analyze
      @direct_mount_files.clear
      @mount_index = build_mount_index
      super
    end

    def analyze_file(path : String) : Array(Endpoint)
      endpoints = [] of Endpoint
      source = read_file_content(path)
      manual = source.includes?("mount") && source.includes?("Route") && source.matches?(/::\s*(?:new|ranked)\b/)
      attributes = route_attribute_candidate?(source)
      return endpoints unless attributes || manual
      include_callee = callees_needed?
      test_regions = RustEngine.collect_cfg_test_regions(source)

      tree_source = manual ? expose_route_vectors(source) : source
      Noir::TreeSitter.parse_rust(tree_source) do |root|
        collect_manual_routes(root, source, path, test_regions, endpoints) if manual
        next unless attributes
        references = nil.as(Hash(String, Int32)?)
        each_routing_pair(root) do |attr, function|
          next if RustEngine.inside_test_region?(attr, test_regions)

          route = extract_route(attr, source)
          next unless route
          route_path, method, data_param, attr_row = route

          # Rocket route attributes carry their query params inline
          # (`/path?<q>&<limit>`) and bracket their path params
          # (`/with-param/<id>`). The query spec gets parsed into
          # actual params in `extract_params` below, but the URL we
          # ship out should be the canonical bare path with `{name}`
          # placeholders — strip the `?...` suffix and convert
          # `<name>` → `{name}` so output matches every other
          # framework's path shape.
          canonical_path = canonicalize_rocket_path(route_path)

          # Resolve the `.mount("/base", ...)` prefix(es) this handler is
          # registered under (cross-file). A handler mounted at several
          # bases (or at none) emits one endpoint per resolved URL.
          handler_leaf = rocket_function_name(function, source)
          prefixes = handler_leaf ? lookup_mount_prefixes(handler_leaf, path, function, source) : nil
          if !prefixes && handler_leaf && @direct_mount_files.includes?(path) && File.basename(path) == "main.rs" && private_top_level?(function)
            references ||= binary_references(source, test_regions)
            next if references.try(&.[](handler_leaf)) == 1
          end
          urls = if prefixes && !prefixes.empty?
                   prefixes.map { |pfx| Noir::URLPath.join(pfx, canonical_path, :rooted_mount) }
                 else
                   [canonical_path]
                 end

          # The modern method-less #[route("/...")] accepts any verb.
          # Require a Rocket registration for this ambiguous spelling.
          next if method == "*" && !prefixes
          methods = method == "*" ? ANY_ROUTE_HTTP_METHODS : [method]
          urls.each do |url|
            methods.each do |http_method|
              details = Details.new(PathInfo.new(path, attr_row))
              params = extract_params(route_path, data_param, function, source, path)
              endpoint = Endpoint.new(url, http_method, params, details)

              endpoint.handler = rust_handler(function, source, path)
              extract_function_extras(function, source, endpoint)
              attach_handler_callees(function, source, path, endpoint) if include_callee

              endpoints << endpoint
            end
          end
        end
      end

      endpoints
    end

    # Only suppress a private declaration when a binary registers routes
    # here and no code can name this handler outside its declaration.
    # An out-of-line module could still use `super::handler`.
    private def binary_references(source : String, regions : Array(Tuple(Int32, Int32))) : Hash(String, Int32)
      counts = Hash(String, Int32).new(0)
      code = Noir::RustCodeView.byte_view(source)
      return counts unless code.matches?(/\brocket\s*::\s*(?:build|custom)\s*\(/)
      return counts unless code.matches?(/\bfn\s+main\s*\(|\[\s*(?:rocket\s*::\s*)?launch\s*\]/)
      code.scan(/\bmod\s+(?:r#)?\w+\s*;|\binclude\s*!/) do |match|
        return counts unless Noir::RustCfg.region_contains_byte?(match.byte_begin, regions)
      end
      code.scan(/\w+/) { |match| counts[match[0]] += 1 }
      counts
    end

    private def private_top_level?(function : LibTreeSitter::TSNode) : Bool
      parent = Noir::TreeSitter.parent(function) || return false
      Noir::TreeSitter.node_type(parent) == "source_file" && !find_named_child(function, "visibility_modifier")
    end

    # ── cross-file `.mount()` prefix index ───────────────────────────

    # Walk the whole project once, gathering `use ... as alias;` re-exports,
    # every `fn routes()`-style route collector's leaves + sub-collector
    # calls, and every `.mount(prefix, ...)`. Resolve them into a
    # `{base_path, module, handler_leaf} => [prefix]` index.
    private def build_mount_index : Hash(ScopedRouteKey, Array(String))
      alias_map = {} of AliasKey => String
      fn_leaves = {} of ScopedRouteKey => Array(RouteLeaf)
      fn_appends = {} of ScopedRouteKey => Array(String)
      mounts = [] of MountEntry

      accepted_rust_files.each do |path|
        base = crate_scope_for(path)
        src = read_file_content(path)
        next unless src.matches?(MOUNT_INDEX_EVIDENCE_RE)
        file_mod = primary_module(path)
        begin
          test_regions = RustEngine.collect_cfg_test_regions(src)
          Noir::TreeSitter.parse_rust(src) do |root|
            collect_use_aliases(root, src, base, test_regions, alias_map)
            collect_route_fns(root, src, base, path, file_mod, test_regions, fn_leaves, fn_appends)
            collect_mounts(root, src, base, path, test_regions, mounts)
          end
        rescue e
          logger.debug "rocket mount-index scan error #{path}: #{e}"
        end
      end

      index = {} of ScopedRouteKey => Array(String)
      mounts.each do |prefix, kind, list_leaves, call_ref, base|
        leaves =
          if kind == :list
            list_leaves
          else
            resolved = [] of RouteLeaf
            if cr = call_ref
              resolve_route_fn(cr, base, alias_map, fn_leaves, fn_appends, Set(ScopedRouteKey).new, resolved)
            end
            resolved
          end
        leaves.each do |ref, ref_file|
          key = route_leaf_key(ref, ref_file, base)
          bucket = (index[key] ||= [] of String)
          bucket << prefix unless bucket.includes?(prefix)
        end
      end
      index
    end

    # The handler a `routes![..]` entry names, keyed by the module of the
    # file it resolves to (through `use` imports, re-exports and `crate::`
    # paths); an unresolved ref (an inline `mod`, say) falls back to the
    # segment before the leaf, or the file it is written in.
    private def route_leaf_key(ref : String, ref_file : String, base : String) : ScopedRouteKey
      segs = ref.split("::")
      if target = resolve_rust_fn(ref, ref_file)
        return {crate_scope_for(target[0]), primary_module(target[0]), target[1]}
      end
      {base, segs.size >= 2 ? segs[-2] : primary_module(ref_file), segs[-1]}
    end

    # `core::routes as core_routes` -> alias_map["core_routes"] = "core::routes"
    # (last two segments of the re-export path).
    private def collect_use_aliases(node : LibTreeSitter::TSNode, source : String, base : String, test_regions : Array(Tuple(Int32, Int32)), alias_map : Hash(AliasKey, String))
      walk(node) do |n|
        next unless Noir::TreeSitter.node_type(n) == "use_as_clause"
        next if RustEngine.inside_test_region?(n, test_regions)
        path = Noir::TreeSitter.field(n, "path")
        ali = Noir::TreeSitter.field(n, "alias")
        next unless path && ali
        segs = Noir::TreeSitter.node_text(path, source).split("::")
        target = segs.size >= 2 ? "#{segs[-2]}::#{segs[-1]}" : segs[-1]
        alias_map[{base, Noir::TreeSitter.node_text(ali, source)}] = target
      end
    end

    # Record every fn whose body builds a route list: its `routes![...]`
    # leaves (keyed `module::fnname`) and any `submod::routes()` sub-collector
    # calls (for the `routes.append(&mut submod::routes())` aggregation form).
    private def collect_route_fns(node : LibTreeSitter::TSNode, source : String,
                                  base : String, path : String,
                                  file_mod : String, test_regions : Array(Tuple(Int32, Int32)),
                                  fn_leaves : Hash(ScopedRouteKey, Array(RouteLeaf)),
                                  fn_appends : Hash(ScopedRouteKey, Array(String)))
      walk(node) do |n|
        next unless Noir::TreeSitter.node_type(n) == "function_item"
        next if RustEngine.inside_test_region?(n, test_regions)
        name_node = Noir::TreeSitter.field(n, "name")
        body = Noir::TreeSitter.field(n, "body")
        next unless name_node && body

        leaves = [] of RouteLeaf
        appends = [] of String
        walk(body) do |b|
          next if RustEngine.inside_test_region?(b, test_regions)
          case Noir::TreeSitter.node_type(b)
          when "macro_invocation"
            collect_routes_macro_leaves(b, source, path, leaves)
          when "call_expression"
            # `routes.append(&mut submod::routes())` (scoped) and the
            # `r.append(&mut aliased_routes())` (bare, resolved via a
            # `use ... as` alias) sub-collector forms. Non-route calls are
            # filtered out at resolution time (resolve_fn_key returns nil).
            cfn = Noir::TreeSitter.field(b, "function")
            appends << Noir::TreeSitter.node_text(cfn, source) if cfn && {"scoped_identifier", "identifier"}.includes?(Noir::TreeSitter.node_type(cfn))
          end
        end
        next if leaves.empty? && appends.empty?
        key = {base, file_mod, Noir::TreeSitter.node_text(name_node, source)}
        fn_leaves[key] = leaves
        fn_appends[key] = appends
      end
    end

    # Find every `.mount(prefix, arg)` call and record it as either a direct
    # `routes![...]` leaf list or a deferred route-collector call to resolve.
    private def collect_mounts(node : LibTreeSitter::TSNode, source : String,
                               base : String, path : String, test_regions : Array(Tuple(Int32, Int32)),
                               mounts : Array(MountEntry))
      bindings = Noir::RustBindings.new(source, test_regions, immutable_only: true)
      each_mount(node, source, path, test_regions, bindings) do |prefix, arg|
        case Noir::TreeSitter.node_type(arg)
        when "macro_invocation"
          leaves = [] of RouteLeaf
          collect_routes_macro_leaves(arg, source, path, leaves)
          unless leaves.empty?
            @direct_mount_files << path
            mounts << {prefix, :list, leaves, nil, base}
          end
        when "call_expression"
          cfn = Noir::TreeSitter.field(arg, "function")
          if cfn && {"scoped_identifier", "identifier"}.includes?(Noir::TreeSitter.node_type(cfn))
            mounts << {prefix, :call, [] of RouteLeaf, Noir::TreeSitter.node_text(cfn, source), base}
          end
        end
      end
    end

    private def each_mount(node, source, path, test_regions, bindings, &block : String, LibTreeSitter::TSNode ->)
      walk(node) do |n|
        next unless Noir::TreeSitter.node_type(n) == "call_expression"
        next if RustEngine.inside_test_region?(n, test_regions)
        fnf = Noir::TreeSitter.field(n, "function")
        next unless fnf && Noir::TreeSitter.node_type(fnf) == "field_expression"
        fld = Noir::TreeSitter.field(fnf, "field")
        next unless fld && Noir::TreeSitter.node_text(fld, source) == "mount"
        args = Noir::TreeSitter.field(n, "arguments")
        next unless args
        named = [] of LibTreeSitter::TSNode
        Noir::TreeSitter.each_named_arg(args) { |c| named << c }
        next unless named.size == 2

        prefix = extract_mount_prefix(bindings.resolve(named[0]), source, path, bindings)
        next unless prefix
        arg = bindings.resolve(named[1])
        block.call(prefix, arg)
      end
    end

    # Tree-sitter exposes vec![...] as unparsed tokens. Blanking only
    # the macro prefix makes its elements ordinary array expressions,
    # with the same byte offsets, line numbers and lexical bindings.
    private def expose_route_vectors(source : String) : String
      code = Noir::RustCodeView.byte_view(source)
      String.new(source.bytesize) do |buffer|
        bytes = Slice.new(buffer, source.bytesize)
        source.to_slice.copy_to(bytes)
        code.scan(/\b(?:std\s*::\s*)?vec\s*!(?=\s*\[)/) do |match|
          (match.byte_begin...match.byte_end).each do |i|
            bytes[i] = ' '.ord.to_u8 unless bytes[i].in?('\n'.ord, '\r'.ord)
          end
        end
        {source.bytesize, 0}
      end
    end

    # Follow only vectors supplied to mount. A Route constructed elsewhere
    # (e.g. a candidate that was never selected) is not a registration.
    private def collect_manual_routes(root, source, path, regions, endpoints)
      bindings = Noir::RustBindings.new(source, regions, immutable_only: true)
      functions = build_function_index(root, source, regions)
      imports = rust_imports(path, source)
      each_mount(root, source, path, regions, bindings) do |prefix, arg|
        vector = manual_vector(arg, source, functions) || next
        Noir::TreeSitter.each_named_arg(vector) do |item|
          next if RustEngine.inside_test_region?(item, regions)
          route = bindings.resolve(item)
          if receiver = clone_receiver(route, source)
            route = bindings.resolve(receiver)
          end
          next unless Noir::TreeSitter.node_type(route) == "call_expression"
          next if RustEngine.inside_test_region?(route, regions) || Noir::TreeSitter.node_has_error?(route)
          endpoint = manual_endpoint(route, prefix, path, source, imports, functions, bindings)
          endpoints << endpoint if endpoint
        end
      end
    end

    private def clone_receiver(node, source) : LibTreeSitter::TSNode?
      return unless Noir::TreeSitter.node_type(node) == "call_expression"
      fn = Noir::TreeSitter.field(node, "function") || return
      field = Noir::TreeSitter.field(fn, "field") || return
      return unless Noir::TreeSitter.node_text(field, source) == "clone"
      args = Noir::TreeSitter.field(node, "arguments") || return
      Noir::TreeSitter.field(fn, "value") unless Noir::TreeSitter.first_named_arg(args)
    end

    # A local collector can return a vector directly. Never pick up an
    # intermediate vector or borrow a method from a different impl.
    private def manual_vector(arg, source, functions) : LibTreeSitter::TSNode?
      return arg if Noir::TreeSitter.node_type(arg) == "array_expression"
      return unless Noir::TreeSitter.node_type(arg) == "call_expression"
      ref = call_function_text(arg, source) || return
      segments = ref.split("::")
      function = functions[segments.last]? || return
      owner = Noir::TreeSitter.parent(function) || return
      if segments.size == 2
        impl = Noir::TreeSitter.parent(owner) || return
        return unless Noir::TreeSitter.node_type(impl) == "impl_item"
        type = Noir::TreeSitter.field(impl, "type") || return
        return unless Noir::TreeSitter.node_text(type, source) == segments.first
      elsif segments.size != 1 || Noir::TreeSitter.node_type(owner) != "source_file"
        return
      end
      body = Noir::TreeSitter.field(function, "body") || return
      tail = nil.as(LibTreeSitter::TSNode?)
      Noir::TreeSitter.each_named_arg(body) { |expr| tail = expr }
      tail if tail && Noir::TreeSitter.node_type(tail) == "array_expression"
    end

    private def rocket_reference(text : String, imports : Noir::RustUseImports::Imports) : String
      ref = Noir::RustCodeView.byte_view(text, comments_only: true).gsub(/\s+/, "").lchop("::")
      head, _, rest = ref.partition("::")
      if target = imports.names[head]?
        return rest.empty? ? target : "#{target}::#{rest}"
      end
      return ref if imports.ambiguous.includes?(head)
      return "rocket::Route::#{rest}" if head == "Route" && imports.globs.includes?("rocket")
      return "rocket::http::Method::#{ref}" if rest.empty? && imports.globs.includes?("rocket::http::Method")
      ref
    end

    private def manual_endpoint(route, prefix, path, source, imports, functions, bindings) : Endpoint?
      constructor = call_function_text(route, source) || return
      owner, _, name = rocket_reference(constructor, imports).rpartition("::")
      return unless owner == "rocket::Route"
      return unless name.in?("new", "ranked")
      arguments = Noir::TreeSitter.field(route, "arguments") || return
      args = [] of LibTreeSitter::TSNode
      Noir::TreeSitter.each_named_arg(arguments) { |child| args << child }
      return unless args.size == (name == "new" ? 3 : 4)
      method_ref = rocket_reference(Noir::TreeSitter.node_text(args[-3], source), imports)
      return unless method_ref.starts_with?("rocket::http::Method::")
      method = method_ref.lchop("rocket::http::Method::").downcase
      return unless rocket_method?(method)
      uri = resolve_rust_str(bindings.resolve(args[-2]), source, path) || return
      return unless uri.starts_with?('/')
      url = Noir::URLPath.join(prefix, canonicalize_rocket_path(uri), :rooted_mount)
      params = extract_params(uri, nil, nil, source, path)
      details = Details.new(PathInfo.new(path, Noir::TreeSitter.node_start_row(route) + 1))
      endpoint = Endpoint.new(url, method.upcase, params, details)
      if handler = functions[Noir::TreeSitter.node_text(args.last, source)]?
        endpoint.handler = rust_handler(handler, source, path)
        attach_handler_callees(handler, source, path, endpoint) if callees_needed?
      end
      endpoint
    end

    # Pull handler leaves out of a `routes![a, mod::b, x::y::z]` macro. The
    # macro body is a flat `token_tree` (scoped paths are NOT single nodes),
    # so we parse the token-tree text: split on commas, take each item's
    # path, and tag the leaf with the segment before it (its module) when
    # the ref is qualified.
    private def collect_routes_macro_leaves(macro_node : LibTreeSitter::TSNode, source : String,
                                            path : String, leaves : Array(RouteLeaf))
      mname = Noir::TreeSitter.field(macro_node, "macro")
      # `openapi_get_routes!` is rocket_okapi's drop-in for `routes!`.
      return unless mname && {"routes", "openapi_get_routes"}.includes?(Noir::TreeSitter.node_text(mname, source).split("::").last)
      token_tree = nil.as(LibTreeSitter::TSNode?)
      Noir::TreeSitter.each_named_child(macro_node) do |child|
        token_tree = child if Noir::TreeSitter.node_type(child) == "token_tree"
      end
      return unless tt = token_tree
      parse_routes_list(Noir::TreeSitter.node_text(tt, source), path, leaves)
    end

    private def parse_routes_list(text : String, path : String, leaves : Array(RouteLeaf))
      inner = Noir::RustCodeView.byte_view(text)
      return if inner.bytesize < 2
      inner[1...-1].split(',').each do |raw|
        ref = raw.split("::").map(&.strip).join("::").lchop("::")
        next unless ref.matches?(/\A(?:r#)?\w+(?:::(?:r#)?\w+)*\z/)
        leaves << {ref.gsub("r#", ""), path}
      end
    end

    # Resolve a route-collector ref (`api::core_routes`, `accounts::routes`,
    # a `routes_var`) to its handler leaves, following `use ... as` aliases
    # and recursing through `routes.append(&mut submod::routes())`. Each leaf
    # is tagged with the collector fn's module (or the ref's own module when
    # the `routes![...]` entry was qualified).
    private def resolve_route_fn(ref : String, base : String, alias_map : Hash(AliasKey, String),
                                 fn_leaves : Hash(ScopedRouteKey, Array(RouteLeaf)),
                                 fn_appends : Hash(ScopedRouteKey, Array(String)),
                                 visited : Set(ScopedRouteKey), acc : Array(RouteLeaf))
      key = resolve_fn_key(ref, base, alias_map, fn_leaves)
      return unless key
      return if visited.includes?(key)
      visited.add(key)
      if leaves = fn_leaves[key]?
        acc.concat(leaves)
      end
      if appends = fn_appends[key]?
        appends.each { |aref| resolve_route_fn(aref, base, alias_map, fn_leaves, fn_appends, visited, acc) }
      end
    end

    private def resolve_fn_key(ref : String, base : String, alias_map : Hash(AliasKey, String),
                               fn_leaves : Hash(ScopedRouteKey, Array(RouteLeaf))) : ScopedRouteKey?
      leaf = ref.split("::").last
      if target = alias_map[{base, leaf}]?
        tsegs = target.split("::")
        if tsegs.size >= 2
          target_key = {base, tsegs[-2], tsegs[-1]}
          return target_key if fn_leaves.has_key?(target_key)
        end
        # A re-export written inside a nested `use a::{ b as c }` group records
        # the alias target relative to that group (`events_routes`, not
        # `core::events_routes`), so it won't be a registry key directly —
        # match it as a unique module-qualified suffix instead.
        tleaf = target.split("::").last
        tmatches = fn_leaves.keys.select { |key| key[0] == base && key[2] == tleaf }
        return tmatches.first if tmatches.size == 1
      end
      segs = ref.split("::")
      if segs.size >= 2
        cand = {base, segs[-2], segs[-1]}
        return cand if fn_leaves.has_key?(cand)
      end
      matches = fn_leaves.keys.select { |key| key[0] == base && key[2] == leaf }
      matches.size == 1 ? matches.first : nil
    end

    # `.mount("/api", ...)` / `.mount([basepath, "/api"].concat(), ...)` /
    # `.mount(format-free array forms, ...)` → the literal prefix. Non-literal
    # segments (a `basepath` config var) contribute nothing; the literal parts
    # are joined, matching Rocket's runtime concatenation for the common
    # empty-base default.
    private def extract_mount_prefix(node : LibTreeSitter::TSNode, source : String, path : String,
                                     bindings : Noir::RustBindings, depth : Int32 = 0) : String?
      return if depth > 16
      if literal = resolve_rust_str(node, source, path)
        return literal
      end
      return unless Noir::TreeSitter.node_type(node) == "call_expression"
      fnf = Noir::TreeSitter.field(node, "function") || return
      fld = Noir::TreeSitter.field(fnf, "field") || return
      recv = Noir::TreeSitter.field(fnf, "value") || return
      args = Noir::TreeSitter.field(node, "arguments") || return
      separator = ""
      method = Noir::TreeSitter.node_text(fld, source)
      case method
      when "to_owned", "to_string", "as_str", "into"
        return if Noir::TreeSitter.first_named_arg(args)
        return extract_mount_prefix(bindings.resolve(recv), source, path, bindings, depth + 1)
      when "join"
        arg = Noir::TreeSitter.first_named_arg(args) || return
        separator = mount_segment(arg, source, path, bindings) || return
      when "concat"
        return if Noir::TreeSitter.first_named_arg(args)
      else
        return
      end
      array = bindings.resolve(recv)
      return unless Noir::TreeSitter.node_type(array) == "array_expression"
      parts = [] of String
      Noir::TreeSitter.each_named_arg(array) do |el|
        if part = mount_segment(el, source, path, bindings)
          parts << part
        elsif method == "join"
          return
        end
      end
      parts.join(separator) unless parts.empty?
    end

    private def mount_segment(node, source, path, bindings) : String?
      value = bindings.resolve(node)
      # Empty strings are meaningful separators or boundary segments.
      Noir::RustStringLiteral.from_node(value, source) || resolve_rust_str(value, source, path)
    end

    private def rocket_function_name(function : LibTreeSitter::TSNode, source : String) : String?
      name = Noir::TreeSitter.field(function, "name")
      name ? Noir::TreeSitter.node_text(name, source).lchop("r#") : nil
    end

    # Mount prefix(es) for a handler, matched module-aware so a leaf shared
    # across modules only inherits the prefix of the module that registers
    # it. nil when the handler isn't mounted anywhere visible.
    private def lookup_mount_prefixes(leaf : String, file_path : String,
                                      function : LibTreeSitter::TSNode, source : String) : Array(String)?
      index = @mount_index
      return unless index
      index[{crate_scope_for(file_path), inline_mod_name(function, source) || primary_module(file_path), leaf}]?
    end

    # Name of the inline `mod name { .. }` directly enclosing `node`, if any.
    private def inline_mod_name(node : LibTreeSitter::TSNode, source : String) : String?
      current = node
      while current = Noir::TreeSitter.parent(current)
        next unless Noir::TreeSitter.node_type(current) == "mod_item"
        return Noir::TreeSitter.field(current, "name").try { |n| Noir::TreeSitter.node_text(n, source).lchop("r#") }
      end
      nil
    end

    # `#[get("/x")]` / `#[post("/x", data = "<body>")]` →
    # `{route, METHOD, data_var?, attr_row_1based}`. Returns `nil` for
    # non-routing attributes.
    private def extract_route(attr_item : LibTreeSitter::TSNode,
                              source : String) : Tuple(String, String, String?, Int32)?
      attr = find_named_child(attr_item, "attribute")
      return unless attr

      attr_name = nil.as(String?)
      Noir::TreeSitter.each_named_child(attr) do |child|
        case Noir::TreeSitter.node_type(child)
        when "identifier", "scoped_identifier"
          # `#[get]` or `#[rocket::get]`; another crate's `#[x::get]` is not Rocket's.
          segs = Noir::TreeSitter.node_text(child, source).downcase.lchop("::").split("::")
          attr_name = segs[-1] if segs.size == 1 || (segs.size == 2 && segs[0] == "rocket")
          break
        end
      end
      return unless attr_name

      arguments = Noir::TreeSitter.field(attr, "arguments")
      return unless arguments

      return unless attr_name == "route" || HTTP_VERBS.includes?(attr_name)
      route_path, verb, data_param = parse_token_tree(arguments, source, attr_name)
      return unless route_path && verb && (verb == "*" || rocket_method?(verb))
      {route_path, verb.upcase, data_param, Noir::TreeSitter.node_start_row(attr_item) + 1}
    end

    private def rocket_method?(method : String) : Bool
      HTTP_VERBS.includes?(method) || method.in?("trace", "connect")
    end

    # Both #[route(GET, uri = "...")] and #[route("...", method = GET)]
    # allow other metadata. Only the positional path or uri can set the
    # URL, even when format or data comes first.
    private def parse_token_tree(token_tree : LibTreeSitter::TSNode, source : String,
                                 attr_name : String) : Tuple(String?, String?, String?)
      route_path = nil.as(String?)
      data_param = nil.as(String?)
      verb = attr_name == "route" ? nil : attr_name
      key = nil.as(String?)
      first = true
      Noir::TreeSitter.each_named_arg(token_tree) do |child|
        case Noir::TreeSitter.node_type(child)
        when "string_literal", "raw_string_literal"
          if first || key == "uri"
            route_path = string_content(child, source)
            verb = "*" if first && attr_name == "route"
          elsif key == "data"
            data_param = strip_angle_brackets(string_content(child, source))
          elsif key == "method" && attr_name == "route"
            verb = string_content(child, source).try(&.downcase)
            verb = nil if verb == "*"
          end
          key = nil
        when "identifier", "scoped_identifier"
          name = Noir::TreeSitter.node_text(child, source)
          if attr_name == "route" && (key == "method" || (first && rocket_method?(name.downcase)))
            verb = name.downcase
            key = nil
          else
            key = name
            verb = nil if name == "method" && attr_name == "route"
          end
        else
          key = nil
        end
        first = false
      end
      {route_path, verb, data_param}
    end

    private def strip_angle_brackets(value : String?) : String?
      return unless value
      if value.starts_with?('<') && value.ends_with?('>')
        value[1..-2]
      else
        value
      end
    end

    # `/users/<id>` / `/search?<q>&<limit>` / `data = "<body>"` get
    # rolled together here so the legacy spec's param ordering stays
    # stable.
    # `/path/<id>?<q>&<limit>` → `/path/{id}`. Strips the inline
    # query-spec suffix Rocket attributes use to declare query
    # params and converts the `<name>` path bracket form to the
    # canonical `{name}` placeholder. A trailing-segments param
    # (`<path..>`) matches zero or more segments, so it becomes the
    # rest placeholder `{*path}` that `trace` and the OAS builders
    # already read as a catch-all, not a one-segment `{path}`.
    private def canonicalize_rocket_path(route : String) : String
      path_part = route.split("?", 2)[0]
      path_part.gsub(/<([^>]+)>/) do |_|
        inner = $1
        name = inner.split("..").first.strip
        inner.strip.ends_with?("..") ? "{*#{name}}" : "{#{name}}"
      end
    end

    private def extract_params(route : String, data_param : String?,
                               function : LibTreeSitter::TSNode?, source : String, path : String) : Array(Param)
      params = [] of Param
      types = parameter_types(function, source) if function && (data_param || route.includes?("..>"))

      parts = route.split("?", 2)
      path_part = parts[0]
      query_part = parts[1]?

      # Tolerate the trailing-segments form `<name..>` so the captured name
      # matches the `{name}` placeholder canonicalize_rocket_path emits.
      path_part.scan(/<(\w+)(?:\.\.)?>/) do |match|
        name = match[1]
        params << Param.new(name, "", "path") unless params.any? { |p| p.name == name && p.param_type == "path" }
      end

      if query_part
        query_part.scan(/<(\w+)>/) do |match|
          name = match[1]
          params << Param.new(name, "", "query") unless params.any? { |p| p.name == name && p.param_type == "query" }
        end
        # `?<data..>` hands every remaining query field to `data`'s
        # `FromForm` type, so its fields are the query params.
        query_part.scan(/<(\w+)\.\.>/) do |match|
          next unless (type = types.try(&.[]?(match[1]))) && (resolved = resolve_input_type(type))
          rust_struct_fields(resolved[1], path).try &.names.each do |name|
            params << Param.new(name, "", "query") unless params.any? { |p| p.name == name && p.param_type == "query" }
          end
        end
      end

      if data_param && !data_param.empty?
        type = types.try(&.[]?(data_param))
        resolved = type ? resolve_input_type(type) : nil
        fields = resolved && resolved[0] ? rust_struct_fields(resolved[1], path) : nil
        if fields && resolved && (location = resolved[0])
          fields.names.each { |name| params << Param.new(name, "", location) }
        end
        params << Param.new(data_param, "", "body") unless fields && fields.complete
      end

      params
    end

    # Rocket's data guards that decode a body into a type, by wire format.
    BODY_GUARDS = {"Json" => "json", "Form" => "form", "MsgPack" => "body"}
    # Wrappers that change how a value decodes or whether it is required,
    # not which fields it reads.
    TRANSPARENT_WRAPPERS = Set{"Option", "Vec", "Box", "Strict", "Lenient"}

    # `pattern => type` text of each fn parameter.
    private def parameter_types(function : LibTreeSitter::TSNode, source : String) : Hash(String, String)
      types = {} of String => String
      params_node = Noir::TreeSitter.field(function, "parameters") || return types
      Noir::TreeSitter.each_named_child(params_node) do |param|
        next unless Noir::TreeSitter.node_type(param) == "parameter"
        pattern = Noir::TreeSitter.field(param, "pattern")
        type = Noir::TreeSitter.field(param, "type")
        next unless pattern && type
        types[Noir::TreeSitter.node_text(pattern, source).lchop("mut ").strip] = Noir::TreeSitter.node_text(type, source)
      end
      types
    end

    # `Json<Vec<Foo>>` -> `{"json", "Foo"}`; `Foo` -> `{nil, "Foo"}`. nil for
    # any wrapper that is neither a body guard nor transparent, since its
    # generic argument need not be what the request decodes into.
    private def resolve_input_type(type : String) : Tuple(String?, String)?
      location = nil.as(String?)
      current = type
      loop do
        current = current.strip.lchop('&').strip.sub(/\A'\w+\s+/, "").sub(/\Amut\s+/, "")
        m = current.match(/\A(?:\w+::)*(\w+)\s*<(.*)>\z/m) || break
        if body = BODY_GUARDS[m[1]]?
          location ||= body
        elsif !TRANSPARENT_WRAPPERS.includes?(m[1])
          return
        end
        current = m[2]
      end
      leaf = current.match(/\A(?:\w+::)*(\w+)\z/) || return
      {location, leaf[1]}
    end

    # Cookies and headers come from the function signature + body.
    # The `CookieJar` signature gate from the legacy analyzer is
    # preserved — `cookies.get(...)` only counts when the function
    # actually takes a `CookieJar`.
    private def extract_function_extras(function : LibTreeSitter::TSNode,
                                        source : String,
                                        endpoint : Endpoint)
      has_cookie_jar = false
      params_node = Noir::TreeSitter.field(function, "parameters")
      if params_node
        Noir::TreeSitter.each_named_child(params_node) do |param|
          has_cookie_jar = true if Noir::TreeSitter.node_text(param, source).includes?("CookieJar")
        end
      end

      body = Noir::TreeSitter.field(function, "body")
      return unless body

      walk(body) do |call|
        next unless Noir::TreeSitter.node_type(call) == "call_expression"
        fn_text = call_function_text(call, source)
        next if fn_text.nil?

        if has_cookie_jar && (fn_text.ends_with?(".get") || fn_text.ends_with?(".get_private"))
          name = first_string_arg(Noir::TreeSitter.field(call, "arguments"), source)
          if name && !endpoint.params.any? { |p| p.name == name && p.param_type == "cookie" }
            endpoint.push_param(Param.new(name, "", "cookie"))
          end
        elsif fn_text.ends_with?(".headers().get")
          name = first_string_arg(Noir::TreeSitter.field(call, "arguments"), source)
          if name && !endpoint.params.any? { |p| p.name == name && p.param_type == "header" }
            endpoint.push_param(Param.new(name, "", "header"))
          end
        end
      end
    end
  end
end
