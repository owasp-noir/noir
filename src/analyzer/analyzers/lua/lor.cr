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

    private record FileInfo,
      path : String,
      content : String,
      index : Noir::LuaSourceIndex,
      requires : Hash(String, String),
      route_vars : Set(String),
      mounts : Array(Tuple(String, String)) # {prefix, mounted var} per `:use("/p", var(`

    def analyze
      include_callee = callees_needed?

      files = collect_files
      return @result if files.empty?

      infos = [] of FileInfo
      files.each { |path| isolating_file_errors(path) { infos << build_file_info(path) } }
      basename_index = build_basename_index(infos)

      file_prefixes = resolve_file_prefixes(infos, basename_index)
      local_mounts = resolve_local_mounts(infos, basename_index)

      infos.each do |info|
        isolating_file_errors(info.path) do
          emit_routes(info, include_callee, file_prefixes[info.path]? || "", local_mounts[info.path]? || {} of String => String)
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
      index = Noir::LuaSourceIndex.new(content)
      requires = {} of String => String
      vars = Set(String).new
      mounts = [] of Tuple(String, String)
      index.calls.each do |call|
        if var = call.assigned
          if call.name == "require" && (literal = call.first)
            requires[var] = literal.text
          elsif call.name == "lor" || (call.receiver == "lor" && call.name.in?("Router", "router"))
            vars << var
          end
        end
        next unless call.name == "use" && (receiver = call.receiver)
        vars << receiver
        next unless prefix = call.first
        if child = index.mask.match(/\G\s*,\s*([A-Za-z_]\w*)\s*\(/, prefix.finish)
          mounts << {prefix.text, child[1]} unless child[1] == "function"
        end
      end
      FileInfo.new(path, content, index, requires, vars, mounts)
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
      edges = [] of {String, String, String} # {src_file, prefix, dst_file}
      infos.each do |info|
        info.mounts.each do |prefix, mount_var|
          mod = info.requires[mount_var]?
          next unless mod
          dst = resolve_module(mod, basename_index)
          next unless dst
          next if dst == info.path # self-mount: handled as a local mount
          edges << {info.path, prefix, dst}
        end
      end

      # First mount wins, but a child's URL must wait for its parent's
      # prefix. Walk outward from unmounted files so scan order cannot
      # turn a nested mount into a root-level route.
      parent_by_dst = {} of String => {String, String}
      edges.each do |(src, prefix, dst)|
        parent_by_dst[dst] ||= {src, prefix}
      end
      children = Hash(String, Array({String, String})).new { |hash, key| hash[key] = [] of {String, String} }
      parent_by_dst.each do |dst, (src, prefix)|
        children[src] << {dst, prefix}
      end

      prefixes = {} of String => String
      queue = infos.compact_map { |info| info.path unless parent_by_dst.has_key?(info.path) }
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

    # In-file mounts: `app:use("/p", localRouter())` where `localRouter` is a
    # `lor:Router()` declared in the same file (not a require). Maps the local
    # router variable to its mount prefix so its routes are prefixed.
    private def resolve_local_mounts(infos : Array(FileInfo), basename_index : Hash(String, Array(String))) : Hash(String, Hash(String, String))
      result = {} of String => Hash(String, String)
      infos.each do |info|
        info.mounts.each do |prefix, mount_var|
          next if info.requires.has_key?(mount_var) # cross-file: handled above
          next unless info.route_vars.includes?(mount_var)
          map = result[info.path] ||= {} of String => String
          map[mount_var] = prefix unless map.has_key?(mount_var)
        end
      end
      result
    end

    private def emit_routes(info : FileInfo, include_callee : Bool, file_prefix : String, local_mounts : Hash(String, String))
      return if info.route_vars.empty?

      info.index.calls.each do |call|
        var = call.receiver
        next unless var && info.route_vars.includes?(var)
        verb = call.name
        next unless verb.in?("get", "post", "put", "delete", "patch", "head", "options", "trace", "all")
        literal = call.first || next
        next if literal.text.empty?
        methods = verb == "all" ? ALL_VERBS : [verb.upcase]
        prefix = local_mounts[var]? ? join_prefix(file_prefix, local_mounts[var]) : file_prefix
        url = join_prefix(prefix, literal.text)
        callees = include_callee ? route_callees(info.path, info.content, call, literal.finish) : [] of Noir::LuaCalleeExtractor::Entry
        emit_endpoint(info.path, info.content, call.start, url, methods, callees, request_params(info.index, call, literal.finish))
      end
    end

    CALLBACK      = /\G\s*,\s*(function)\s*(\()\s*([A-Za-z_]\w*)\s*[,)]/
    REQUEST_FIELD = /(?<![.\w:])([A-Za-z_]\w*)\s*\.\s*(query|body)\s*\.\s*([A-Za-z_]\w*)\b(?!\s*=(?!=))/

    # lor decodes both forms and JSON into req.body. The field read alone
    # establishes the input location but does not tell us the media type.
    private def request_params(index : Noir::LuaSourceIndex, call : Noir::LuaSourceIndex::Call, after_url : Int32) : Array(Param)
      params = [] of Param
      finish = call.close || return params
      mask = index.mask
      callback = mask.match(CALLBACK, after_url) || return params
      start = index.pairs[mask.begin(callback, 2)]? || return params
      code = Noir::LuaCalleeExtractor.callback_code(mask.chars, mask.begin(callback, 1), start + 1, finish) || return params
      code.scan(REQUEST_FIELD) do |field|
        next unless field[1] == callback[3]
        params << Param.new(field[3], "", field[2])
      end
      params.uniq { |p| {p.name, p.param_type} }
    end

    private def route_callees(path : String, content : String, call : Noir::LuaSourceIndex::Call,
                              after_url : Int32) : Array(Noir::LuaCalleeExtractor::Entry)
      search_limit, body_limit = call.limits(content, after_url)
      if body = Noir::LuaCalleeExtractor.extract_function_after(content, after_url, search_limit, body_limit)
        body_text, start_line = body
        return Noir::LuaCalleeExtractor.callees_for_body(body_text, path, start_line)
      end

      [] of Noir::LuaCalleeExtractor::Entry
    end

    private def emit_endpoint(path : String, content : String, offset : Int32,
                              url : String, methods : Array(String),
                              callees : Array(Noir::LuaCalleeExtractor::Entry), request_params : Array(Param))
      url = Noir::URLPath.normalize(url, rooted: false, collapse: true, trim: true, empty: "/")
      params = Noir::URLPath.params(url, Noir::URLPath::COLON_OR_STAR) + request_params
      line = line_number_for_index(content, offset)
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
