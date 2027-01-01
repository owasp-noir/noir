require "../../engines/rust_engine"
require "./rocket/generated_routes"
require "./rocket/file_servers"
require "./rocket/iterated_mounts"
require "../../../ext/tree_sitter/tree_sitter"
require "../../../miniparsers/rust_callee_extractor_ts"
require "../../../miniparsers/rust_rocket_base"

module Analyzer::Rust
  # Rocket analyzer (tree-sitter port). Rocket attaches routes via
  # `#[get("/x")]` / `#[post("/x", data = "<body>")]` outer attribute
  # macros. tree-sitter-rust leaves macro argument lists as
  # `token_tree`, but the lexer still tags `string_literal` /
  # `identifier` children inside — we walk those for the route path,
  # the `data = "<...>"` form, query / path angle-bracket params, and
  # `CookieJar` / `headers().get(...)` body uses.
  class Rocket < RustEngine
    include GeneratedRoutes
    include FileServers
    include IteratedMounts

    analyzer_for "rust_rocket"

    # Only files inside a crate that depends on `rocket`. See
    # `RustEngine#crate_dependencies` — without this every Rust analyzer
    # sees every `.rs` file in the scan.
    protected def crate_dependencies : Array(String)
      ["rocket"]
    end

    # A file identifies an out-of-line module. Keep the full inline
    # module path too, so e.g. a::v1::index and b::v1::index stay distinct.
    alias ScopedRouteKey = Tuple(String, String, String)
    record RouteLeaf, ref : String, base : String
    record RouteList, path : String, scope : String, imports : Noir::RustUseImports::Imports?,
      leaves : Array(RouteLeaf) = [] of RouteLeaf, calls : Array(String) = [] of String,
      files : Array(FileServers::FileMount) = [] of FileServers::FileMount,
      returned : Array(String) = [] of String

    MOUNT_INDEX_EVIDENCE_RE = /\bmount\s*[(\/]/

    # Cross-file `.mount()` prefix composition. A Rocket handler's real URL
    # is its `#[get("/x")]` attribute path prefixed by the base it is mounted
    # under — but the `.mount("/api", routes![...])` call lives in `main.rs`
    # while the handler lives in another module, so the per-file pass emits
    # `/x` instead of `/api/x`. `analyze` walks the project once up front to
    # build a `{file, inline_module, handler_leaf} => [prefix]` index, resolving:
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
      @file_mounts.clear
      @static_files.clear
      @mount_index = build_mount_index
      super
      append_file_servers
      result
    end

    def analyze_file(path : String) : Array(Endpoint)
      endpoints = [] of Endpoint
      source = read_file_content(path)
      manual = source.includes?("Route") && mount_candidate?(source) && source.matches?(/::\s*(?:new|ranked)\b/)
      attributes = route_attribute_candidate?(source)
      return endpoints unless attributes || manual
      include_callee = callees_needed?
      extras = source.includes?("CookieJar") || source.includes?(".headers().get")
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
              extract_function_extras(function, source, endpoint) if extras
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

    private def mount_candidate?(source : String) : Bool
      source.includes?("mount") && source.matches?(MOUNT_INDEX_EVIDENCE_RE)
    end

    # Keep owned keys in the project index. Tree nodes and local bindings
    # are borrowed only for the lifetime of a single parse.
    private def build_mount_index : Hash(ScopedRouteKey, Array(String))
      collectors = {} of ScopedRouteKey => RouteList
      mounts = [] of Tuple(String, RouteList, Bool)
      unvisited = nil.as(Set(String)?)
      accepted_rust_files.each do |path|
        src = read_file_content(path)
        next unless mount_candidate?(src)
        with_route_file(path, src) do |root, regions, bindings, maps, imports|
          has_calls = false
          scope = FileServers::FileScope.new(path, src, bindings)
          site = MountSite.new(path, src, root, regions, bindings, maps, imports)
          each_mount(site, bare: true) do |prefix, nodes, arg, called, path, src, root, regions, bindings, maps, imports| # ameba:disable Lint/ShadowingOuterLocalVar
            routes = route_list(arg, path, src, imports)
            if ref = server_helper(nodes[1], scope)
              routes.returned << ref
            end
            if file = file_server(nodes[1], scope)
              routes.files << file
            elsif mapped = maps.try(&.mapped_list(arg))
              collect_routes_macro_leaves(mapped[0], src, routes, mapped[1])
            elsif lists = called ? [arg] : mount_inputs(arg, src, regions, bindings)
              lists.each do |list|
                if target = called ? collector_path(list, src) : collector_ref(list, src)
                  # Once the returned vector is known, walking the whole
                  # function would also register unrelated temporary lists.
                  next if collect_generated_routes(target, list, prefix, path, src, bindings)
                  routes.calls << target
                else
                  collect_routes_macro_leaves(list, src, routes)
                end
              end
            elsif src.includes?("push") && Noir::TreeSitter.node_type(arg) == "identifier"
              if block = route_binding_block(arg)
                factory = Factory.new(path, src, root, prefix, rust_imports(path, src), regions)
                generated_vector(factory, block, arg, Values.new)
              end
            end
            has_calls = true unless routes.calls.empty?
            @direct_mount_files << path unless routes.leaves.empty? || path != site.path
            mounts << {prefix, routes, exact_prefix?(nodes[0], scope)} unless routes.leaves.empty? && routes.calls.empty? && routes.files.empty?
          end
          # Reuse this tree for local collectors while it is still alive.
          if has_calls
            (unvisited ||= accepted_rust_files.to_set).delete(path)
            collect_route_fns(root, scope, regions, maps, collectors, imports)
          end
        end
      end

      # Follow calls from mounts, including forwarding modules without a
      # routes! macro. Never open a resolved file outside the scan snapshot.
      index = {} of ScopedRouteKey => Array(String)
      mounts.each do |prefix, routes, exact|
        visited = Set(ScopedRouteKey).new
        pending = [routes]
        while current = pending.pop?
          current.leaves.each do |leaf|
            base = leaf.base.empty? ? prefix : Noir::URLPath.join(prefix, leaf.base, :rooted_mount)
            key = route_key(leaf.ref, current)
            bucket = index[key] ||= [] of String
            bucket << base unless bucket.includes?(base)
          end
          current.calls.each do |ref|
            key = route_key(ref, current)
            next unless visited.add?(key)
            path = key[0]
            if unvisited.try(&.delete(path))
              src = read_file_content(path)
              with_route_file(path, src) do |root, regions, bindings, maps, imports|
                scope = FileServers::FileScope.new(path, src, bindings)
                collect_route_fns(root, scope, regions, maps, collectors, imports)
              end
            end
            if child = collectors[key]?
              pending << child
            end
          end
        end
        mount_file_server(prefix, routes, collectors) if exact
      end
      index
    end

    private def with_route_file(path, src, tree_source = src, &)
      regions = RustEngine.collect_cfg_test_regions(src)
      Noir::TreeSitter.parse_rust(tree_source) do |root|
        bindings = Noir::RustBindings.new(src, regions, immutable_only: true)
        maps = Noir::RustRocketBase.new(root, src, regions, bindings) if src.includes?("map_base") || src.includes?("rebase")
        imports = {} of UInt32 => Noir::RustUseImports::Imports
        yield root, regions, bindings, maps, imports
      end
    rescue e
      logger.debug "rocket mount-index scan error #{path}: #{e}"
    end

    private def route_binding_block(arg)
      block = Noir::TreeSitter.parent(arg)
      while block && Noir::TreeSitter.node_type(block) != "block"
        return if Noir::TreeSitter.node_type(block).in?("closure_expression", "function_item")
        block = Noir::TreeSitter.parent(block)
      end
      block
    end

    # Mutable vectors are safe to follow only while every use between the
    # initializer and mount adds known routes. Reject the entire prefix on
    # reassignment, borrowing, or a mutation inside another expression.
    private def mount_inputs(arg, source, regions, bindings) : Array(LibTreeSitter::TSNode)?
      return [arg] if Noir::TreeSitter.node_type(arg).in?("macro_invocation", "call_expression")
      binding = bindings.lookup(arg) || return
      return if binding.value
      block = route_binding_block(arg) || return

      name = Noir::TreeSitter.node_text(arg, source).lchop("r#")
      # The routes! macro and a variable named routes can coexist.
      use = Regex.new("(?<!\\w)#{Regex.escape(name)}(?!\\w|\\s*!)")
      stop = LibTreeSitter.ts_node_start_byte(arg).to_i
      lists = [] of LibTreeSitter::TSNode
      Noir::TreeSitter.each_named_child(block) do |stmt|
        start = LibTreeSitter.ts_node_start_byte(stmt).to_i
        next if start < binding.id || RustEngine.inside_test_region?(stmt, regions)
        break if start >= stop
        if start == binding.id
          pattern = Noir::TreeSitter.field(stmt, "pattern") || return
          return unless Noir::TreeSitter.node_type(pattern) == "identifier" && find_named_child(stmt, "mutable_specifier")
          list = Noir::TreeSitter.field(stmt, "value") || return
        else
          finish = Math.min(stop, LibTreeSitter.ts_node_end_byte(stmt).to_i)
          text = source.byte_slice(start, finish - start)
          next unless text.includes?(name) && Noir::RustCodeView.byte_view(text).matches?(use)
          return if finish == stop || lists.empty?
          list = appended_list(stmt, name, source) || return
        end
        unless route_macro?(list, source)
          return unless collector_ref(list, source)
          # A local value with the name of a collector is not that function.
          if Noir::TreeSitter.field(list, "function").try { |fn| bindings.locally_bound?(fn) }
            start == binding.id ? return : next
          end
        end
        lists << list
      end
      lists
    end

    private def appended_list(stmt, name, source)
      return unless Noir::TreeSitter.node_type(stmt) == "expression_statement"
      call = Noir::TreeSitter.first_named_arg(stmt) || return
      return unless Noir::TreeSitter.node_type(call) == "call_expression"
      fn = Noir::TreeSitter.field(call, "function") || return
      receiver = Noir::TreeSitter.field(fn, "value") || return
      return unless Noir::TreeSitter.node_text(receiver, source).lchop("r#") == name
      field = Noir::TreeSitter.field(fn, "field") || return
      args = Noir::TreeSitter.field(call, "arguments") || return
      return unless Noir::TreeSitter.named_arg_count(args) == 1
      arg = Noir::TreeSitter.first_named_arg(args) || return
      case Noir::TreeSitter.node_text(field, source)
      when "extend"
        arg
      when "append"
        return unless Noir::TreeSitter.node_type(arg) == "reference_expression" && find_named_child(arg, "mutable_specifier")
        Noir::TreeSitter.field(arg, "value")
      end
    end

    # Resolve aliases, grouped re-exports and module files with the shared
    # resolver. Inline modules are relative to the referencing module.
    private def route_key(ref : String, list : RouteList) : ScopedRouteKey
      path, scope = list.path, list.scope
      parts = ref.split("::")
      if imports = list.imports
        head = parts.first
        unless imports.fns.has_key?(head) || imports.mods.includes?(head) || imports.ambiguous_fns.includes?(head) || imports.ambiguous.includes?(head)
          if target = imports.names[head]?
            parts = target.split("::") + parts[1..]
          elsif parts.size == 1 && imports.globs.includes?("super")
            parts.unshift("super")
          end
        end
      end
      name = parts.pop
      local = scope.empty? ? [] of String : scope.split("::")
      if parts.first? == "crate"
        local.clear
      elsif parts.first? == "self"
        parts.shift
      else
        while parts.first? == "super" && !local.empty?
          local.pop
          parts.shift
        end
      end
      if local.empty?
        if target = resolve_rust_fn((parts + [name]).join("::"), path)
          return {target[0], "", target[1]}
        end
        if full = rust_imports(path).names[parts.first? || name]?
          if parts.empty?
            parts = full.split("::")
            name = parts.pop
          else
            parts = full.split("::") + parts[1..]
          end
          parts.shift if parts.first? == "self"
        end
        # The shared resolver stops at an inline module. Keep the file
        # it belongs to when a path mixes inline and external modules.
        if parts.first? == "crate"
          parts.shift
          path = rust_crate_root_of(path) || path
        end
        while parts.size > 1
          child = rust_child_module(path, parts.first) || break
          path = child
          parts.shift
        end
      end
      {path, (local + parts).join("::"), name}
    end

    private def collector_ref(call, source) : String?
      return unless Noir::TreeSitter.node_type(call) == "call_expression"
      fn = Noir::TreeSitter.field(call, "function") || return
      collector_path(fn, source) if Noir::TreeSitter.node_type(fn).in?("scoped_identifier", "identifier")
    end

    private def collector_path(fn, source) : String
      return Noir::TreeSitter.node_text(fn, source).lchop("r#") if Noir::TreeSitter.node_type(fn) == "identifier"
      ref = Noir::RustCodeView.byte_view(Noir::TreeSitter.node_text(fn, source), comments_only: true)
      ref.gsub(/\s+/, "").gsub("r#", "").lchop("::")
    end

    # Inline imports are local to their declaration list. In particular
    # `use super::*` exposes parent handlers unless a local item shadows one.
    private def route_list(node, path, source, imports) : RouteList
      scope = inline_scope(node, source)
      unless scope.empty?
        cursor = node
        while cursor = Noir::TreeSitter.parent(cursor)
          next unless Noir::TreeSitter.node_type(cursor) == "mod_item"
          body = Noir::TreeSitter.field(cursor, "body") || break
          key = LibTreeSitter.ts_node_start_byte(body)
          local = imports[key] ||= Noir::RustUseImports.parse(body, source)
          return RouteList.new(path, scope, local)
        end
      end
      RouteList.new(path, scope, nil)
    end

    private def collect_route_fns(root, scope, regions, maps, collectors, imports)
      path, source = scope.path, scope.source
      walk(root) do |function|
        next unless Noir::TreeSitter.node_type(function) == "function_item"
        next if RustEngine.inside_test_region?(function, regions)
        name = rocket_function_name(function, source) || next
        body = Noir::TreeSitter.field(function, "body") || next
        owner = Noir::TreeSitter.parent(function) || next
        next unless Noir::TreeSitter.node_type(owner).in?("source_file", "declaration_list")
        routes = route_list(function, path, source, imports)
        owner_scope = routes.scope
        if item = Noir::TreeSitter.parent(owner)
          case Noir::TreeSitter.node_type(item)
          when "impl_item"
            type = Noir::TreeSitter.field(item, "type") || next
            next unless Noir::TreeSitter.node_type(type) == "type_identifier"
            owner_scope = [routes.scope, Noir::TreeSitter.node_text(type, source)].reject(&.empty?).join("::")
          when "mod_item"
          else
            next
          end
        end
        # A second definition is a cfg alternative: keep neither directory.
        unless collectors.has_key?({path, owner_scope, name})
          returned_file_server(function, scope, routes)
        end
        if forwarded = forwarded_collector(body, source, regions)
          routes.calls << forwarded
          collectors[{path, owner_scope, name}] = routes
          next
        end
        mapped = {} of UInt32 => String if maps
        each_collector_expression(body, regions) do |node|
          case Noir::TreeSitter.node_type(node)
          when "macro_invocation"
            base = mapped.try(&.[]?(LibTreeSitter.ts_node_start_byte(node))) || ""
            collect_routes_macro_leaves(node, source, routes, base)
          when "call_expression"
            # The walk visits a mapped list before its routes! child.
            if mapped && (pair = maps.try(&.mapped_list(node)))
              mapped[LibTreeSitter.ts_node_start_byte(pair[0])] = pair[1]
            elsif ref = collector_ref(node, source)
              routes.calls << ref
            end
          end
        end
        next if routes.leaves.empty? && routes.calls.empty? && routes.files.empty?
        collectors[{path, owner_scope, name}] = routes
      end
    end

    # A tail call with no arguments cannot consume earlier local vectors.
    # Keep the full walk for branches with early returns or cfg alternatives.
    private def forwarded_collector(body, source, regions) : String?
      tail = nil.as(LibTreeSitter::TSNode?)
      Noir::TreeSitter.each_named_arg(body) { |expr| tail = expr }
      call = tail || return
      return if RustEngine.inside_test_region?(call, regions)
      ref = collector_ref(call, source) || return
      args = Noir::TreeSitter.field(call, "arguments") || return
      return if Noir::TreeSitter.first_named_arg(args)
      text = Noir::TreeSitter.node_text(body, source)
      ref unless Noir::RustCodeView.byte_view(text).matches?(/\b(?:return|cfg|cfg_attr)\b/)
    end

    # Nested functions own their own lists. A statement that discards a
    # list should not import it, but still descend into append arguments.
    private def each_collector_expression(node, regions, depth = 0, &block : LibTreeSitter::TSNode ->) : Nil
      return if depth > Noir::TreeSitter::MAX_AST_DEPTH
      statement = Noir::TreeSitter.node_type(node) == "expression_statement"
      Noir::TreeSitter.each_named_child(node) do |child|
        next if RustEngine.inside_test_region?(child, regions)
        case Noir::TreeSitter.node_type(child)
        when "function_item", "mod_item", "closure_expression"
          next
        when "call_expression", "macro_invocation"
          block.call(child) unless statement
        end
        each_collector_expression(child, regions, depth + 1, &block)
      end
    end

    private def each_mount(site, bare = false, &block : String, Array(LibTreeSitter::TSNode), *MountParts ->)
      with_exposed_tree(site) { |exposed| walk_mounts(exposed, bare, &block) }
    end

    private def walk_mounts(site, bare, &block : String, Array(LibTreeSitter::TSNode), *MountParts ->)
      node, source, test_regions, bindings = site.root, site.source, site.regions, site.bindings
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

        next if iterated_mounts(n, named, site, bare, &block)
        prefix = extract_mount_prefix(named[0], site)
        next unless prefix
        arg = bindings.resolve(named[1])
        block.call(prefix, named, *MountValue.new(arg, site).parts)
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
      index = {path => build_function_index(root, source, regions)}
      maps = Noir::RustRocketBase.new(root, source, regions, bindings) if source.includes?("map_base") || source.includes?("rebase")
      site = MountSite.new(path, source, root, regions, bindings, maps, {} of UInt32 => Noir::RustUseImports::Imports)
      each_mount(site) do |prefix, _, arg, _, path, source, root, regions, bindings, maps| # ameba:disable Lint/ShadowingOuterLocalVar
        functions = index[path]? || build_function_index(root, source, regions)
        imports = rust_imports(path, source)
        vector = manual_vector(arg, source, functions) || next
        Noir::TreeSitter.each_named_arg(vector) do |item|
          next if RustEngine.inside_test_region?(item, regions)
          route = bindings.resolve(item)
          base = prefix
          16.times do
            if receiver = clone_receiver(route, source)
              route = bindings.resolve(receiver)
            elsif rebased = maps.try(&.rebased_route(route))
              base = Noir::URLPath.join(base, rebased[1], :rooted_mount)
              route = bindings.resolve(rebased[0])
            else
              break
            end
          end
          next unless Noir::TreeSitter.node_type(route) == "call_expression"
          next if RustEngine.inside_test_region?(route, regions) || Noir::TreeSitter.node_has_error?(route)
          endpoint = manual_endpoint(route, base, path, source, imports, functions, bindings)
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
      args = route_constructor_args(route, source, imports) || return
      method = route_method(args[-3], source, imports) || return
      uri = resolve_rust_str(bindings.resolve(args[-2]), source, path) || return
      endpoint = constructed_endpoint(route, prefix, method, uri, path, source) || return
      if handler = functions[Noir::TreeSitter.node_text(args.last, source)]?
        endpoint.handler = rust_handler(handler, source, path)
        attach_handler_callees(handler, source, path, endpoint) if callees_needed?
      end
      endpoint
    end

    private def route_macro?(node, source) : Bool
      return false unless Noir::TreeSitter.node_type(node) == "macro_invocation"
      mname = Noir::TreeSitter.field(node, "macro") || return false
      Noir::TreeSitter.node_text(mname, source).split("::").last.in?("routes", "openapi_get_routes")
    end

    # Macro arguments are a flat token tree. Keep the registration
    # scope even when the same handler name appears in another list.
    private def collect_routes_macro_leaves(macro_node, source, routes, base = "")
      return unless route_macro?(macro_node, source)
      tree = find_named_child(macro_node, "token_tree") || return
      inner = Noir::RustCodeView.byte_view(Noir::TreeSitter.node_text(tree, source))
      return if inner.bytesize < 2
      inner[1...-1].split(',').each do |raw|
        ref = raw.split("::").map(&.strip).join("::").lchop("::")
        next unless ref.matches?(/\A(?:r#)?\w+(?:::(?:r#)?\w+)*\z/)
        routes.leaves << RouteLeaf.new(ref.gsub("r#", ""), base)
      end
    end

    # `.mount("/api", ...)` / `.mount([basepath, "/api"].concat(), ...)` /
    # `.mount(format-free array forms, ...)` → the literal prefix. Non-literal
    # segments (a `basepath` config var) contribute nothing; the literal parts
    # are joined, matching Rocket's runtime concatenation for the common
    # empty-base default.
    private def extract_mount_prefix(node, site, row : MountRow? = nil, depth = 0) : String?
      return if depth > 16
      value = mount_value(node, site, row) || return
      node, site, source, path = value.node, value.site, value.site.source, value.site.path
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
        return extract_mount_prefix(recv, site, row, depth + 1)
      when "join"
        arg = Noir::TreeSitter.first_named_arg(args) || return
        separator = mount_part(arg, site, row) || return
      when "concat"
        return if Noir::TreeSitter.first_named_arg(args)
      else
        return
      end
      value = mount_value(recv, site, row) || return
      array, site = value.node, value.site
      return unless Noir::TreeSitter.node_type(array) == "array_expression"
      parts = [] of String
      Noir::TreeSitter.each_named_arg(array) do |el|
        if part = mount_part(el, site, row)
          parts << part
        elsif row || method == "join" || iterated_segment?(el, site)
          return
        end
      end
      parts.join(separator) unless parts.empty?
    end

    private def mount_value(node, site, row) : MountValue?
      value = row ? iterated_value(node, site, row) : MountValue.new(site.bindings.resolve(node), site)
      value unless value && row && value.site.bindings.locally_bound?(value.node)
    end

    private def mount_part(node, site, row) : String?
      value = mount_value(node, site, row) || return
      mount_segment(value.node, value.site.source, value.site.path, value.site.bindings)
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
      index[{file_path, inline_scope(function, source), leaf}]?
    end

    private def inline_scope(node, source) : String
      scope = [] of String
      current = node
      while current = Noir::TreeSitter.parent(current)
        next unless Noir::TreeSitter.node_type(current) == "mod_item"
        name = Noir::TreeSitter.field(current, "name") || next
        scope << Noir::TreeSitter.node_text(name, source).lchop("r#")
      end
      scope.reverse!.join("::")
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
