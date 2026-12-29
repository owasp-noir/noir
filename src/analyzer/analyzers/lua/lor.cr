require "../../../miniparsers/lua_source_index"
require "../../../models/analyzer"
require "../../../miniparsers/lua_callee_extractor"

module Analyzer::Lua
  # lor (https://github.com/sumory/lor) is an Express-style web framework for
  # Lua on top of OpenResty. Routes are declared on the application or on a
  # router instance:
  #
  #   local app = lor()
  #   app:get("/", handler)                       -- direct app route
  #
  #   local userRouter = lor:Router()
  #   userRouter:get("/find/:id", handler)        -- router route
  #   app:use("/user", userRouter())              -- mount router under a prefix
  #
  # The mount prefix is what makes lor routes hard to read in isolation: a
  # route file declares `userRouter:get("/find/:id", …)` and a *different* file
  # (`router.lua`) mounts it with `app:use("/user", userRouter())`, so the real
  # URL is `/user/find/:id`. `userRouter` in the mounting file is bound to
  # `require("app.routes.user")`, so we resolve that require to the route file
  # and prefix every route the file declares. Prefixes compose transitively for
  # nested mounts.
  #
  # Path params use Express `:name` syntax, which already matches noir's URL
  # convention. Verbs come from lor's supported set (get/post/put/delete/patch/
  # head/options/trace and the catch-all `all`).
  class Lor < Analyzer
    analyzer_for "lua_lor"

    # `app:all(...)` matches every method; surface the common five (the same
    # fallback set the Lapis `app:match` analyzer uses).
    ALL_VERBS = %w[GET POST PUT DELETE PATCH]

    ROUTE_NAMES = %w[get post put delete patch head options trace all]
    # Only these names can contribute a route or an edge to the mount graph.
    # Test individual words so intervening Lua comments cannot hide a call.
    ROUTE_MARKER = Regex.new("\\b(?:#{ROUTE_NAMES.join('|')}|use)\\b")

    private record FileInfo,
      path : String,
      index : Noir::LuaSourceIndex?,
      requires : Hash(String, String),
      route_vars : Set(String),
      mounts : Array(Tuple(String, String, String)), # parent, prefix, child
      local_prefixes : Hash(String, String)

    def analyze
      include_callee = callees_needed?

      files = collect_files
      return @result if files.empty?

      infos = [] of FileInfo
      files.each { |path| isolating_file_errors(path) { infos << build_file_info(path) } }
      basename_index = build_basename_index(infos)

      file_prefixes = resolve_file_prefixes(infos, basename_index)

      infos.each do |info|
        isolating_file_errors(info.path) do
          emit_routes(info, include_callee, file_prefixes[info.path]? || "")
        end
      end

      @result
    end

    private def collect_files : Array(String)
      result = [] of String
      get_files_by_extensions([".lua", ".moon"]).each do |path|
        next if lor_test_path?(path)
        result << path
      end
      result
    end

    # Skip the lor framework's own test suite, which apps vendor under
    # `lib/lor`, `resty/thirdparty/lor`, etc. and which defines dozens of
    # phantom routes against inline test apps. lor uses the Busted `*_spec.lua`
    # convention AND a `*.test.lua` convention (e.g. `test/stack.test.lua`,
    # `test/path_pattern_2.test.lua`), both under `spec*/` or `test*/`
    # directories. Without this, Mio surfaced 20 phantom routes
    # (`/user/123/create`, `/test/foo/bar`, …) from its vendored
    # `resty/thirdparty/lor/test/*.test.lua` and only 1 real route.
    private def lor_test_path?(path : String) : Bool
      base = File.basename(path)
      return true if base.ends_with?("_spec.lua") || base.ends_with?("_spec.moon")
      return true if base.ends_with?(".test.lua") || base.ends_with?(".test.moon")
      expanded_path = Noir::PathScope.expand(path)

      base_paths.any? do |root|
        next false unless path_under_root?(expanded_path, root)

        expanded_root = Noir::PathScope.expand(root)
        expanded_root = expanded_root.rstrip('/') unless expanded_root == "/"
        tail = expanded_path[expanded_root.size..]?.try(&.lchop('/')) || ""
        tail.split('/').any? do |seg|
          seg == "spec" || seg.starts_with?("spec_") || seg == "test" || seg == "tests"
        end
      end
    end

    private def build_file_info(path : String) : FileInfo
      content = read_file_content(path)
      requires = {} of String => String
      vars = Set(String).new
      mounts = [] of Tuple(String, String, String)
      # Keep the basename even for a non-routing file. Removing it could
      # turn an ambiguous require into a spurious unique suffix match.
      unless content.matches?(ROUTE_MARKER)
        return FileInfo.new(path, nil, requires, vars, mounts, {} of String => String)
      end
      index = Noir::LuaSourceIndex.new(content)
      libraries = Set{"lor"}
      index.calls.each do |call|
        if var = call.assigned
          if !call.receiver && call.name == "require" && (literal = call.first)
            requires[var] = literal.text
            libraries << var if literal.text.in?("lor", "lor.index")
          elsif (!call.receiver && libraries.includes?(call.name)) ||
                (libraries.includes?(call.receiver) && call.name.in?("Router", "router"))
            vars << var
          end
        end
        next unless call.name == "use" && (receiver = call.receiver)
        vars << receiver
        next unless prefix = call.first
        if child = index.mask.match(/\G\s*,\s*([A-Za-z_]\w*)\s*\(/, prefix.finish)
          mounts << {receiver, prefix.text, child[1]} unless child[1] == "function"
        end
      end
      local_parents = {} of String => {String, String}
      mounts.each do |parent, prefix, child|
        next if requires.has_key?(child) || !vars.includes?(child) || child == parent
        local_parents[child] ||= {parent, prefix}
      end
      local_prefixes = resolve_prefixes(vars.to_a, local_parents)
      FileInfo.new(path, vars.empty? ? nil : index, requires, vars, mounts, local_prefixes)
    end

    private def build_basename_index(infos : Array(FileInfo)) : Hash(String, Array(String))
      index = Hash(String, Array(String)).new
      infos.each do |info|
        base = File.basename(info.path)
        (index[base] ||= [] of String) << info.path
      end
      index
    end

    # Resolve a `require("a.b.c")` module string to a scanned file. lor projects
    # set the package root somewhere above the app dir, so we match by path
    # suffix: `a.b.c` → `a/b/c.lua` (or `a/b/c/init.lua`). The most-specific
    # unique suffix match wins; ambiguous names resolve to nil (no prefix).
    private def resolve_module(mod : String, basename_index : Hash(String, Array(String))) : String?
      segments = mod.split('.')
      return if segments.empty?
      last = segments[-1]

      file_fragment = segments.join('/') + ".lua"
      if file = unique_suffix_match(basename_index["#{last}.lua"]?, file_fragment)
        return file
      end

      init_fragment = segments.join('/') + "/init.lua"
      unique_suffix_match(basename_index["init.lua"]?, init_fragment)
    end

    private def unique_suffix_match(candidates : Array(String)?, fragment : String) : String?
      return unless candidates
      match : String? = nil
      candidates.each do |path|
        next unless path == fragment || path.ends_with?("/#{fragment}")
        return if match
        match = path
      end
      match
    end

    # Cross-file mount edges, composed transitively. A route file `T` mounted
    # by `app:use("/p", reqVar())` in file `F` is served under
    # `prefix(F) + "/p"`. Files that nothing mounts default to the empty prefix
    # (root), which is also what a no-string-prefix mount —
    # `app:use(router()())` — naturally yields, so root routers stay at `/`.
    private def resolve_file_prefixes(infos : Array(FileInfo), basename_index : Hash(String, Array(String))) : Hash(String, String)
      parents = {} of String => {String, String}
      infos.each do |info|
        info.mounts.each do |parent, prefix, child|
          mod = info.requires[child]? || next
          dst = resolve_module(mod, basename_index) || next
          next if dst == info.path
          if local_prefix = info.local_prefixes[parent]?
            prefix = join_prefix(local_prefix, prefix)
          end
          parents[dst] ||= {info.path, prefix}
        end
      end
      resolve_prefixes(infos.map(&.path), parents)
    end

    # First mount wins. Walk from roots for both files and local routers,
    # so child-first declarations work and cycles never enter the queue.
    private def resolve_prefixes(nodes : Array(String), parent_by_dst : Hash(String, Tuple(String, String))) : Hash(String, String)
      return {} of String => String if parent_by_dst.empty?
      children = Hash(String, Array({String, String})).new { |hash, key| hash[key] = [] of {String, String} }
      parent_by_dst.each do |dst, (src, prefix)|
        children[src] << {dst, prefix}
      end

      prefixes = {} of String => String
      queue = nodes.reject { |node| parent_by_dst.has_key?(node) }
      cursor = 0
      while cursor < queue.size
        src = queue[cursor]
        cursor += 1
        next unless descendants = children[src]?
        descendants.each do |dst, prefix|
          prefixes[dst] = join_prefix(prefixes[src]? || "", prefix)
          queue << dst
        end
      end
      prefixes
    end

    private def emit_routes(info : FileInfo, include_callee : Bool, file_prefix : String)
      index = info.index || return

      index.calls.each do |call|
        var = call.receiver
        next unless var && info.route_vars.includes?(var)
        verb = call.name
        next unless ROUTE_NAMES.includes?(verb)
        literal = call.first || next
        next if literal.text.empty?
        methods = verb == "all" ? ALL_VERBS : [verb.upcase]
        prefix = info.local_prefixes[var]?.try { |local| join_prefix(file_prefix, local) } || file_prefix
        url = join_prefix(prefix, literal.text)
        callees = include_callee ? route_callees(info.path, index, call, literal.finish) : [] of Noir::LuaCalleeExtractor::Entry
        emit_endpoint(info.path, call.row, url, methods, callees, request_params(index, call, literal.finish))
      end
    end

    CALLBACK      = /\G\s*,\s*(function)\s*(\()\s*([A-Za-z_]\w*)\s*[,)]/
    REQUEST_FIELD = /(?<![\w:])([A-Za-z_]\w*)(?=\s*[.\[])/

    # lor decodes both forms and JSON into req.body. The field read alone
    # establishes the input location but does not tell us the media type.
    private def request_params(index : Noir::LuaSourceIndex, call : Noir::LuaSourceIndex::Call, after_url : Int32) : Array(Param)
      params = [] of Param
      finish = call.close || return params
      mask = index.mask
      callback = mask.match(CALLBACK, after_url) || return params
      start = index.pairs[mask.begin(callback, 2)]? || return params
      code = Noir::LuaCalleeExtractor.callback_code(mask.chars, mask.begin(callback, 1), start + 1, finish) || return params
      # callback_code blanks nested functions without moving offsets.
      # Resolve string keys against the original file, never quoted examples.
      view = Noir::CharOffsets.new(code)
      request = callback[3]
      code.scan(REQUEST_FIELD) do |field|
        next unless field[1] == request
        pos = start + 1 + view.begin(field)
        next if index.member_at?(pos)
        container = index.field_at(pos + request.size) || next
        next unless container.text.in?("query", "body")
        key = index.field_at(container.finish) || next
        next if key.text.empty? || index.assignment_at?(key.finish)
        params << Param.new(key.text, "", container.text)
      end
      params.uniq { |p| {p.name, p.param_type} }
    end

    private def route_callees(path : String, index : Noir::LuaSourceIndex, call : Noir::LuaSourceIndex::Call,
                              after_url : Int32) : Array(Noir::LuaCalleeExtractor::Entry)
      search_limit, body_limit = call.limits(index.offsets.content, after_url)
      if body = Noir::LuaCalleeExtractor.extract_function_after(index.raw, after_url, search_limit, body_limit, index.offsets)
        body_text, start_line = body
        return Noir::LuaCalleeExtractor.callees_for_body(body_text, path, start_line)
      end

      [] of Noir::LuaCalleeExtractor::Entry
    end

    private def emit_endpoint(path : String, line : Int32,
                              url : String, methods : Array(String),
                              callees : Array(Noir::LuaCalleeExtractor::Entry), request_params : Array(Param))
      url = Noir::URLPath.normalize(url, rooted: false, collapse: true, trim: true, empty: "/")
      params = Noir::URLPath.params(url, Noir::URLPath::COLON_OR_STAR) + request_params
      details = Details.new(PathInfo.new(path, line))
      methods.each do |verb|
        endpoint_params = params.map { |p| Param.new(p.name, p.value, p.param_type) }
        endpoint = Endpoint.new(url, verb, endpoint_params, details)
        Noir::LuaCalleeExtractor.attach_to(endpoint, callees) unless callees.empty?
        @result << endpoint
      end
    end

    # Concatenate a mount prefix and a route pattern. lor joins the two with a
    # `/`, so an empty pattern collapses to the bare prefix and a slash-prefixed
    # pattern appends cleanly; `normalize_url` collapses any `//` introduced.
    private def join_prefix(prefix : String, relative : String) : String
      combined = if relative.empty? || prefix.empty?
                   prefix + relative
                 else
                   prefix + Noir::URLPath.normalize(relative)
                 end
      Noir::URLPath.normalize(combined)
    end
  end
end
