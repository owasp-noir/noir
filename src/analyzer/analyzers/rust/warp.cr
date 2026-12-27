require "../../engines/rust_engine"
require "../../../ext/tree_sitter/tree_sitter"
require "../../../miniparsers/rust_callee_extractor_ts"

module Analyzer::Rust
  # Warp analyzer (tree-sitter port). Warp expresses each endpoint
  # as one `let_declaration` whose value is a chain of filter
  # combinators:
  #
  #     let get_user = warp::path("users")
  #         .and(warp::path::param::<u32>())
  #         .and(warp::path::end())
  #         .and(warp::get())
  #         .map(handler);
  #
  # The analyzer walks every `let_declaration`, inspects its value
  # subtree for the warp::* call shapes, and assembles a single
  # `Endpoint` from them.
  class Warp < RustEngine
    analyzer_for "rust_warp"

    # Only files inside a crate that depends on `warp`. See
    # `RustEngine#crate_dependencies` — without this every Rust analyzer
    # sees every `.rs` file in the scan.
    protected def crate_dependencies : Array(String)
      ["warp"]
    end

    @external_handler_callee_cache = {} of String => Array(Noir::RustCalleeExtractor::Entry)
    @external_handler_miss_cache = Set(String).new
    @external_handler_callee_cache_mutex = Mutex.new

    # Precompiled union for collect_warp_mounts' per-function-body evidence
    # check, so it costs a single PCRE2 match instead of two naive substring
    # scans.
    ROUTE_FN_EVIDENCE_RE = Regex.union("warp::path(", "warp::path!")

    def analyze
      @external_handler_callee_cache_mutex.synchronize do
        @external_handler_callee_cache.clear
        @external_handler_miss_cache.clear
      end
      super
    end

    def analyze_file(path : String) : Array(Endpoint)
      endpoints = [] of Endpoint
      source = read_file_content(path)
      return endpoints unless source.includes?("path") && source.includes?("warp::")
      include_callee = callees_needed?
      test_regions = RustEngine.collect_cfg_test_regions(source)

      Noir::TreeSitter.parse_rust(source) do |root|
        function_index = build_function_index(root, source, test_regions)
        seen = Set(Int32).new
        # A composition root like `warp::path("api").and(backend(config))`
        # mounts a sibling filter-returning fn under a path prefix. Collect
        # those `{fn => prefix}` edges (and the fns that bear routes) so the
        # mounted fn's own routes pick up the prefix instead of emitting at
        # the root, and the prefix-only stub isn't emitted as a bare route.
        mounts = collect_warp_mounts(root, source, test_regions)

        walk(root) do |node|
          next if RustEngine.inside_test_region?(node, test_regions)
          # Two route-bearing positions: a `let route = warp::path(...)`
          # binding, and a filter-returning helper
          # `fn list() -> impl Filter { warp::path!(...).and(...) }`
          # whose tail expression IS the route (todos-style apps).
          value =
            case Noir::TreeSitter.node_type(node)
            when "let_declaration"
              Noir::TreeSitter.field(node, "value")
            when "function_item"
              function_tail_expression(node)
            end
          next unless value
          let_prefixes = nil.as(Array(String)?)
          if !mounts[:prefix_lets].empty? && (let_name = let_binding_name(node, source))
            key = let_key(node, let_name, mounts[:fn_ranges])
            # `let api = warp::path("api")…` used as `api.and(list)` is a
            # prefix, not a route.
            next if mounts[:prefix_lets].includes?(key)
            let_prefixes = mounts[:let_prefix][key]?
          end
          next unless warp_chain?(value, source)
          byte = LibTreeSitter.ts_node_start_byte(value).to_i
          next unless seen.add?(byte)
          next if mounts[:shared_paths].includes?(byte)

          # `a.or(b)` is two routes, not one: build each alternative on
          # its own so their path segments and verbs don't merge.
          or_alternatives(value, source, mounts[:route_fns]) do |branch, suffix, lead|
            next unless warp_chain?(branch, source)
            # The calls chained after the `.or` apply to every alternative:
            # `a.or(b).unify().and(warp::post())`.
            parts = lead.then(branch_filter_parts(branch, source, mounts[:route_fns])).then(suffix)

            if parts.method
              if shared = mounts[:method_paths][LibTreeSitter.ts_node_start_byte(branch).to_i]?
                parts = shared.then(parts)
              end
            end

            # `warp::path("api").and(backend(config))` is a mount, not a
            # leaf — its real routes live in the mounted fns (emitted with
            # the composed prefix). Skip it so we don't surface a phantom
            # `/api`.
            next if parts.mount?

            endpoint = build_endpoint(parts, path, Noir::TreeSitter.node_start_row(branch) + 1)
            next unless endpoint

            if include_callee
              handler_name = suffix.handler || find_handler_name(branch, source)
              if handler_name
                if handler_fn = function_for_handler(function_index, handler_name)
                  attach_handler_callees(handler_fn, source, path, endpoint)
                else
                  attach_external_handler_callees(handler_name, path, endpoint)
                end
              end
            end

            prefixes = enclosing_mount_prefixes(branch, mounts[:mount_prefix], mounts[:fn_ranges])
            if lp = let_prefixes
              prefixes = prefixes.empty? ? lp : prefixes.flat_map { |fp| lp.map { |l| filter_chain_join(fp, l) } }
            end
            if prefixes.empty?
              endpoints << endpoint
            else
              base_url = endpoint.url
              prefixes.each do |pfx|
                ep = endpoint
                ep.url = filter_chain_join(pfx, base_url)
                endpoints << ep
              end
            end
          end
        end
      end

      endpoints
    end

    # A warp app composes a parent prefix onto a helper filter via
    # `warp::path("api").and(backend(config))`: the receiver carries the
    # `/api` prefix, the `.and(...)` argument is a call to a local
    # route-bearing fn (`backend`). Build `{fn => [prefix]}` (mount_prefix)
    # plus the set of route-bearing fns and every fn's byte range so the
    # emit pass can prepend the prefix to the mounted fn's own routes.
    private def collect_warp_mounts(root : LibTreeSitter::TSNode,
                                    source : String,
                                    test_regions : Array(Tuple(Int32, Int32)))
      fn_ranges = [] of Tuple(String, Int32, Int32)
      route_fns = Set(String).new
      fn_calls = Hash(String, Set(String)).new

      walk(root) do |node|
        next unless Noir::TreeSitter.node_type(node) == "function_item"
        next if RustEngine.inside_test_region?(node, test_regions)
        name_node = Noir::TreeSitter.field(node, "name")
        next unless name_node
        name = Noir::TreeSitter.node_text(name_node, source)
        s = LibTreeSitter.ts_node_start_byte(node).to_i
        e = LibTreeSitter.ts_node_end_byte(node).to_i
        fn_ranges << {name, s, e}
        body = Noir::TreeSitter.field(node, "body")
        # "route-bearing" = the fn body defines a *named* path segment
        # (`warp::path("x")` / `warp::path!(..)`). A bare value-extractor
        # helper (`warp::header(..)`, `warp::path::param()`, `with_db(..)`)
        # carries no segment and must NOT be mistaken for a mountable
        # sub-router — otherwise `.and(extractor())` would suppress a real
        # leaf. `warp::path::param`/`::end` don't match `warp::path(`.
        if body
          btext = Noir::TreeSitter.node_text(body, source)
          route_fns << name if btext.matches?(ROUTE_FN_EVIDENCE_RE)
          calls = (fn_calls[name] ||= Set(String).new)
          walk(body) do |c|
            next unless Noir::TreeSitter.node_type(c) == "call_expression"
            next if RustEngine.inside_test_region?(c, test_regions)
            f = Noir::TreeSitter.field(c, "function")
            calls << Noir::TreeSitter.node_text(f, source) if f && Noir::TreeSitter.node_type(f) == "identifier"
          end
        end
      end
      # A fn that only composes route fns (`todos_list().or(todos_create())`)
      # is route-bearing too.
      loop do
        grown = fn_calls.select { |name, calls| !route_fns.includes?(name) && calls.any? { |c| route_fns.includes?(c) } }.keys
        break if grown.empty?
        route_fns.concat(grown)
      end

      # `{mounted fn => [{mounting fn, local prefix}]}`; a route fn called
      # by a route fn without a prefix inherits the caller's prefixes.
      edges = Hash(String, Array(Tuple(String, String))).new

      walk(root) do |node|
        next unless Noir::TreeSitter.node_type(node) == "call_expression"
        next if RustEngine.inside_test_region?(node, test_regions)
        next unless warp_field_name(node, source) == "and"
        arg_fn = warp_mount_arg_fn(node, source)
        next unless arg_fn && route_fns.includes?(arg_fn)
        recv = warp_receiver(node)
        next unless recv
        prefix = extract_prefix_path(recv, source)
        next if prefix.empty?
        (edges[arg_fn] ||= [] of Tuple(String, String)) << {enclosing_fn_name(node, fn_ranges), prefix}
      end
      fn_calls.each do |caller, calls|
        next unless route_fns.includes?(caller)
        calls.each do |callee|
          next if callee == caller || !route_fns.includes?(callee)
          next if edges[callee]?.try &.any? { |from, _| from == caller }
          (edges[callee] ||= [] of Tuple(String, String)) << {caller, ""}
        end
      end
      mount_prefix = Hash(String, Array(String)).new
      memo = Hash(String, Array(String)).new
      edges.each_key do |name|
        prefixes = composed_mount_prefixes(name, edges, memo, Set(String).new)
        mount_prefix[name] = prefixes unless prefixes.empty?
      end

      # Let-bound prefix filters: `let api = warp::path("api"); … api.and(
      # list.or(create))` mounts the route lets `list`/`create` (directly or
      # through a plain `let todos = list.or(create)`) under `/api`. Let
      # names are scoped to their enclosing fn.
      lets = {} of String => LibTreeSitter::TSNode
      walk(root) do |node|
        next if RustEngine.inside_test_region?(node, test_regions)
        next unless name = let_binding_name(node, source)
        next unless value = Noir::TreeSitter.field(node, "value")
        key = let_key(node, name, fn_ranges)
        lets[key] = value unless lets.has_key?(key)
      end
      let_prefix = Hash(String, Array(String)).new
      prefix_lets = Set(String).new
      shared_paths = Set(Int32).new
      method_paths = {} of Int32 => FilterParts
      bindings = Noir::RustBindings.new(source, test_regions)
      unless lets.empty?
        walk(root) do |node|
          next unless Noir::TreeSitter.node_type(node) == "call_expression"
          next if RustEngine.inside_test_region?(node, test_regions)
          next unless warp_field_name(node, source) == "and"
          recv = warp_receiver(node)
          next unless recv
          # `api.and(..)` with a prefix let `api`, or the prefix written
          # inline (`warp::path("api").and(..)`), making the let holding the
          # whole chain the prefix-only binding.
          if Noir::TreeSitter.node_type(recv) == "identifier"
            # A path filter can be reused for several methods. Resolve at
            # the use site so nested blocks and shadowing stay independent.
            if shared = shared_method_path(node, recv, source, bindings)
              origin, parts = shared
              shared_paths << LibTreeSitter.ts_node_start_byte(origin).to_i
              method_paths[LibTreeSitter.ts_node_start_byte(recv).to_i] = parts
              next
            end
            recv_key = let_key(node, Noir::TreeSitter.node_text(recv, source), fn_ranges)
            next unless recv_value = lets[recv_key]?
          else
            recv_value = recv
            recv_key = enclosing_let_key(node, source, fn_ranges)
          end
          # An explicit method can combine the same filters at the root
          # and below a path, e.g. get().and(api.or(list)).
          root_method = call_function_text(recv_value, source) == "warp::get"
          prefix = root_method ? "" : extract_prefix_path(recv_value, source)
          next if !root_method && prefix.empty?
          args = Noir::TreeSitter.field(node, "arguments")
          next unless args
          targets = Set(String).new
          if root_method
            # Only immediate alternatives are root registrations. In
            # get().and(prefix.and(list)) the list still has its prefix.
            pending = [Noir::TreeSitter.first_named_arg(args)].compact
            while arg = pending.pop?
              if Noir::TreeSitter.node_type(arg) == "identifier"
                targets << let_key(node, Noir::TreeSitter.node_text(arg, source), fn_ranges)
              elsif warp_field_name(arg, source) == "or"
                warp_receiver(arg).try { |left| pending << left }
                Noir::TreeSitter.field(arg, "arguments").try do |arguments|
                  Noir::TreeSitter.first_named_arg(arguments).try { |right| pending << right }
                end
              end
            end
          else
            collect_route_lets(args, source, node, lets, fn_ranges, targets, Set(String).new)
          end
          next if targets.empty?
          prefix_lets << recv_key if recv_key && !root_method
          targets.each do |target|
            bucket = (let_prefix[target] ||= [] of String)
            bucket << prefix unless bucket.includes?(prefix)
          end
        end
      end

      {route_fns: route_fns, mount_prefix: mount_prefix, fn_ranges: fn_ranges,
       let_prefix: let_prefix, prefix_lets: prefix_lets, shared_paths: shared_paths, method_paths: method_paths}
    end

    private def warp_method?(node : LibTreeSitter::TSNode, source : String) : Bool
      verb = call_function_text(node, source)
      !!(verb && verb.starts_with?("warp::") && HTTP_VERBS.includes?(verb.lchop("warp::")))
    end

    # `let path = warp::path!("items" / u64); path.and(warp::post())`.
    # Only bare paths are reusable here. An already decorated filter can
    # have its own handler, predicate or alternatives.
    private def shared_method_path(call : LibTreeSitter::TSNode, receiver : LibTreeSitter::TSNode,
                                   source : String, bindings : Noir::RustBindings)
      args = Noir::TreeSitter.field(call, "arguments")
      arg = args.try { |a| Noir::TreeSitter.first_named_arg(a) }
      return unless arg && Noir::TreeSitter.node_type(arg) == "call_expression"
      return unless warp_method?(arg, source)
      value = bindings.resolve(receiver)
      case Noir::TreeSitter.node_type(value)
      when "macro_invocation"
        return unless path_macro?(value, source)
      when "call_expression"
        return unless call_function_text(value, source) == "warp::path"
      else
        return
      end
      parts = collect_filter_parts([value], source, false, nil)
      {value, parts} unless parts.path_parts.empty?
    end

    private def composed_mount_prefixes(name : String, edges : Hash(String, Array(Tuple(String, String))),
                                        memo : Hash(String, Array(String)), visiting : Set(String)) : Array(String)
      if cached = memo[name]?
        return cached
      end
      return [] of String unless visiting.add?(name)
      result = [] of String
      edges[name]?.try &.each do |from, prefix|
        outer = composed_mount_prefixes(from, edges, memo, visiting)
        if outer.empty?
          result << prefix unless prefix.empty?
        else
          outer.each { |o| result << filter_chain_join(o, prefix) }
        end
      end
      visiting.delete(name)
      memo[name] = result.uniq
    end

    # Name of the smallest fn enclosing `node` ("" at the top level).
    private def enclosing_fn_name(node : LibTreeSitter::TSNode, fn_ranges : Array(Tuple(String, Int32, Int32))) : String
      b = LibTreeSitter.ts_node_start_byte(node).to_i
      best = ""
      best_size = Int32::MAX
      fn_ranges.each do |name, s, e|
        next unless b >= s && b < e && e - s < best_size
        best = name
        best_size = e - s
      end
      best
    end

    # `let_key` of the `let` whose value is the chain `node` sits on, unless
    # an `.or` above it adds alternatives that are not under the prefix.
    private def enclosing_let_key(node : LibTreeSitter::TSNode, source : String,
                                  fn_ranges : Array(Tuple(String, Int32, Int32))) : String?
      current = node
      while current = Noir::TreeSitter.parent(current)
        case Noir::TreeSitter.node_type(current)
        when "let_declaration"
          name = let_binding_name(current, source) || return
          return let_key(current, name, fn_ranges)
        when "field_expression"
          next
        when "call_expression"
          return if warp_field_name(current, source) == "or"
        else
          return
        end
      end
      nil
    end

    # Route-bearing lets (`warp::path(..)` / `path!`) named in `node`,
    # following plain composition lets (`let todos = list.or(create)`).
    private def collect_route_lets(node : LibTreeSitter::TSNode,
                                   source : String,
                                   site : LibTreeSitter::TSNode,
                                   lets : Hash(String, LibTreeSitter::TSNode),
                                   fn_ranges : Array(Tuple(String, Int32, Int32)),
                                   targets : Set(String),
                                   visited : Set(String))
      walk(node) do |child|
        next unless Noir::TreeSitter.node_type(child) == "identifier"
        # The `delete` of `warp::delete()` is a path segment, not a let.
        next if Noir::TreeSitter.parent(child).try { |p| Noir::TreeSitter.node_type(p) == "scoped_identifier" }
        key = let_key(site, Noir::TreeSitter.node_text(child, source), fn_ranges)
        next unless (value = lets[key]?) && visited.add?(key)
        if Noir::TreeSitter.node_text(value, source).matches?(ROUTE_FN_EVIDENCE_RE)
          targets << key
        else
          collect_route_lets(value, source, site, lets, fn_ranges, targets, visited)
        end
      end
    end

    # `let NAME = …` → `NAME` (plain identifier patterns only).
    private def let_binding_name(node : LibTreeSitter::TSNode, source : String) : String?
      return unless Noir::TreeSitter.node_type(node) == "let_declaration"
      pattern = Noir::TreeSitter.field(node, "pattern")
      return unless pattern && Noir::TreeSitter.node_type(pattern) == "identifier"
      Noir::TreeSitter.node_text(pattern, source)
    end

    # A let name qualified by the start byte of the smallest fn enclosing
    # `node`, so same-named lets in different fns don't collide.
    private def let_key(node : LibTreeSitter::TSNode, name : String, fn_ranges : Array(Tuple(String, Int32, Int32))) : String
      b = LibTreeSitter.ts_node_start_byte(node).to_i
      best = -1
      best_size = Int32::MAX
      fn_ranges.each do |_, s, e|
        next unless b >= s && b < e && e - s < best_size
        best = s
        best_size = e - s
      end
      "#{best}:#{name}"
    end

    # What a run of filter nodes contributes to an endpoint, in chain
    # order. `.or` alternatives share the calls chained after them, so
    # those are collected once per split and combined with each
    # alternative instead of being re-walked per alternative (quadratic on
    # a long `.or(..).unify().and(..)` chain).
    private class FilterParts
      getter method : String?
      getter path_parts : Array(String)
      # query/json/form and `path!` params, first occurrence kept.
      getter params : Array(Param)
      # header/cookie params, listed after `params` (first occurrence kept).
      getter late_params : Array(Param)
      getter param_count : Int32
      getter? path_end : Bool
      # Combines a local route-bearing fn (`.and(backend())`): a mount.
      getter? mount : Bool
      # Outermost `.map` / `.and_then` / `.then` handler.
      getter handler : String?

      EMPTY = new

      def initialize(@method : String? = nil,
                     @path_parts = [] of String,
                     @params = [] of Param,
                     @late_params = [] of Param,
                     @param_count = 0,
                     @path_end = false,
                     @mount = false,
                     @handler : String? = nil)
      end

      def empty? : Bool
        @method.nil? && @path_parts.empty? && @params.empty? && @late_params.empty? &&
          @param_count == 0 && !@path_end && !@mount && @handler.nil?
      end

      # `self` followed by `outer`, the calls chained after it.
      def then(outer : FilterParts) : FilterParts
        return self if outer.empty?
        return outer if empty?
        FilterParts.new(outer.method || @method,
          @path_parts + outer.path_parts,
          FilterParts.merge(@params, outer.params),
          FilterParts.merge(@late_params, outer.late_params),
          @param_count + outer.param_count,
          @path_end || outer.path_end?,
          @mount || outer.mount?,
          outer.handler || @handler)
      end

      def self.merge(a : Array(Param), b : Array(Param)) : Array(Param)
        return a if b.empty?
        return b if a.empty?
        seen = a.to_set { |param| {param.name, param.param_type} }
        merged = a.dup
        b.each { |param| merged << param if seen.add?({param.name, param.param_type}) }
        merged
      end
    end

    # Split a filter chain on the `.or(..)` calls along its receiver spine
    # and yield each alternative with the parts of the calls chained after
    # its `.or`, which apply to every alternative:
    # `a.or(b).unify().and(warp::post())` yields `a` and `b`, each with the
    # `unify`/`and(post)` parts. An `.or` nested inside an argument
    # (`.and(get().or(head()))`) is not on the spine and stays part of its
    # branch. A chain without `.or` is yielded as-is with empty parts.
    #
    # `prefix.and(a.or(b))` with path-bearing alternatives yields `a` and
    # `b` with `prefix`'s parts as the third value, the parts that come
    # before each alternative.
    private def or_alternatives(value : LibTreeSitter::TSNode, source : String, route_fns : Set(String), &)
      # Stack, left alternative pushed last so it pops first.
      pending = [{value, FilterParts::EMPTY, FilterParts::EMPTY}]
      while item = pending.pop?
        node, suffix, lead = item
        above = [] of LibTreeSitter::TSNode # calls above the topmost `.or`, outermost first
        split = nil
        and_or = nil
        cur = node
        while Noir::TreeSitter.node_type(cur) == "call_expression" && (recv = warp_receiver(cur))
          field = warp_field_name(cur, source)
          if field == "or"
            args = Noir::TreeSitter.field(cur, "arguments")
            split = {recv, args ? Noir::TreeSitter.first_named_arg(args) : nil}
            break
          end
          if field == "and" && (arg = Noir::TreeSitter.field(cur, "arguments").try { |a| Noir::TreeSitter.first_named_arg(a) }) &&
             Noir::TreeSitter.node_type(arg) == "call_expression" && warp_field_name(arg, source) == "or" &&
             Noir::TreeSitter.node_text(arg, source).matches?(ROUTE_FN_EVIDENCE_RE)
            and_or = {recv, arg}
            break
          end
          above << cur
          cur = recv
        end

        if split || and_or
          inner = above.empty? ? suffix : call_filter_parts(above, source, route_fns).then(suffix)
          if split
            left, alt = split
            # Each side may itself be an `x.or(y)` chain.
            pending << {alt, inner, lead} if alt
            pending << {left, inner, lead}
          elsif and_or
            recv, alternatives = and_or
            pending << {alternatives, inner, lead.then(branch_filter_parts(recv, source, route_fns))}
          end
        else
          yield node, suffix, lead
        end
      end
    end

    # Parts of an alternative's own subtree. Its handler is looked up only
    # when callees are wanted (`find_handler_name`).
    private def branch_filter_parts(branch : LibTreeSitter::TSNode, source : String, route_fns : Set(String)) : FilterParts
      collect_filter_parts([branch], source, contains_mount_call?(branch, source, route_fns), nil)
    end

    # Parts of the chained calls `calls` (outermost first) themselves: their
    # arguments, plus their own field name for mounts and handlers.
    private def call_filter_parts(calls : Array(LibTreeSitter::TSNode), source : String, route_fns : Set(String)) : FilterParts
      args = [] of LibTreeSitter::TSNode
      calls.reverse_each do |call|
        if call_args = Noir::TreeSitter.field(call, "arguments")
          args << call_args
        end
      end
      mount = calls.any? { |call| mount_call?(call, source, route_fns) } ||
              args.any? { |call_args| contains_mount_call?(call_args, source, route_fns) }
      handler = nil.as(String?)
      calls.each do |call|
        break if handler = handler_in_call(call, source)
      end
      collect_filter_parts(args, source, mount, handler)
    end

    private def contains_mount_call?(node : LibTreeSitter::TSNode, source : String, route_fns : Set(String)) : Bool
      found = false
      walk(node) do |child|
        next if found
        next unless Noir::TreeSitter.node_type(child) == "call_expression"
        found = mount_call?(child, source, route_fns)
      end
      found
    end

    private def mount_call?(call : LibTreeSitter::TSNode, source : String, route_fns : Set(String)) : Bool
      name = warp_field_name(call, source)
      return false unless name == "and" || name == "or"
      arg_fn = warp_mount_arg_fn(call, source)
      !arg_fn.nil? && route_fns.includes?(arg_fn)
    end

    # The mount prefix(es) for the smallest enclosing fn of `value`, if that
    # fn is mounted under a parent path elsewhere; `[]` otherwise.
    private def enclosing_mount_prefixes(value : LibTreeSitter::TSNode,
                                         mount_prefix : Hash(String, Array(String)),
                                         fn_ranges : Array(Tuple(String, Int32, Int32))) : Array(String)
      return [] of String if mount_prefix.empty?
      vb = LibTreeSitter.ts_node_start_byte(value).to_i
      best : String? = nil
      best_size = Int32::MAX
      fn_ranges.each do |name, s, e|
        next unless mount_prefix.has_key?(name)
        next unless vb >= s && vb < e
        size = e - s
        if size < best_size
          best_size = size
          best = name
        end
      end
      best ? mount_prefix[best] : [] of String
    end

    private def warp_field_name(call : LibTreeSitter::TSNode, source : String) : String?
      fn = Noir::TreeSitter.field(call, "function")
      return unless fn && Noir::TreeSitter.node_type(fn) == "field_expression"
      field = Noir::TreeSitter.field(fn, "field")
      field ? Noir::TreeSitter.node_text(field, source) : nil
    end

    private def warp_receiver(call : LibTreeSitter::TSNode) : LibTreeSitter::TSNode?
      fn = Noir::TreeSitter.field(call, "function")
      return unless fn && Noir::TreeSitter.node_type(fn) == "field_expression"
      Noir::TreeSitter.field(fn, "value")
    end

    # First positional argument of a `.and(...)` call when it is a plain
    # local fn call (`backend(config)`), returning the fn name. Scoped
    # filters (`warp::ws()`) and method calls (`state.clone()`) are not
    # local fns and return `nil`.
    private def warp_mount_arg_fn(call : LibTreeSitter::TSNode, source : String) : String?
      args = Noir::TreeSitter.field(call, "arguments")
      return unless args
      result : String? = nil
      Noir::TreeSitter.each_named_arg(args) do |arg|
        next if result
        next unless Noir::TreeSitter.node_type(arg) == "call_expression"
        f = Noir::TreeSitter.field(arg, "function")
        if f && Noir::TreeSitter.node_type(f) == "identifier"
          result = Noir::TreeSitter.node_text(f, source)
        end
      end
      result
    end

    # Collect the leading path segments of a filter chain (a `.and(fn())`
    # receiver) into a `/a/b` prefix. Only `warp::path(..)` / `path!(..)`
    # contribute; verbs and value extractors are ignored.
    private def extract_prefix_path(node : LibTreeSitter::TSNode, source : String) : String
      parts = [] of String
      discard = [] of Param
      walk(node) do |n|
        case Noir::TreeSitter.node_type(n)
        when "macro_invocation"
          parse_path_macro(n, source, parts, discard) if path_macro?(n, source)
        when "call_expression"
          if call_function_text(n, source) == "warp::path"
            text = first_string_arg(Noir::TreeSitter.field(n, "arguments"), source)
            parts << text if text
          end
        end
      end
      parts.empty? ? "" : "/" + parts.join("/")
    end

    private def filter_chain_join(prefix : String, route : String) : String
      return route if prefix.empty?
      return prefix if route.empty? || route == "/"
      "#{prefix.rstrip('/')}/#{route.lstrip('/')}"
    end

    private def warp_chain?(value : LibTreeSitter::TSNode, source : String) : Bool
      found = false
      walk(value) do |node|
        next if found
        if Noir::TreeSitter.node_type(node) == "scoped_identifier"
          text = Noir::TreeSitter.node_text(node, source)
          found = true if text.starts_with?("warp::")
        end
      end
      found
    end

    # Walk the filter's subtrees (in chain order) once, gathering what they
    # contribute to an endpoint: method, ordered path parts, params.
    private def collect_filter_parts(parts : Array(LibTreeSitter::TSNode),
                                     source : String,
                                     mount : Bool,
                                     handler : String?) : FilterParts
      method = nil.as(String?)
      path_parts = [] of String
      params = [] of Param
      late_params = [] of Param
      param_count = 0
      has_path_end = false

      parts.each do |value|
        walk(value) do |node|
          case Noir::TreeSitter.node_type(node)
          when "macro_invocation"
            # `warp::path!("todos" / u64 / "items")` — the idiomatic
            # multi-segment form. tree-sitter leaves the args as a flat
            # `token_tree`; string literals are path segments and type
            # tokens (`u64`, `String`, `Uuid`, …) are path params.
            if path_macro?(node, source)
              seg_count = parse_path_macro(node, source, path_parts, params)
              has_path_end = true if seg_count > 0
            end
          when "call_expression"
            fn_text = call_function_text(node, source)
            case fn_text || call_function_text_from_generic_call(node, source)
            when "warp::header"
              name = first_string_arg(Noir::TreeSitter.field(node, "arguments"), source)
              late_params << Param.new(name, "", "header") if name && !late_params.any? { |p| p.name == name && p.param_type == "header" }
            when "warp::cookie"
              name = first_string_arg(Noir::TreeSitter.field(node, "arguments"), source)
              late_params << Param.new(name, "", "cookie") if name && !late_params.any? { |p| p.name == name && p.param_type == "cookie" }
            end
            case fn_text
            when "warp::get"     then method = "GET"
            when "warp::post"    then method = "POST"
            when "warp::put"     then method = "PUT"
            when "warp::delete"  then method = "DELETE"
            when "warp::patch"   then method = "PATCH"
            when "warp::head"    then method = "HEAD"
            when "warp::options" then method = "OPTIONS"
            when "warp::path"
              text = first_string_arg(Noir::TreeSitter.field(node, "arguments"), source)
              path_parts << text if text
            when "warp::path::end"
              has_path_end = true
            when "warp::body::json"
              # Untyped `warp::body::json()`: the type comes from the closure.
              params << Param.new("body", "", "json") unless params.any? { |p| p.name == "body" && p.param_type == "json" }
            when "warp::body::form"
              params << Param.new("body", "", "form") unless params.any? { |p| p.name == "body" && p.param_type == "form" }
            end
          when "generic_function"
            fn_text = call_function_text_from_generic(node, source)
            next unless fn_text

            if fn_text == "warp::query"
              type_name = first_type_argument(node, source) || "query"
              params << Param.new(type_name, "", "query") unless params.any? { |p| p.name == type_name && p.param_type == "query" }
            elsif fn_text == "warp::body::json"
              type_name = first_type_argument(node, source) || "body"
              params << Param.new(type_name, "", "json") unless params.any? { |p| p.name == type_name && p.param_type == "json" }
            elsif fn_text == "warp::body::form"
              type_name = first_type_argument(node, source) || "body"
              params << Param.new(type_name, "", "form") unless params.any? { |p| p.name == type_name && p.param_type == "form" }
            end
          when "scoped_identifier"
            text = Noir::TreeSitter.node_text(node, source)
            if text == "warp::path::param"
              param_count += 1
            end
          end
        end
      end

      FilterParts.new(method, path_parts, params, late_params, param_count, has_path_end, mount, handler)
    end

    private def build_endpoint(parts : FilterParts, file_path : String, row : Int32) : Endpoint?
      path_parts = parts.path_parts.dup
      params = parts.params + parts.late_params
      param_count = parts.param_count
      param_count.times do |i|
        name = param_count > 1 ? "param#{i + 1}" : "param"
        path_parts << ":#{name}"
        params << Param.new(name, "", "path")
      end

      return if path_parts.empty? && !parts.path_end?

      route = path_parts.empty? ? "/" : "/" + path_parts.join("/")
      details = Details.new(PathInfo.new(file_path, row))
      Endpoint.new(route, parts.method || "GET", params, details)
    end

    # The trailing (no-semicolon) expression of a function body block —
    # the value the function returns. Returns `nil` when the function
    # ends in a statement (so we don't treat `warp::serve(...).run()` and
    # other side-effecting tails as routes; the empty-path guard in
    # build_endpoint also filters those, but this keeps the walk tight).
    private def function_tail_expression(function : LibTreeSitter::TSNode) : LibTreeSitter::TSNode?
      body = Noir::TreeSitter.field(function, "body")
      return unless body && Noir::TreeSitter.node_type(body) == "block"
      tail = nil.as(LibTreeSitter::TSNode?)
      Noir::TreeSitter.each_named_child(body) do |child|
        case Noir::TreeSitter.node_type(child)
        when "line_comment", "block_comment"
          # skip
        else
          tail = child
        end
      end
      return unless tail
      case Noir::TreeSitter.node_type(tail)
      when "expression_statement", "let_declaration", "empty_statement"
        nil
      else
        tail
      end
    end

    # True when `node` is a `warp::path!(...)` / `path!(...)` macro.
    private def path_macro?(node : LibTreeSitter::TSNode, source : String) : Bool
      macro_node = Noir::TreeSitter.field(node, "macro")
      return false unless macro_node
      name = Noir::TreeSitter.node_text(macro_node, source).split("::").last
      name == "path"
    end

    # Parse a `path!("a" / u64 / "b")` token tree, appending each string
    # literal as a path segment and each type token as a `:param`
    # placeholder. Returns the number of components appended. Param
    # names follow the warp convention: a lone param is `param`, several
    # become `param1`, `param2`, … .
    private def parse_path_macro(node : LibTreeSitter::TSNode,
                                 source : String,
                                 path_parts : Array(String),
                                 params : Array(Param)) : Int32
      tt = nil.as(LibTreeSitter::TSNode?)
      Noir::TreeSitter.each_named_child(node) do |child|
        tt = child if Noir::TreeSitter.node_type(child) == "token_tree"
      end
      return 0 unless token_tree = tt

      type_total = 0
      Noir::TreeSitter.each_named_child(token_tree) do |child|
        case Noir::TreeSitter.node_type(child)
        when "primitive_type", "type_identifier", "scoped_type_identifier", "generic_type", "identifier"
          type_total += 1
        end
      end

      count = 0
      type_idx = 0
      Noir::TreeSitter.each_named_child(token_tree) do |child|
        case Noir::TreeSitter.node_type(child)
        when "string_literal", "raw_string_literal"
          seg = string_content(child, source)
          if seg && !seg.empty?
            path_parts << seg
            count += 1
          end
        when "primitive_type", "type_identifier", "scoped_type_identifier", "generic_type", "identifier"
          # `warp::path!("socket" / String)` — inside a macro `token_tree`
          # the grammar has no type context, so a non-primitive type like
          # `String` / `Uuid` / a custom id type parses as a bare
          # `identifier` rather than `type_identifier`. warp's `path!`
          # only accepts string-literal segments and type params, so any
          # top-level identifier here is a path param (`/{param}`).
          type_idx += 1
          name = type_total > 1 ? "param#{type_idx}" : "param"
          path_parts << ":#{name}"
          params << Param.new(name, "", "path") unless params.any? { |p| p.name == name && p.param_type == "path" }
          count += 1
        end
      end
      count
    end

    # `.map(handler)` / `.and_then(handler)` / `.then(handler)` — pull
    # the handler identifier (or trailing segment of a scoped path).
    private def find_handler_name(value : LibTreeSitter::TSNode, source : String) : String?
      found : String? = nil
      walk(value) do |node|
        next if found
        next unless Noir::TreeSitter.node_type(node) == "call_expression"
        found = handler_in_call(node, source)
      end
      found
    end

    private def handler_in_call(node : LibTreeSitter::TSNode, source : String) : String?
      fn_node = Noir::TreeSitter.field(node, "function")
      return unless fn_node && Noir::TreeSitter.node_type(fn_node) == "field_expression"
      field = Noir::TreeSitter.field(fn_node, "field")
      return unless field
      method = Noir::TreeSitter.node_text(field, source)
      return unless method == "map" || method == "and_then" || method == "then"

      args = Noir::TreeSitter.field(node, "arguments")
      return unless args
      found : String? = nil
      Noir::TreeSitter.each_named_arg(args) do |arg|
        case Noir::TreeSitter.node_type(arg)
        when "identifier", "scoped_identifier"
          found = Noir::TreeSitter.node_text(arg, source)
        when "generic_function"
          # `handlers::generic_handler::<u32>` — peel the turbofish.
          if inner = Noir::TreeSitter.field(arg, "function")
            found = Noir::TreeSitter.node_text(inner, source)
          end
        end
        break if found
      end
      found
    end

    private def function_for_handler(index : Hash(String, LibTreeSitter::TSNode), handler_name : String) : LibTreeSitter::TSNode?
      ref = local_function_ref(handler_name)
      return index[ref]? if index.has_key?(ref)
      return if ref.includes?("::")

      index[ref]?
    end

    private def attach_external_handler_callees(handler_name : String,
                                                current_path : String,
                                                endpoint : Endpoint)
      parts = handler_name.split("::").reject(&.empty?)
      return if parts.size < 2

      function_name = parts.last
      module_parts = parts[0...-1]

      candidate_module_paths(current_path, module_parts).each do |candidate|
        candidate = walked_path?(candidate) || next

        if entries = cached_external_handler_callees(candidate, function_name)
          attach_rust_callees(endpoint, entries)
          return
        end
      end
    end

    private def cached_external_handler_callees(candidate : String,
                                                function_name : String) : Array(Noir::RustCalleeExtractor::Entry)?
      cache_key = "#{candidate}\0#{function_name}"

      @external_handler_callee_cache_mutex.synchronize do
        return @external_handler_callee_cache[cache_key]? if @external_handler_callee_cache.has_key?(cache_key)
        return if @external_handler_miss_cache.includes?(cache_key)

        entries = parse_external_handler_callees(candidate, function_name)
        if entries
          @external_handler_callee_cache[cache_key] = entries
        else
          @external_handler_miss_cache.add(cache_key)
        end
        entries
      end
    end

    private def parse_external_handler_callees(candidate : String,
                                               function_name : String) : Array(Noir::RustCalleeExtractor::Entry)?
      source = read_file_content(candidate)
      entries = nil.as(Array(Noir::RustCalleeExtractor::Entry)?)
      test_regions = RustEngine.collect_cfg_test_regions(source)

      Noir::TreeSitter.parse_rust(source) do |root|
        index = build_function_index(root, source, test_regions)
        if function = index[function_name]?
          body = Noir::TreeSitter.field(function, "body")
          entries = body ? Noir::RustCalleeExtractorTS.callees_in_body(body, source, candidate) : [] of Noir::RustCalleeExtractor::Entry
        end
      end

      entries
    end

    private def call_function_text(call : LibTreeSitter::TSNode, source : String) : String?
      fn_node = Noir::TreeSitter.field(call, "function")
      return unless fn_node
      case Noir::TreeSitter.node_type(fn_node)
      when "scoped_identifier"
        Noir::TreeSitter.node_text(fn_node, source)
      end
    end

    # `foo::<T>` — when a call_expression's function is a
    # `generic_function`, peel one level to find the underlying
    # scoped_identifier / identifier.
    private def call_function_text_from_generic_call(call : LibTreeSitter::TSNode, source : String) : String?
      fn_node = Noir::TreeSitter.field(call, "function")
      return unless fn_node && Noir::TreeSitter.node_type(fn_node) == "generic_function"
      call_function_text_from_generic(fn_node, source)
    end

    private def call_function_text_from_generic(generic : LibTreeSitter::TSNode, source : String) : String?
      inner = Noir::TreeSitter.field(generic, "function")
      return unless inner
      Noir::TreeSitter.node_text(inner, source)
    end

    # `warp::query::<SearchQuery>()` → "SearchQuery". Walks the
    # `type_arguments` field for the first type_identifier and returns
    # its text.
    private def first_type_argument(generic : LibTreeSitter::TSNode, source : String) : String?
      type_args = Noir::TreeSitter.field(generic, "type_arguments")
      return unless type_args
      result : String? = nil
      walk(type_args) do |child|
        next if result
        case Noir::TreeSitter.node_type(child)
        when "type_identifier", "primitive_type"
          result = Noir::TreeSitter.node_text(child, source)
        when "scoped_type_identifier"
          result = Noir::TreeSitter.node_text(child, source).split("::").last
        end
      end
      result
    end
  end
end
