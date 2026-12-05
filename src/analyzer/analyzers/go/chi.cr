require "../../../models/analyzer"
require "../../engines/go_engine"
require "../../../miniparsers/go_callee_extractor"
require "../../../miniparsers/go_route_extractor_ts"
require "../../../miniparsers/go_named_handler"
require "../../../miniparsers/go_request_param_extractor"

module Analyzer::Go
  class Chi < GoEngine
    analyzer_for "go_chi"

    # Import path -> package directory, from the tree's go.mod files.
    @import_dirs = Hash(String, String).new
    # Per-file `{alias => import path}`, filled lazily for files that
    # mount a package-qualified router.
    @import_aliases_cache = Hash(String, Hash(String, String)).new
    # Per-directory string constants, shared with the Mount expansion.
    @package_string_values = Hash(String, Hash(String, String)).new
    # Project-wide exported string constants and wrappers, also used by
    # mounted packages that do not import chi in their own files.
    @external_string_seed = Hash(String, String).new
    # Where a named handler is looked up, shared with the Mount expansion.
    @named_scope : Noir::GoNamedHandler::Scope? = nil
    # Reads a stdlib handler's definition, shared with the Mount expansion.
    @resolver : Noir::GoRequestParamExtractor::Resolver? = nil
    # Per-directory `{route helper name => declaring file}`, see
    # `external_route_helper`.
    @router_helper_files = Hash(String, Hash(String, String)).new
    # `{file, registration offset}` of every route a Mount expansion read from such a helper,
    # or reached by following a mounted function's delegation.
    @external_route_sites = Set(Tuple(String, Int32)).new
    # The package files and contents `analyze` read, for struct field types.
    @package_files = Hash(String, Array(String)).new
    @file_contents = Hash(String, String).new
    @package_field_types = Hash(String, Hash(String, String?)).new
    @file_lines = Hash(String, Array(String)).new
    @mutex = Mutex.new

    # Go enforces per-file imports, so any file using chi's router
    # types must mention the package path. Filter on this marker
    # to avoid touching the bulk of files in projects whose
    # detection matched on a single dummy/fixture file (the chi
    # extractor is loose enough that another framework's verb
    # calls would otherwise surface as chi routes).
    IMPORT_MARKER = "github.com/go-chi/chi"

    # Whole-file gates, run on every `.go` in the tree.
    IMPORT_MARKER_RE = Regex.union(IMPORT_MARKER)
    MOUNT_CALL_RE    = /\.Mount\(/

    # A package-local type wrapping chi (supabase/auth's `type router struct
    # { chi chi.Router }`), and the functions that hand one out (`func
    # newRouter() *router`), both read off the package's chi-importing files.
    WRAPPER_STRUCT_RE  = /\btype\s+(\w+)\s+struct\s*\{([^{}]*)\}/
    CHI_ROUTER_TYPE_RE = /\bchi\.(?:Router|Routes|Mux)\b/
    FUNC_RESULT_RE     = /\bfunc\s+(?:\([^()]*\)\s*)?(\w+)\s*\([^()]*\)\s*\*?(\w+)\s*\{/

    def analyze
      @file_lines.clear
      result = [] of Endpoint
      direct_routes = Hash(String, Array(Noir::TreeSitterGoRouteExtractor::Route)).new

      # Pre-scan: collect per-directory file lists, mounted function names,
      # file contents, and TS-resolved route lists for each file.
      package_mounted_functions = Hash(String, Set(String)).new
      package_files = Hash(String, Array(String)).new
      file_contents_cache = Hash(String, String).new
      # Directories that hold at least one chi-importing file. Route-path
      # constants (`const tokenPath = "/api/v2/token"`) are resolved only
      # for these so unrelated packages don't pay for an extra parse.
      chi_dirs = Set(String).new
      mount_files = [] of String
      # Files whose `.Mount(...)` lines resolve to a router the expander
      # can walk. They are visited even without the chi import marker:
      # gitea's `routers/init.go` mounts `apiv1.Routes()` through its own
      # `modules/web` wrapper and never names chi itself.
      expandable_mount_files = Set(String).new

      get_files_by_extension(".go").each do |scan_path|
        dir = File.dirname(scan_path)
        package_files[dir] ||= [] of String
        package_files[dir] << scan_path

        content = read_file_content(scan_path)
        chi_dirs << dir if content_matches?(content, IMPORT_MARKER_RE)
        # Cache contents for every Go file in the package — the
        # cross-file callee map and Mount-expansion walker both
        # need handler/helper functions that live in non-chi
        # source files (`handlers.go`, `helpers.go`). The
        # IMPORT_MARKER gate fires later, in the per-file route
        # extraction loop, where the savings actually matter.
        file_contents_cache[scan_path] = content

        # Mount targets are resolved after this loop (see below): the
        # target of `r.Mount("/api/v1", apiv1.Routes())` may live in a
        # package that has not been read yet.
        mount_files << scan_path if content_matches?(content, MOUNT_CALL_RE)
      rescue IO::Error
        # skip
      end
      @package_files = package_files
      @file_contents = file_contents_cache

      # Per-directory string-constant map so a route registered in one
      # file (`server.go`: `r.Get(tokenPath, h)`) resolves a path
      # constant declared in a sibling file (`httpd.go`:
      # `const tokenPath = "/api/v2/token"`). Conflicting redefinitions
      # across files are dropped so an ambiguous name never resolves to
      # the wrong path. Seed it with GoEngine's project-wide exported
      # constants and string wrappers, just as Gin/Echo/Mux do. Only
      # package-level names go in: a name declared inside a function is
      # read at its own declaration (`LEXICAL_BINDINGS`).
      string_seed = go_string_seed
      @external_string_seed = string_seed
      package_string_values = Hash(String, Hash(String, String)).new
      chi_dirs.each do |dir|
        next unless files = package_files[dir]?
        merged = string_seed.dup
        merged[Noir::TreeSitterGoRouteExtractor::LEXICAL_BINDINGS] = ""
        ambiguous = Set(String).new
        files.each do |fp|
          content = file_contents_cache[fp]?
          next unless content
          Noir::TreeSitterGoRouteExtractor.extract_string_values(content, top_level_only: true).each do |name, value|
            next if ambiguous.includes?(name)
            if (existing = merged[name]?) && existing != value
              merged.delete(name)
              ambiguous << name
            else
              merged[name] = value
            end
          end
        end
        package_string_values[dir] = merged unless merged.empty?
      end
      @package_string_values = package_string_values

      # A file of a chi package that never imports chi can still register
      # routes through a package-local wrapper type. Per such package, a
      # regex that binds a name to the wrapper (`r *router`, `r :=
      # newRouter()`, `r := &router{...}`).
      wrapper_bindings = Hash(String, Regex).new
      chi_dirs.each do |dir|
        if re = wrapper_binding_re(package_files[dir]? || [] of String, file_contents_cache)
          wrapper_bindings[dir] = re
        end
      end

      # Import-path -> directory index for every package in the tree, so
      # a Mount target qualified by a package alias resolves to the
      # directory that declares it. Built once; gitea-style apps mount
      # a handful of routers from `routers/init.go` whose bodies live in
      # `routers/api/v1`, `routers/web`, `routers/private`, ...
      modules = collect_go_modules
      package_files.each_key do |dir|
        next if modules.empty?
        if import_path = import_path_for_dir(dir, modules)
          @import_dirs[import_path] = dir
        end
      end

      # Mount targets need a regex sweep — the name that appears in
      # `r.Mount("/admin", adminRouter())` is a *symbol*, not a route,
      # and it determines which function bodies to exclude from the
      # free-floating TS extraction pass below. The target may be a
      # plain function (`adminRouter()`), a struct value-method
      # (`todosResource{}.Routes()`) or a function in another package
      # (`apiv1.Routes()`); each contributes a *skip key* to the
      # directory that declares it (qualified by receiver type for
      # methods, so a same-named `Routes()` on another type — or a
      # top-level router builder also named `Routes()` — is not skipped
      # by accident). A target that cannot be resolved contributes
      # nothing: its routes then keep surfacing through the free pass,
      # unprefixed, exactly as before.
      mount_files.each do |scan_path|
        dir = File.dirname(scan_path)
        scan_lines = source_lines(scan_path, file_contents_cache[scan_path])
        scan_lines.each_with_index do |scan_line, scan_index|
          next unless scan_line.includes?(".Mount(")
          target = parse_mount_target(mount_call(scan_lines, scan_index, dir), string_values_for(dir), file_contents_cache[scan_path], scan_index)
          next unless target
          target_dir = resolve_mount_dir(scan_path, dir, target, file_contents_cache)
          next unless target_dir
          expandable_mount_files << scan_path
          package_mounted_functions[target_dir] ||= Set(String).new
          package_mounted_functions[target_dir] << mount_skip_key(target)
        end
      end

      named_scope = Noir::GoNamedHandler.scope(file_contents_cache, @import_dirs)
      @named_scope = named_scope
      resolver = Noir::GoRequestParamExtractor::Resolver.new(named_scope.bodies, file_contents_cache, @import_dirs, structs: named_scope.structs)
      @resolver = resolver
      external_helper = ->(from_file : String, qualifier : String, name : String) do
        external_route_helper(from_file, qualifier, name, package_files, file_contents_cache)
      end

      parallel_analyze(get_files_by_extension(".go")) do |path|
        next if go_test_path?(path)
        next unless File.exists?(path)
        content = file_contents_cache[path]? || read_file_content(path)
        # A file without the chi import marker takes part only through
        # its resolvable `.Mount(...)` lines: the free-floating route
        # pass below stays gated on the marker so another framework's
        # verb calls cannot surface as chi routes.
        chi_file = content_matches?(content, IMPORT_MARKER_RE)
        dir = File.dirname(path)
        # A file without the marker that binds the package's chi wrapper
        # takes part too, but only routes on a name bound to the wrapper
        # count: a cache, a KV store or another framework's router in the
        # same file still cannot surface as a chi route.
        wrapper_names = Set(String).new
        if !chi_file && (binding_re = wrapper_bindings[dir]?)
          content.scan(binding_re) { |m| wrapper_names << (m[1]? || m[2]) }
        end
        route_file = chi_file || !wrapper_names.empty?
        next unless route_file || expandable_mount_files.includes?(path)

        mounted_functions = package_mounted_functions.fetch(dir, Set(String).new)

        # Tree-sitter pre-pass: every `r.Get(...)` / `r.Route(...)`
        # / `r.Group(...)` resolved with the correct prefix, skipping
        # bodies of functions that are expanded via Mount (those
        # are handled below to get their `/admin` prefix).
        ts_routes = if route_file
                      Noir::TreeSitterGoRouteExtractor
                        .extract_chi_routes(content, mounted_functions,
                          string_values_for(dir), path, external_helper)
                    else
                      [] of Noir::TreeSitterGoRouteExtractor::Route
                    end
        # ponytail: names, not scopes — a wrapper-bound `r` admits every
        # `r.Get` in the file; track bindings per scope if that ever bites.
        ts_routes.select! { |r| wrapper_names.includes?(r.router_name.split('.').last) } unless chi_file
        # Routes a route helper declared in another file registered at a call
        # site here, with this call site's prefix: emitted in their own file.
        helper_routes = ts_routes.select(&.file)
        unless helper_routes.empty?
          ts_routes.reject!(&.file)
          helper_routes.group_by(&.file).each do |owner, routes|
            next unless helper_file = owner
            file_content = file_contents_cache[helper_file]? || next
            result.concat(routes_endpoints(helper_file, file_content, routes))
          end
        end
        @mutex.synchronize { direct_routes[path] = ts_routes } unless ts_routes.empty?
        next unless expandable_mount_files.includes?(path)
        lines = source_lines(path, content)
        mount_scopes = mount_scopes_for(content, dir)
        mount_arguments = unless mount_scopes.empty?
          Noir::TreeSitter.parse_go(content) { |root| Noir::GoBinding.builder_arguments(root, content, path, "Mount") }
        end
        in_mounted_func = false
        mounted_func_brace_count = 0
        lines.each_with_index do |line, index|
          # Nested mounts inside a mounted function are expanded under its prefix.
          if in_mounted_func
            mounted_func_brace_count += line.count("{")
            mounted_func_brace_count -= line.count("}")
            if mounted_func_brace_count <= 0
              in_mounted_func = false
            end
            next
          end
          if !mounted_functions.empty? && line.strip.starts_with?("func ")
            # Match both plain functions (`func adminRouter(`) and
            # methods (`func (rs todosResource) Routes(`); either
            # can be a mount target whose body must be skipped so
            # its routes are attributed only to the Mount-expanded
            # (prefixed) endpoints, never the free-floating pass.
            # Methods are keyed by `Receiver.Method` so an
            # unmounted same-named method (e.g. a top-level
            # `func (s server) Routes()` used directly) keeps its
            # routes — and the `.Mount(...)` calls inside it.
            decl_name = nil
            if func_match = line.match(/func\s+\(\s*\w+\s+\*?([\w.]+)\)\s+([a-zA-Z_]\w*)\s*\(/)
              decl_name = "#{func_match[1].split('.').last}.#{func_match[2]}"
            elsif func_match = line.match(/func\s+([a-zA-Z_]\w*)\s*\(/)
              decl_name = func_match[1]
            end
            if decl_name && mounted_functions.includes?(decl_name)
              in_mounted_func = true
              mounted_func_brace_count = line.count("{") - line.count("}")
              if mounted_func_brace_count <= 0
                in_mounted_func = false
              end
              next
            end
          end

          if line.includes?(".Mount(")
            if (target = parse_mount_target(mount_call(lines, index, dir), string_values_for(dir), content, index)) &&
               (target_dir = resolve_mount_dir(path, dir, target, file_contents_cache))
              types = mount_scopes[index]?.try { |site| mount_arguments.try(&.[site.offset]?) }
              endpoints = expand_mounted_router(target_dir, target[:func_name], target[:recv_type],
                package_files, file_contents_cache, [] of String, target[:then_method], argument_types: types)
              endpoints.each do |ep|
                apply_mount_middleware(ep, path, content, index)
                result << mounted_endpoint(ep, mount_scopes[index]?, target[:prefix])
              end
            end
            next
          end
        end
      end
      direct_routes.each do |path, routes|
        routes.reject! { |r| @external_route_sites.includes?({path, r.offset}) }
        result.concat(routes_endpoints(path, file_contents_cache[path], routes, expanded: false))
      end
      result
    end

    private def source_lines(path, content)
      @mutex.synchronize { @file_lines[path] ||= GoEngine.strip_comments(content).lines }
    end

    # Chi path slots and explicit stdlib request reads.
    private def extract_handler_params(line : String, last_endpoint : Endpoint)
      return if last_endpoint.url.empty?
      line.scan(/chi\.URLParam\([^,]+,\s*["']([^"']+)["']\s*\)/) { |m| add_param_to_endpoint(Param.new(m[1], "", "path"), last_endpoint) }
      add_request_line_params(line, last_endpoint)
    end

    # The params the definition a route's handler resolves to reads.
    private def add_handler_body_params(named : Noir::GoNamedHandler, route : Noir::TreeSitterGoRouteExtractor::Route, endpoint : Endpoint, expanded : Bool, body_params)
      resolver = @resolver || return
      body = named.handler_body(route) || return
      route_path = route.path unless expanded || route.prefix_unresolved?
      params = Noir::GoRequestParamExtractor.params_for_body(body, endpoint.method, resolver, route_path, body_params)
      params.each { |param| add_param_to_endpoint(param, endpoint) }
    end

    # Parses a `.Mount("/prefix", target())` line into its mount prefix
    # and the declaration that builds the sub-router. The prefix is a
    # string literal or an identifier `string_values` can pin down
    # (`prefix := "/api/actions"; r.Mount(prefix, ...)`). Four target
    # shapes are recognized:
    #   * plain function   — `r.Mount("/admin", adminRouter())`
    #     -> {func_name: "adminRouter", recv_type: nil, pkg_alias: nil}
    #   * package-qualified function — `r.Mount("/api/v1", apiv1.Routes())`
    #     -> {func_name: "Routes", recv_type: nil, pkg_alias: "apiv1"}
    #     (resolved to a directory by `resolve_mount_dir`)
    #   * struct value-method (chi's idiomatic REST "resource" pattern) —
    #     `r.Mount("/todos", todosResource{}.Routes())`
    #     -> {func_name: "Routes", recv_type: "todosResource"}
    #   * pointer-receiver method — `r.Mount("/x", (&Type{}).Routes())`
    #   * method on a constructor's result — `r.Mount("/api/", handlers.New(h).Handler())`
    #     -> {func_name: "New", pkg_alias: "handlers", then_method: "Handler"}
    # The receiver type is kept so two resources that both expose a
    # `Routes()` method resolve to their own bodies, not the first one
    # found. Call arguments are allowed (`actions.Routes(prefix)`) —
    # the body is what matters. Returns nil for unsupported targets
    # (a bare variable `r.Mount("/x", sub)`, or a prefix that cannot be
    # resolved to one string). With `LEXICAL_BINDINGS` a named prefix is
    # read at the call on `row` of `content`, and one not read in full
    # mounts as an unread prefix.
    private def parse_mount_target(line : String, string_values : Hash(String, String) = Hash(String, String).new,
                                   content : String? = nil, row : Int32 = -1) : MountTarget?
      m = line.match(/\.Mount\(\s*(?:"([^"]*)"|((?:[A-Za-z_]\w*\.)*[A-Za-z_]\w*))\s*,\s*(.*)$/)
      return unless m
      prefix = m[1]?
      if prefix.nil?
        prefix = if content && string_values.has_key?(Noir::TreeSitterGoRouteExtractor::LEXICAL_BINDINGS)
                   Noir::TreeSitterGoRouteExtractor.chi_mount_prefix(content, row, string_values)
                 else
                   string_values[m[2]]?
                 end
        return unless prefix
      end
      rest = m[3]
      # Value-receiver method: `Type{}.Routes()` / `pkg.Type{...}.Routes()`.
      if t = rest.match(/^([\w.]+)\s*\{[^{}]*\}\s*\.\s*(\w+)\s*\(/)
        return literal_mount_target(prefix, t[1], t[2])
      end
      # Pointer-receiver method: `(&Type{}).Routes()` — the only valid Go
      # syntax for a pointer-receiver resource (`.` binds tighter than
      # `&`, so the parens are required).
      if t = rest.match(/^\(\s*&\s*([\w.]+)\s*\{[^{}]*\}\s*\)\s*\.\s*(\w+)\s*\(/)
        return literal_mount_target(prefix, t[1], t[2])
      end
      # Plain or package-qualified function: `adminRouter()`,
      # `apiv1.Routes()`, `actions.Routes(prefix)`, optionally with one
      # method called on its result (`handlers.New(h).Handler()`).
      if t = rest.match(/^(?:(\w+)\.)?(\w+)\s*\((?:[^()]*\)\s*\.\s*(\w+)\s*\()?/)
        return {prefix: prefix, func_name: t[2], recv_type: nil, pkg_alias: t[1]?, then_method: t[3]?}
      end
      nil
    end

    # A method on a struct literal, `todos.Resource{}` keeping its package.
    private def literal_mount_target(prefix : String, type_text : String, func_name : String) : MountTarget
      qualifier, _, type_name = type_text.rpartition('.')
      {prefix: prefix, func_name: func_name, recv_type: type_name, pkg_alias: qualifier.presence, then_method: nil}
    end

    # The `.Mount(` call on `lines[index]` with its wrapped arguments joined
    # on (`r.Mount("/users",` + `usersResource{}.Routes())`), so the target
    # on a continuation line still resolves.
    # A method called on a variable bound above in the function (`h :=
    # tags.NewHandler(db)` then `r.Mount("/tags", h.Routes())`) is read on
    # that binding.
    private def mount_call(lines : Array(String), index : Int32, dir : String? = nil) : String
      line = lines[index]
      depth = line.count('(') - line.count(')')
      call = if depth <= 0
               line
             else
               String.build do |io|
                 io << line
                 (index + 1).upto(Math.min(index + 4, lines.size - 1)) do |j|
                   io << ' ' << lines[j].strip
                   depth += lines[j].count('(') - lines[j].count(')')
                   break if depth <= 0
                 end
               end
             end
      # A method on a struct field (`a.users.Routes()`) is read on the
      # field's declared type.
      if dir && (target = call.match(MOUNT_FIELD_TARGET_RE)) && (type = package_field_type(dir, target[2]))
        return "#{target[1]}#{type_literal(type)}#{target[3]}#{target.post_match}"
      end
      target = call.match(MOUNT_VARIABLE_TARGET_RE) || return call
      binding = /^\s*(?:#{target[2]}\s*:=\s*(.+?)|var\s+#{target[2]}\s+(\*?[\w.]+))\s*$/
      (index - 1).downto(0) do |row|
        break if lines[row].starts_with?("func ")
        bound = lines[row].match(binding) || next
        value = if declared = bound[2]?
                  type_literal(declared)
                else
                  bound[1].starts_with?('&') ? "(#{bound[1]})" : bound[1]
                end
        return "#{target[1]}#{value}#{target[3]}#{target.post_match}"
      end
      call
    end

    MOUNT_VARIABLE_TARGET_RE = /^(.*\.Mount\(\s*[^,]+,\s*)(\w+)(\s*\.\s*\w+\s*\()/
    MOUNT_FIELD_TARGET_RE    = /^(.*\.Mount\(\s*[^,]+,\s*)\w+\.(\w+)(\s*\.\s*\w+\s*\()/

    # `*pkg.T` / `pkg.T` as the literal `parse_mount_target` reads a method on.
    private def type_literal(type : String) : String
      type.starts_with?('*') ? "(&#{type.lchop('*')}{})" : "#{type}{}"
    end

    # The declared type of the struct field `field` in the package at `dir`,
    # when every struct there that declares one agrees on it.
    private def package_field_type(dir : String, field : String) : String?
      types = @mutex.synchronize do
        @package_field_types[dir] ||= begin
          found = Hash(String, String?).new
          @package_files[dir]?.try &.each do |path|
            content = @file_contents[path]? || next
            next unless content.includes?("struct")
            Noir::GoStructFields.collect(content).each_value do |fields|
              fields.each do |f|
                next if f.embedded
                found[f.name] = found.has_key?(f.name) && found[f.name] != f.type ? nil : f.type
              end
            end
          end
          found
        end
      end
      types[field]?.try { |t| t if t.matches?(/\A\*?(?:\w+\.)?\w+\z/) }
    end

    alias MountTarget = NamedTuple(prefix: String, func_name: String, recv_type: String?, pkg_alias: String?, then_method: String?)

    # Skip key for a parsed mount target: a method target is keyed by
    # `Receiver.Method` so the free pass skips only the exact mounted
    # method body, while a plain-function target is keyed by its bare
    # name. Mirrors the keys produced when scanning declarations.
    private def mount_skip_key(target : MountTarget) : String
      if rt = target[:recv_type]
        "#{rt}.#{target[:func_name]}"
      else
        target[:func_name]
      end
    end

    # Directory whose package declares the mount target. A plain or
    # receiver target is declared in the mounting file's own package; a
    # package-qualified one goes through the file's import block and the
    # go.mod-backed import-path index. Nil when the alias is not a local
    # package (`middleware.Profiler()` from chi itself, `http.StripPrefix`).
    private def resolve_mount_dir(file_path : String, dir : String, target : MountTarget,
                                  file_contents_cache : Hash(String, String)) : String?
      alias_name = target[:pkg_alias]
      return dir unless alias_name
      import_dir(file_path, alias_name, file_contents_cache)
    end

    # Directory of the scanned package `file_path` imports as `alias_name`.
    private def import_dir(file_path : String, alias_name : String, file_contents_cache : Hash(String, String)) : String?
      return if @import_dirs.empty?
      aliases = @import_aliases_cache[file_path]? || begin
        content = file_contents_cache[file_path]? || read_file_content(file_path)
        @import_aliases_cache[file_path] = Noir::GoCalleeExtractor.extract_import_aliases(content)
      end
      import_path = aliases[alias_name]?
      return unless import_path
      @import_dirs[import_path]?
    end

    # A function that takes a router parameter (`func addGitRoutes(m
    # *web.Router, ...)`): candidate route helper, by name, per directory.
    ROUTER_HELPER_DECL_RE = /^func\s+([A-Za-z_]\w*)\s*\(([^)]*)\)/m
    ROUTER_PARAM_RE       = /\w\s+\*?(?:\w+\.)?(?:Router|Mux)\b/

    # `{path, source}` of the file declaring route helper `name` for a call
    # in `from_file`: in its own package when `qualifier` is empty, else in
    # the scanned package the file imports as `qualifier`.
    private def external_route_helper(from_file : String, qualifier : String, name : String,
                                      package_files : Hash(String, Array(String)),
                                      file_contents_cache : Hash(String, String)) : Tuple(String, String)?
      dir = qualifier.empty? ? File.dirname(from_file) : (import_dir(from_file, qualifier, file_contents_cache) || return)
      index = @router_helper_files[dir] ||= begin
        found = Hash(String, String).new
        package_files[dir]?.try &.each do |path|
          next if go_test_path?(path)
          file_contents_cache[path]?.try &.scan(ROUTER_HELPER_DECL_RE) do |m|
            found[m[1]] ||= path if m[2].matches?(ROUTER_PARAM_RE)
          end
        end
        found
      end
      path = index[name]? || return
      return if path == from_file
      content = file_contents_cache[path]? || return
      {path, content}
    end

    # The binding regex for a package's chi wrapper types (see `analyze`),
    # or nil when its chi-importing files declare none. Group 1 is a name
    # declared with the type (`r *router`, a struct field `router *router`),
    # group 2 one assigned a literal or a constructor result.
    private def wrapper_binding_re(files : Array(String), contents : Hash(String, String)) : Regex?
      sources = files.compact_map { |fp| contents[fp]? }.select { |c| content_matches?(c, IMPORT_MARKER_RE) }
      types = Set(String).new
      sources.each do |src|
        src.scan(WRAPPER_STRUCT_RE) { |m| types << m[1] if m[2].matches?(CHI_ROUTER_TYPE_RE) }
      end
      return if types.empty?
      ctors = Set(String).new
      sources.each do |src|
        src.scan(FUNC_RESULT_RE) { |m| ctors << m[1] if types.includes?(m[2]) }
      end
      type_alt = types.map { |t| Regex.escape(t) }.join('|')
      value_alt = "(?:#{type_alt})\\s*\\{"
      value_alt += "|(?:\\w+\\.)?(?:#{ctors.map { |c| Regex.escape(c) }.join('|')})\\s*\\(" unless ctors.empty?
      Regex.new("\\b(\\w+)\\s+\\*?(?:#{type_alt})\\b(?!\\.)|\\b(\\w+)\\s*:?=\\s*&?(?:#{value_alt})")
    end

    private def apply_mount_middleware(endpoint, file, content, row)
      scope = go_middleware(file, content).scopes[row]?
      endpoint.details.code_paths.map! do |location|
        if chain = location.route_middleware
          if scope
            steps = Noir::TreeSitterGoRouteExtractor.scoped_steps(scope, file, endpoint.url)
            # The analyzer followed the mount. Its existing guard proof
            # only certifies installs on the router inside one function.
            location.route_middleware = steps.map { |step| step.copy_with(origin: :mount, scope_proven: false) } + chain
          end
          location.middleware_scope_unresolved = true unless scope.try(&.complete)
        end
        location
      end
    end

    # Route paths from the walker always start with `/` (or are empty for
    # a `m.Get("", h)` at the router root), so joining is a matter of not
    # doubling the slash when the mount prefix is `/` or `` — gitea mounts
    # its web router at `/` and `r.Mount("/", web.Routes())` must not
    # turn `/metrics` into `//metrics`.
    private def mount_join(prefix : String, url : String) : String
      base = prefix.rstrip('/')
      if base.empty?
        return url.empty? ? "/" : url
      end
      return base if url.empty?
      url.starts_with?("/") ? "#{base}#{url}" : "#{base}/#{url}"
    end

    private def mounted_endpoint(ep, scope, prefix) : Endpoint
      unread = Noir::TreeSitterGoRouteExtractor.unread_prefix?(prefix)
      ep.url = mount_join(mount_join(scope.try(&.path) || "", prefix.delete(Noir::TreeSitterGoRouteExtractor::UNREAD_PREFIX)), ep.url)
      if unread || scope.try(&.prefix_unresolved?)
        ep.mark_resolution("prefix")
      elsif scope.try(&.prefix_heuristic?) && !ep.resolution.try(&.has_key?("prefix"))
        ep.mark_resolution("prefix", Endpoint::RESOLUTION_HEURISTIC)
      end
      ep
    end

    # The `r.Route(...)` prefix around each `.Mount(` line of `content`.
    private def mount_scopes_for(content : String, dir : String) : Hash(Int32, Noir::TreeSitterGoRouteExtractor::Route)
      return Hash(Int32, Noir::TreeSitterGoRouteExtractor::Route).new unless content.includes?(".Mount(")
      Noir::TreeSitterGoRouteExtractor.extract_chi_mount_scopes(content, string_values_for(dir))
    end

    private def string_values_for(dir : String) : Hash(String, String)
      @package_string_values[dir]? || @external_string_seed
    end

    # Nested `Mount` calls inside a mounted router are followed to this
    # depth; deeper trees are almost certainly a cycle through a symbol
    # the resolver could not tell apart.
    MAX_MOUNT_DEPTH = 8

    # A router-returning function a mounted body hands out instead of
    # registering routes: `f(...)` (`qualifier` nil), `pkg.f(...)`, or a
    # method on a receiver of package type `recv_type`. `direct` marks the
    # returned call itself, whose concrete arguments are bound. `inner` is
    # the one call argument of a wrapper such as `passthrough(inner())`,
    # tried when the wrapper itself yields no routes.
    class Delegate
      getter qualifier : String?, name : String, recv_type : String?
      getter? direct : Bool
      property inner : Delegate? = nil

      def initialize(@qualifier, @name, @recv_type, @direct)
      end
    end

    # The delegates of every `return` in `body` (closures excluded), in
    # source order. Only the first value of each return is read, and only
    # an expression whose target is certain becomes a delegate.
    private def returned_delegates(body : LibTreeSitter::TSNode, source : String) : Array(Delegate)
      delegates = [] of Delegate
      each_return(body) do |statement|
        list = Noir::TreeSitter.first_named_arg(statement) || next
        expr = Noir::TreeSitter.node_type(list) == "expression_list" ? Noir::TreeSitter.first_named_arg(list) : list
        next unless expr
        delegate_of(expr, source, true, 0).try { |d| delegates << d }
      end
      delegates
    end

    private def each_return(node : LibTreeSitter::TSNode, &block : LibTreeSitter::TSNode ->) : Nil
      Noir::TreeSitter.each_named_child(node) do |child|
        case Noir::TreeSitter.node_type(child)
        when "return_statement" then yield child
        when "func_literal"     then next
        else                         each_return(child, &block)
        end
      end
    end

    private def delegate_of(expr : LibTreeSitter::TSNode, source : String, direct : Bool, depth : Int32) : Delegate?
      return if depth > 4
      case Noir::TreeSitter.node_type(expr)
      when "parenthesized_expression"
        inner = Noir::TreeSitter.first_named_arg(expr) || return
        delegate_of(inner, source, direct, depth + 1)
      when "identifier"
        # `h := inner(); return h`: the one initializer of a local never
        # assigned again. A parameter or a reassigned local is unknown.
        name = Noir::TreeSitter.node_text(expr, source)
        value = Noir::TreeSitterGoRouteExtractor.local_initializer(expr, name, source) || return
        delegate_of(value, source, false, depth + 1)
      when "call_expression"
        function = Noir::TreeSitter.field(expr, "function") || return
        delegate = case Noir::TreeSitter.node_type(function)
                   when "identifier"
                     Delegate.new(nil, Noir::TreeSitter.node_text(function, source), nil, direct)
                   when "selector_expression"
                     operand = Noir::TreeSitter.field(function, "operand") || return
                     field = Noir::TreeSitter.field(function, "field") || return
                     return unless Noir::TreeSitter.node_type(operand) == "identifier"
                     qualifier = Noir::TreeSitter.node_text(operand, source)
                     method = Noir::TreeSitter.node_text(field, source)
                     if local = Noir::GoBinding.local(qualifier, expr, source)
                       # `s.build()`: a method on a receiver whose type is
                       # declared in this package.
                       type = local_type(local, source) || return
                       Delegate.new(nil, method, type, direct)
                     else
                       Delegate.new(qualifier, method, nil, direct)
                     end
                   end
        return unless delegate
        delegate.inner = wrapped_delegate(expr, source, depth)
        delegate
      end
    end

    # The single call argument of a wrapper call that is itself a delegate.
    private def wrapped_delegate(call : LibTreeSitter::TSNode, source : String, depth : Int32) : Delegate?
      args = Noir::TreeSitter.field(call, "arguments") || return
      found = [] of Delegate
      Noir::TreeSitter.each_named_arg(args) do |arg|
        next unless Noir::TreeSitter.node_type(arg) == "call_expression"
        delegate_of(arg, source, false, depth + 1).try { |d| found << d }
      end
      found.first if found.size == 1
    end

    # The package-local type of a receiver, parameter or `x := &T{}`.
    private def local_type(local : Noir::GoBinding::Local, source : String) : String?
      type = local.type.lchop('*').strip
      if type.empty? && (value = local.value)
        value = Noir::TreeSitter.field(value, "operand") if Noir::TreeSitter.node_type(value) == "unary_expression"
        return unless value && Noir::TreeSitter.node_type(value) == "composite_literal"
        type = Noir::TreeSitter.field(value, "type").try { |t| Noir::TreeSitter.node_text(t, source) } || return
      end
      type if type.matches?(/\A\w+\z/)
    end

    # Extracts endpoints from a router function definition declared in
    # the Go package at `dir`, searching every `.go` file there.
    #
    # Uses the tree-sitter walker, scoped down to just the target
    # function's declaration so the returned routes are relative to the
    # function body — the caller slaps on the Mount prefix. When
    # `recv_type` is given, the target is a method (`func (r Type) Name()`)
    # and only the declaration on that receiver type is matched.
    #
    # `.Mount(...)` calls inside the body are expanded recursively with
    # their own prefix, so `apiRouter()` mounting `usersRouter()` at
    # `/users` yields `/users/...` relative to `apiRouter`'s root. The
    # `ancestors` list guards against a router that (transitively)
    # mounts itself.
    #
    # A body that registers nothing hands out a router built elsewhere,
    # which is followed instead: a returned call (oapi-codegen's `Handler`
    # is `return HandlerWithOptions(si, ...)`), or, for `New(h).Handler()`
    # (`then_method`), the method on `New`'s declared result type. Routes
    # reached that way are dropped from the free pass.
    def expand_mounted_router(dir : String, func_name : String, recv_type : String?,
                              package_files : Hash(String, Array(String)),
                              file_contents_cache : Hash(String, String),
                              ancestors : Array(String), then_method : String? = nil,
                              arguments : Noir::TreeSitterGoRouteExtractor::StructArguments? = nil,
                              argument_types : Hash(Int32, Noir::GoBinding::Destination)? = nil) : Array(Endpoint)
      endpoints = [] of Endpoint
      key = "#{dir}|#{recv_type}.#{func_name}"
      return endpoints if ancestors.includes?(key) || ancestors.size >= MAX_MOUNT_DEPTH
      files = package_files[dir]?
      return endpoints unless files

      files.each do |search_path|
        content =
          file_contents_cache[search_path]? ||
            begin
              read_file_content(search_path)
            rescue IO::Error
              next
            end
        next unless content.includes?(func_name)

        found = false
        delegates = [] of Delegate
        returned_types = Hash(Int32, Noir::GoBinding::Destination).new
        bound_types = Noir::GoBinding::Arguments.new
        returned_arguments = nil
        result_type = nil
        nested = [] of Endpoint
        collected = [] of Noir::TreeSitterGoRouteExtractor::Route
        string_values = string_values_for(dir)
        Noir::TreeSitter.parse_go(content) do |root|
          find_func_declaration(root, content, func_name, recv_type) do |body, decl|
            found = true
            if then_method && (result = Noir::TreeSitter.field(decl, "result"))
              type_name = Noir::TreeSitter.node_text(result, content).lchop('*')
              result_type = type_name if type_name.matches?(/\A\w+\z/)
            end
            # Re-run the chi walker against the isolated body. skip_functions
            # is empty because any nested func literal inside is the inline
            # handler which the walker already ignores by convention.
            helpers = Noir::TreeSitterGoRouteExtractor.collect_route_helpers(root, content)
            helpers.file = search_path
            helpers.external = ->(from_file : String, qualifier : String, name : String) do
              external_route_helper(from_file, qualifier, name, package_files, file_contents_cache)
            end
            if arguments && !arguments.empty?
              string_values = Noir::TreeSitterGoRouteExtractor.bind_struct_arguments(decl, body, content, arguments, string_values)
            end
            bound_types = Noir::GoBinding.parameter_types(decl, content, argument_types) if argument_types
            returned_types = Noir::GoBinding.returned_types(body, content, search_path, bound_types)
            if scope = @named_scope
              returned_arguments = Noir::TreeSitterGoRouteExtractor.returned_struct_arguments(body, content, search_path, scope.structs)
            end
            Noir::TreeSitterGoRouteExtractor.walk_chi_public(body, content, collected, string_values, helpers)
            delegates = returned_delegates(body, content)

            lines = source_lines(search_path, content)
            mount_scopes = mount_scopes_for(content, dir)
            mount_arguments = Noir::GoBinding.builder_arguments(body, content, search_path, "Mount", bound_types) unless mount_scopes.empty?
            first_row = Noir::TreeSitter.node_start_row(body)
            last_row = Noir::TreeSitter.node_end_row(body)
            row = first_row
            while row <= last_row && row < lines.size
              line = lines[row]
              row += 1
              next unless line.includes?(".Mount(")
              target = parse_mount_target(mount_call(lines, row - 1, dir), string_values, content, row - 1)
              next unless target
              target_dir = resolve_mount_dir(search_path, dir, target, file_contents_cache)
              next unless target_dir
              types = mount_scopes[row - 1]?.try { |site| mount_arguments.try(&.[site.offset]?) }
              expand_mounted_router(target_dir, target[:func_name], target[:recv_type],
                package_files, file_contents_cache, ancestors + [key], target[:then_method], argument_types: types).each do |ep|
                apply_mount_middleware(ep, search_path, content, row - 1)
                nested << mounted_endpoint(ep, mount_scopes[row - 1]?, target[:prefix])
              end
            end
          end
        end
        next unless found

        # A route registered by a helper in another file belongs to that
        # file: its line, handler lookup and params are read there.
        collected.group_by { |route| route.file || search_path }.each do |route_file, routes|
          file_content = route_file == search_path ? content : (file_contents_cache[route_file]? || next)
          endpoints.concat(routes_endpoints(route_file, file_content, routes, destinations: bound_types))
        end
        endpoints.concat(nested)

        if collected.empty? && nested.empty?
          # ponytail: the first returned delegate that yields routes, and a
          # constructor's declared result type, within MAX_MOUNT_DEPTH. An
          # interface result would need type inference.
          delegated = [] of Endpoint
          delegates.each do |delegate|
            delegated = expand_delegate(delegate, search_path, dir, package_files, file_contents_cache,
              ancestors + [key], returned_arguments, returned_types)
            break unless delegated.empty?
          end
          if delegated.empty? && then_method && (rt = result_type)
            delegated = expand_mounted_router(dir, then_method, rt,
              package_files, file_contents_cache, ancestors + [key])
          end
          endpoints.concat(delegated)
        end
        break
      end

      endpoints
    end

    private def expand_delegate(delegate : Delegate, search_path : String, dir : String,
                                package_files : Hash(String, Array(String)),
                                file_contents_cache : Hash(String, String), ancestors : Array(String),
                                returned_arguments, returned_types) : Array(Endpoint)
      delegated = [] of Endpoint
      delegate_dir = (qualifier = delegate.qualifier) ? import_dir(search_path, qualifier, file_contents_cache) : dir
      if delegate_dir
        delegated = if delegate.direct?
                      expand_mounted_router(delegate_dir, delegate.name, delegate.recv_type,
                        package_files, file_contents_cache, ancestors, arguments: returned_arguments, argument_types: returned_types)
                    else
                      expand_mounted_router(delegate_dir, delegate.name, delegate.recv_type,
                        package_files, file_contents_cache, ancestors)
                    end
      end
      if delegated.empty? && (inner = delegate.inner)
        delegated = expand_delegate(inner, search_path, dir, package_files, file_contents_cache,
          ancestors, nil, nil)
      end
      delegated
    end

    private def routes_endpoints(route_file, content, routes, destinations = Noir::GoBinding::Arguments.new,
                                 expanded = true) : Array(Endpoint)
      return [] of Endpoint if routes.empty?
      Noir::TreeSitter.with_go_tree(content) do
        endpoints_from_tree(route_file, content, routes, destinations, expanded)
      end
    end

    private def endpoints_from_tree(route_file, content, routes, destinations, expanded) : Array(Endpoint)
      endpoints = [] of Endpoint
      scope = @named_scope || return endpoints
      dir = File.dirname(route_file)
      functions = scope.bodies.functions_for(dir)
      methods = scope.bodies.methods_for(dir)
      body_params = Noir::GoRequestParamExtractor::BodyParams.new
      params = Noir::GoRequestParamExtractor.params_for_routes(content, routes, functions, methods,
        resolver: @resolver, path: route_file, destinations: destinations, chain_method: "With", rooted: !expanded, body_params: body_params)
      callees = Noir::GoCalleeExtractor.callees_for_routes_if(callees_needed?, content, route_file,
        routes.map(&.offset).to_set, functions, methods)
      named = go_named_handler(content, route_file, routes, scope)
      routes.each do |route|
        details = go_route_details(route, route_file, content)
        handler = named.handler_for(route)
        @mutex.synchronize { @external_route_sites << {route_file, route.offset} } if expanded
        Noir::TreeSitterGoRouteExtractor.fan_out_verbs(route.verb).each do |verb|
          endpoint = Endpoint.new(route.path, verb, details)
          endpoint.handler = handler
          endpoint.resolution = named.resolution_for(route)
          params[{route.offset, verb, route.path}]?.try &.each { |param| add_param_to_endpoint(param, endpoint) }
          callees[route.offset]?.try &.each do |name, file, line|
            endpoint.push_callee(Callee.new(name, path: file, line: line))
          end
          add_handler_body_params(named, route, endpoint, expanded, body_params)
          named.bind(route, endpoint)
          endpoints << endpoint
        end
      end
      source_lines(route_file, content).each_with_index { |line, index| named.claim?(index, line) }
      named.each_attribution { |line, ep| extract_handler_params(line, ep) }
      endpoints
    end

    # Keep Chi's module-backed lookup: GoEngine's modless fallback could
    # associate an unresolved package alias with an unrelated directory.
    private def import_path_for_dir(dir : String, modules : Array(Tuple(String, String))) : String?
      expanded_dir = Noir::PathScope.expand(dir)
      modules.each do |module_path, module_dir|
        next unless expanded_dir == module_dir || expanded_dir.starts_with?("#{module_dir}/")
        rel = expanded_dir[module_dir.size..].lstrip("/")
        return rel.empty? ? module_path : "#{module_path}/#{rel}"
      end
      nil
    end

    private def find_func_declaration(node : LibTreeSitter::TSNode, source : String, name : String, recv_type : String? = nil, &block : LibTreeSitter::TSNode, LibTreeSitter::TSNode ->)
      node_ty = Noir::TreeSitter.node_type(node)
      # A plain function (`func Name()`) matches when no receiver type was
      # requested; a method (`func (r Type) Name()`) matches only when its
      # receiver type equals `recv_type`.
      wanted_ty = recv_type ? "method_declaration" : "function_declaration"
      if node_ty == wanted_ty
        if name_node = Noir::TreeSitter.field(node, "name")
          if Noir::TreeSitter.node_text(name_node, source) == name &&
             (recv_type.nil? || method_receiver_type(node, source) == recv_type)
            if body = Noir::TreeSitter.field(node, "body")
              yield body, node
              return
            end
          end
        end
      end
      Noir::TreeSitter.each_named_child(node) do |child|
        find_func_declaration(child, source, name, recv_type, &block)
      end
    end

    # Returns the (package-unqualified, pointer-stripped) receiver type name
    # of a `method_declaration` — `func (rs todosResource) Routes()` ->
    # "todosResource", `func (s *Server) Routes()` -> "Server".
    private def method_receiver_type(node : LibTreeSitter::TSNode, source : String) : String?
      receiver = Noir::TreeSitter.field(node, "receiver")
      return unless receiver
      type_name = nil
      Noir::TreeSitter.each_named_child(receiver) do |decl|
        next unless Noir::TreeSitter.node_type(decl) == "parameter_declaration"
        if type_node = Noir::TreeSitter.field(decl, "type")
          type_name = Noir::TreeSitter.node_text(type_node, source)
        end
      end
      return unless type_name
      type_name.lchop('*').split('.').last
    end
  end
end
