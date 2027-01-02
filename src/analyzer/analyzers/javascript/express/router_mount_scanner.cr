require "../../../../models/code_locator"
require "../../../../utils/js_literal_scanner"
require "../../../../utils/path_scope"
require "../../../../utils/top_level_split"
require "../../../../utils/url_path"
require "../express_constants"
require "../../../../utils/text_file"
require "../../../../miniparsers/js_route_extractor"
require "../../../../miniparsers/js_mount_prefix"
require "../../../../miniparsers/firebase_functions_extractor"
require "../../../../miniparsers/fastify_plugin_encapsulation"
require "./js_module_resolver"
require "../../../../miniparsers/js_route_imports"
require "../../../../miniparsers/express_middleware"
require "../../../../miniparsers/express_route_class_mounts"

module Analyzer::Javascript
  # RouterMountScanner handles the two-pass scanning process for Express router mounts.
  # It scans JavaScript/TypeScript files to discover router mount patterns like:
  #   app.use('/api', userRouter)
  #   router.use('/v1', require('./routes'))
  # and stores the prefix information in CodeLocator for cross-file resolution.
  class RouterMountScanner
    include ExpressConstants

    # Mount-call verbs scanned for literal prefixes (`.use('/p', r)` /
    # `.route('/p', app)`). Compiled once per verb — interpolated regex
    # literals would otherwise be rebuilt (full PCRE2 compile) on every
    # scan_literal_mount_calls invocation.
    MOUNT_CALL_NAMES = %w[use route]

    # {string, backtick, identifier, array} prefix forms of `<caller>.<call>(…`.
    alias MountCallRes = Tuple(Regex, Regex, Regex, Regex)

    def self.mount_call_res(name : String) : MountCallRes
      # A JS identifier may hold `$`, a regex anchor.
      c = Regex.escape(name)
      {/(\w+)\.#{c}\s*\(\s*['"]([^'"]+)['"]\s*,\s*/,
       /(\w+)\.#{c}\s*\(\s*`([^`]+)`\s*,\s*/,
       /(\w+)\.#{c}\s*\(\s*(\w+)\s*,\s*/,
       /(\w+)\.#{c}\s*\(\s*\[([^\]]+)\]\s*,\s*/m}
    end

    USE_CALL   = /([\w$]+)\s*\.\s*use\s*\(/
    ROUTE_CALL = /([\w$]+)\s*\.\s*route\s*\(/
    @forwarder_calls = {} of String => Regex

    MOUNT_RES = MOUNT_CALL_NAMES.map { |c| {c, mount_call_res(c)} }.to_h

    # Project-local methods that forward their first parameter to `.use(…)`
    # as the mount path (see `collect_mount_forwarders`), with their regexes.
    @forwarder_res = {} of String => MountCallRes

    # Type alias for file context used in two-pass processing
    alias FileContext = NamedTuple(
      require_map: Hash(String, String),
      function_map: Hash(String, String),
      var_to_function: Hash(String, String),
      var_prefix: Hash(String, Array(String)))

    # Resolve a target once. The same mount (and its argument boundary)
    # survives every deferred placement attempt.
    private record Mount, file : String, caller : String, prefix : String, target : PrefixTarget,
      site : Noir::ExpressMiddleware::Use?, before_child : Array(String)

    # `framework` is the analyzer that owns this scan — the same Symbol its
    # route pass hands to `JSRouteExtractor.other_shared_extractor_framework?`.
    # Both Express and Hono run a scanner over *every* JS/TS file in the tree,
    # and every prefix they resolve lands in one process-wide `CodeLocator`
    # table keyed by file. Without the symbol there is no way to tell "this
    # file is mine" from "this file belongs to Koa", so a koa-router module
    # picked up a `/` mount from the Express scanner and its routes were
    # emitted a second time at the bare path.
    #
    # `hapi_file` tells the files that may register on a Hapi server; in the
    # others an unprefixed `register` belongs to another framework.
    def initialize(
      @all_files : Array(String),
      @base_paths : Array(String),
      @base_path : String,
      @logger : NoirLogger,
      @framework : Symbol = :express,
      @middleware : Noir::ExpressMiddleware? = nil,
      @hapi_file : Proc(String, Bool)? = nil,
    )
    end

    # Per importing file: local binding => the name it was imported under,
    # for renamed imports only (`const { router: usersRouter } = require(…)`,
    # `import { router as usersRouter } from …`). The prefix belongs to the
    # exported name — that is what the router's own file registers routes on.
    @import_names = Hash(String, Hash(String, String)).new

    RENAMED_IMPORT_RE = /([A-Za-z_$][\w$]*)\s*(?::|\s+as\s+)\s*([A-Za-z_$][\w$]*)/

    # Per scanned file: local binding => the names the file exports it
    # under, so a router imported by name can carry its prefix on to the
    # routers it mounts in turn.
    @export_bindings = Hash(String, Hash(String, Array(String))).new

    REEXPORT_LIST_RE   = /\bexport\s*\{([^}]*)\}\s*from\s*['"]([^'"]+)['"]/
    CJS_REEXPORT_RE    = /(?:\b([A-Za-z_$][\w$]*)\s*:|\bexports\.([A-Za-z_$][\w$]*)\s*=)\s*require\s*\(\s*['"]([^'"]+)['"]\s*\)/
    MAX_REEXPORT_DEPTH = 5

    # The locator key for `name` as exported by `file`, followed through
    # re-export barrels to the module that defines it:
    #   export { default as users } from './users.js'
    #   module.exports = { users: require('./users') }
    #   import users from './users'; export { users }
    # A barrel's routes live in the module it forwards to, so a prefix keyed
    # on the barrel would never reach them. A module default lands on the
    # file key — the key a default import of that module uses.
    private def named_export_key(file : String, name : String, depth : Int32 = 0) : Noir::LocatorKey(Array(String))
      return ExpressConstants.function_key(file, name) if depth >= MAX_REEXPORT_DEPTH
      content = read_source(file)
      return ExpressConstants.function_key(file, name) unless content.includes?("export")
      content = Noir::JSRouteExtractor.strip_js_comments(content)

      # A whole-module CommonJS forward preserves every named export.
      if forward = content.match(MODULE_REEXPORT_RE)
        if (specifier = forward[1]?) && (target = resolve_require_path(file, specifier))
          return named_export_key(target, name, depth + 1)
        end
      end

      content.scan(REEXPORT_LIST_RE) do |m|
        m[1].split(',').each do |item|
          parts = item.strip.split(/\s+as\s+/)
          next unless (parts[1]? || parts[0]) == name
          target = resolve_require_path(file, m[2])
          next unless target
          return parts[0] == "default" ? module_key(target) : named_export_key(target, parts[0], depth + 1)
        end
      end

      content.scan(CJS_REEXPORT_RE) do |m|
        next unless (m[1]? || m[2]?) == name
        target = resolve_require_path(file, m[3])
        return module_key(target) if target
      end

      Noir::JSRouteExtractor.export_bindings(content).each do |local, exported_names|
        next unless exported_names.includes?(name)
        imports = parse_imports(content, file)
        if target = imports[:require_map][local]?
          return module_key(target)
        elsif target = imports[:function_map][local]?
          return named_export_key(target, exported_name(file, local), depth + 1)
        end
      end

      ExpressConstants.function_key(file, name)
    rescue File::Error | IO::Error
      ExpressConstants.function_key(file, name)
    end

    # A module that is nothing but `module.exports = require('./app')` (or
    # `export { default } from './app'`) exports what `./app` exports, so
    # its prefix belongs on `./app`, where the routes and mounts are.
    MODULE_REEXPORT_RE = /\A\s*(?:['"]use strict['"];?\s*)?(?:module\.exports\s*=\s*require\s*\(\s*['"]([^'"]+)['"]\s*\)|export\s*\{\s*default\s*\}\s*from\s*['"]([^'"]+)['"])\s*;?\s*\z/

    private def module_key(file : String) : Noir::LocatorKey(Array(String))
      MAX_REEXPORT_DEPTH.times do
        content = read_source(file)
        break if content.bytesize > 512
        m = Noir::JSRouteExtractor.strip_js_comments(content).match(MODULE_REEXPORT_RE) || break
        file = resolve_require_path(file, m[1]? || m[2]) || break
      end
      ExpressConstants.file_key(file)
    rescue File::Error | IO::Error
      ExpressConstants.file_key(file)
    end

    private def exported_name(main_file : String, local : String) : String
      @import_names[main_file]?.try(&.[local]?) || local
    end

    # The extractor returns relative local mounts; this subsystem owns their locator keys.
    def self.store_local_mounts(file : String, mounts : Hash(String, Array(String)))
      locator = CodeLocator.instance
      mounts.each do |binding, prefixes|
        key = ExpressConstants.binding_key(Noir::PathScope.expand(file), binding)
        prefixes.each { |prefix| locator.push(key, prefix) unless locator.all(key).includes?(prefix) }
      end
    end

    # Main entry point: scan all files for router mount patterns
    def scan
      locator = CodeLocator.instance
      main_files = collect_js_files
      return scan_register_mounts(main_files, locator) if @framework.in?(:fastify, :restify, :hapi)
      seed_firebase_function_mounts(main_files, locator) if @framework == :express

      collect_mount_forwarders(main_files)

      # Global collections for two-pass processing
      file_contexts = Hash(String, FileContext).new
      global_deferred_mounts = [] of Mount

      # PASS 1: Scan all files for top-level mounts and collect nested mounts for later
      main_files.each do |main_file|
        process_file_for_mounts(main_file, locator, file_contexts, global_deferred_mounts)
      end
      scan_route_class_mounts(main_files, file_contexts, global_deferred_mounts, locator) if @framework == :express
      # Before pass 2, so a hand-off target's own nested mounts defer onto
      # the prefix it inherits; again after, for factories pass 2 placed.
      carry_factory_prefixes(main_files, locator) if @framework == :express

      # PASS 2: Process all deferred nested mounts now that all top-level mounts are known
      process_deferred_mounts(global_deferred_mounts, file_contexts, locator)
      carry_factory_prefixes(main_files, locator) if @framework == :express
      @middleware.try(&.finish)
    end

    # `app.lazyUse = function lazyUse(mountPath, requireFn) { app.use(mountPath, …) }`
    # and the arrow form: a method whose definition hands its first parameter
    # to `.use(…)` as the mount path. A call to it is a mount, read the same
    # way `.use('/p', child)` is. Read off the definition, so no wrapper name
    # is assumed.
    FORWARDER_FUNCTION_RE = /\.([A-Za-z_$][\w$]*)\s*=\s*(?:async\s+)?function\b[^(]*\(/
    FORWARDER_ARROW_RE    = /\.([A-Za-z_$][\w$]*)\s*=\s*(?:async\s+)?\(/
    FIRST_PARAM_RE        = /\A\s*([A-Za-z_$][\w$]*)\s*(?:,|\z)/
    USE_FIRST_ARG_RE      = /\.use\s*\(\s*([A-Za-z_$][\w$]*)\s*,/

    private def collect_mount_forwarders(main_files : Array(String))
      main_files.each do |file|
        content = read_source(file)
        next unless content.includes?(".use(") || content.includes?(".use (")
        content = Noir::JSRouteExtractor.strip_js_comments(content)
        {FORWARDER_FUNCTION_RE, FORWARDER_ARROW_RE}.each do |re|
          content.scan(re) do |m|
            name = m[1]
            next if MOUNT_RES.has_key?(name) || @forwarder_res.has_key?(name)
            open_paren = m.byte_end(0) - 1
            close_paren = Noir::JSLiteralScanner.find_matching_paren_at_byte(content, open_paren) || next
            param = content.byte_slice(open_paren + 1, close_paren - open_paren - 1).match(FIRST_PARAM_RE).try(&.[1]) || next
            rest = Noir::TextFile.byte_window(content, close_paren + 1, 8)
            body_start = re == FORWARDER_ARROW_RE ? rest.match(/\A\s*=>\s*\{/) : rest.match(/\A\s*\{/)
            next unless body_start
            open_brace = close_paren + body_start.byte_end(0)
            close_brace = Noir::JSLiteralScanner.find_matching_brace_at_byte(content, open_brace) || next
            body = content.byte_slice(open_brace, close_brace - open_brace + 1)
            forwards = false
            body.scan(USE_FIRST_ARG_RE) { |u| forwards = true if u[1] == param }
            next unless forwards
            @forwarder_res[name] = RouterMountScanner.mount_call_res(name)
            @logger.debug "Mount forwarder: .#{name}(path, …) => .use(path, …) (#{file})"
          end
        end
      rescue File::Error | IO::Error
      end
    end

    REGISTER_HINT      = /\.\s*register\b|\.\s*\/[*\/]/
    REGISTER_CALL_RE   = /\.\s*register\s*\(/
    REGISTER_PREFIX_RE = /\bprefix\s*:\s*(?:['"]([^'"]*)['"]|`([^`$]*)`)/
    # A `prefix` key (`prefix:`, `'prefix':`, shorthand `{ prefix }`), not
    # the word as a string value (`{ namespace: 'prefix' }`).
    REGISTER_PREFIX_KEY_RE = /\bprefix(?:['"]?\s*:|\s*[,}])/
    REGISTER_MODULE_RE     = /\A(?:await\s+)?(?:require|import)\s*\(\s*['"]([^'"]+)['"]\s*\)(?:\.default)?\z/
    REGISTER_BINDING_RE    = /\A([A-Za-z_$][\w$]*)(?:\.([A-Za-z_$][\w$]*))?\z/
    # A statement that only calls a function on one bare argument.
    DIRECT_PLUGIN_CALL_RE = /(?:^|[;{])[ \t]*(?:await\s+)?([A-Za-z_$][\w$]*)\s*\(\s*[A-Za-z_$][\w$]*\s*\)\s*(?:;|$)/m
    # A plugin written inline: `async (v1) => {`, `function (f, o, done) {`, `f => {`.
    INLINE_PLUGIN_RE = /\A\s*(?:async\s+)?(?:function\b|\([^)]*\)\s*(?::[^=]*)?=>|[A-Za-z_$][\w$]*\s*=>)/
    # restify-router: `usersRouter.applyRoutes(server, '/users')` and the
    # nested `router.add('/v1', v1Router)`.
    APPLY_ROUTES_RE = /((?:require\s*\(\s*['"][^'"]+['"]\s*\))|[A-Za-z_$][\w$]*(?:\.[A-Za-z_$][\w$]*)?)\s*\.applyRoutes\s*\(\s*[\w$.]+\s*,\s*(?:['"]([^'"]+)['"]|`([^`$]+)`)/
    RESTIFY_ADD_RE  = /\.add\s*\(\s*(?:['"]([^'"]+)['"]|`([^`$]+)`)\s*,\s*((?:require\s*\(\s*['"][^'"]+['"]\s*\))|[A-Za-z_$][\w$]*(?:\.[A-Za-z_$][\w$]*)?)\s*\)/

    # Hapi nests the prefix under `routes`, on the options or per plugin item.
    HAPI_ROUTES_PREFIX_RE = /\broutes\s*:\s*\{[^}]*?\bprefix\s*:\s*(?:['"]([^'"]+)['"]|`([^`$]+)`)/
    HAPI_PLUGIN_FIELD_RE  = /\A\s*plugin\s*:\s*(.+)\z/m
    # A Glue manifest lists its plugins as data, not `.register(` calls:
    # `registrations: [{ plugin: { register: './api' }, options: { routes } }]`
    # (Glue 4) or `register: { plugins: [{ plugin: '../lib', routes }] }`.
    GLUE_PLUGIN_LIST_RE = /\bregistrations\s*:\s*\[|\bregister\s*:\s*\{\s*plugins\s*:\s*\[/
    GLUE_PLUGIN_PATH_RE = /\A(?:\{\s*register\s*:\s*)?['"](\.{1,2}\/[^'"]*|\.{1,2})['"]/

    # Plugin/router mounts whose child lives in another file:
    #   Fastify  `<instance>.register(<plugin>, { prefix: '/p' })`
    #   Hapi     `server.register(<plugin>, { routes: { prefix: '/p' } })` and
    #            `server.register([{ plugin: <plugin>, routes: { prefix: '/p' } }])`
    #   Restify  `<router>.applyRoutes(server, '/p')`, `router.add('/p', <router>)`
    # where the child is `require('./users')`, `import('./users')` or an
    # imported binding. Every route the child file registers is served under
    # the prefix, and so is every child it mounts in turn, so the mounts form
    # a tree whose roots are the files nothing mounts. Same-file children are
    # the route extractor's job.
    private def scan_register_mounts(main_files : Array(String), locator : CodeLocator)
      edges = Hash(String, Array(PluginEdge)).new
      main_files.each do |file|
        content = read_source(file)
        next unless @framework.in?(:fastify, :hapi) ? content.matches?(REGISTER_HINT, options: Noir::TextFile::MATCH_OPTIONS) || (@framework == :hapi && content.matches?(GLUE_PLUGIN_LIST_RE)) || (@framework == :fastify && direct_plugin_calls?(content)) : content.includes?(".applyRoutes") || content.includes?(".add")
        # A test app that mounts the router under a prefix of its own is not
        # a production mount.
        next if Noir::JSRouteExtractor.test_file?(file, content)
        # Hapi does not share the route extractor: its analyzer gates files
        # by project root, and only a `routes: { prefix }` option counts.
        next if @framework != :hapi && Noir::JSRouteExtractor.other_shared_extractor_framework?(content, @framework)
        content = Noir::JSRouteExtractor.strip_js_comments(content)
        imports = nil.as(NamedTuple(require_map: Hash(String, String), function_map: Hash(String, String), var_to_function: Hash(String, String))?)

        each_plugin_mount(content, file) do |plugin, prefix, origin, direct, enclosing|
          # Fastify, Hapi: a register without a prefix still serves the child
          # under the parent's own prefix, so it is an edge of the tree too.
          next unless mount_prefix?(prefix.lchop(Noir::JSMountPrefix::UNREAD)) || prefix == Noir::JSMountPrefix::UNREAD.to_s || (prefix.empty? && @framework.in?(:fastify, :hapi))

          plugin = plugin.strip
          if direct
            # `registerUsers(server)`: only a function that routes or
            # registers on the parameter it is handed is a plugin, and only
            # its own registrations are walked under this prefix.
            imports ||= parse_imports(content, file)
            target_file = imports[:function_map][plugin]? || next
            name = exported_name(file, plugin)
            plugin_function_spans(target_file, name) || next
            (edges[Noir::PathScope.expand(file)] ||= [] of PluginEdge) << PluginEdge.new(prefix, ExpressConstants.function_key(target_file, name), target_file, origin, name)
            next
          end
          target = if module_match = plugin.match(REGISTER_MODULE_RE)
                     resolve_require_path(file, module_match[1]).try { |t| {ExpressConstants.file_key(t), t} }
                   elsif spec = plugin.match(GLUE_PLUGIN_PATH_RE)
                     # Glue resolves against `relativeTo`, conventionally the
                     # composing file's `__dirname`; a standalone manifest kept
                     # one level down (`config/manifest.js`) names paths from there.
                     # Resolve from these two directories. The `relativeTo` option is ignored.
                     (resolve_require_path(file, spec[1]) ||
                       (content.includes?(".compose(") ? nil : resolve_require_path(File.join(File.dirname(File.dirname(file)), "index.js"), spec[1])))
                       .try { |t| {ExpressConstants.file_key(t), t} }
                   elsif binding = plugin.match(REGISTER_BINDING_RE)
                     imports ||= parse_imports(content, file)
                     local, prop = binding[1], binding[2]?
                     if t = imports[:require_map][local]?
                       {prop ? named_export_key(t, prop) : ExpressConstants.file_key(t), t}
                     elsif t = imports[:function_map][local]?
                       {named_export_key(t, exported_name(file, local)), t} unless prop
                     end
                   end
          next unless target
          # `routes.register(server)` with an imported server registers
          # nothing under this file's prefix.
          next if @framework == :hapi && prefix.empty? && (@hapi_file.try(&.call(file)) == false || creates_hapi_server?(target[1]))
          # A module exporting a `fastify-plugin` wrap is registered on the
          # parent's context: only the enclosing plugins' prefix applies.
          prefix = enclosing if @framework == :fastify && skips_override?(target)
          (edges[Noir::PathScope.expand(file)] ||= [] of PluginEdge) << PluginEdge.new(prefix, target[0], target[1], origin, nil, @item_prefix || (prefix.empty? && hapi_plugin_count(file) > 1))
        end
      rescue e : File::Error | IO::Error
        @logger.debug "Error scanning #{file} for plugin mounts (#{e.class}): #{e.message}"
      end

      key_single_hapi_plugins(edges) if @framework == :hapi

      registered = edges.values.flat_map { |list| list.reject(&.scope).map(&.target) }.to_set
      # A module entered only through direct calls still runs its other
      # registrations as a root; the spans those calls walk are theirs.
      called = Hash(String, Array(Tuple(Int32, Int32))).new
      edges.each_value do |list|
        list.each do |edge|
          name = edge.scope || next
          plugin_function_spans(edge.target, name).try { |spans| (called[edge.target] ||= [] of Tuple(Int32, Int32)).concat(spans.map(&.[1])) }
        end
      end
      visited = Set(Tuple(String, String, String?)).new
      edges.each_key do |root|
        next if registered.includes?(root)
        descend_register_mounts(root, "", edges, locator, Set{root}, visited, nil, called[root]?)
      end
      return unless @framework == :hapi
      # Files that only register each other have no root to be walked from.
      walked = visited.map(&.[0]).to_set
      edges.each_key do |file|
        next if !registered.includes?(file) || walked.includes?(file)
        descend_register_mounts(file, "", edges, locator, Set{file}, visited)
        visited.each { |entry| walked << entry[0] }
      end
    end

    # Plugins that register each other in many ways multiply their prefixes.
    MAX_HAPI_PREFIXES = 64
    @hapi_prefixes = Hash(Noir::LocatorKey(Array(String)), Set(String)).new

    HAPI_SERVER_RE     = /\.\s*[sS]erver\s*\(|\bnew\s+Server\s*\(|\.\s*compose\s*\(/
    HAPI_PLUGIN_KEY_RE = /(?<![.\w$])(?<!function )(?<!: )register\s*[:(,}]/
    @hapi_servers = Hash(String, Bool).new
    @hapi_plugin_counts = Hash(String, Int32).new

    private def creates_hapi_server?(file : String) : Bool
      @hapi_servers.fetch(file) do
        content = Noir::JSRouteExtractor.strip_js_comments(read_source(file))
        @hapi_servers[file] = content.matches?(/hapi|glue/i) && content.matches?(HAPI_SERVER_RE)
      end
    end

    # Prefixes are kept per file. With several plugins in one, which of them
    # makes a registration is not followed, so it inherits nothing.
    private def hapi_plugin_count(file : String) : Int32
      return 0 unless @framework == :hapi
      @hapi_plugin_counts.fetch(file) do
        content = Noir::JSLiteralScanner.blank_literals(Noir::JSRouteExtractor.strip_js_comments(read_source(file)))
        @hapi_plugin_counts[file] = content.scan(HAPI_PLUGIN_KEY_RE).size
      end
    end

    # Hapi routes are read per file, so the prefix of a plugin imported by
    # name goes to its file when nothing in there routes outside that plugin.
    private def key_single_hapi_plugins(edges : Hash(String, Array(PluginEdge))) : Nil
      prefixed = Set(Noir::LocatorKey(Array(String))).new
      edges.each_value do |list|
        list.map! do |edge|
          key = ExpressConstants.file_key(edge.target)
          named = edge.key != key && edge.key.name.includes?(Noir::PathScope.expand(edge.target))
          named && only_hapi_plugin?(edge.target) ? edge.copy_with(key: key) : edge
        end
        list.each { |edge| prefixed << edge.key unless edge.prefix.empty? }
      end
      # The bare path of what a file of several plugins registers.
      edges.each_value(&.reject! { |edge| edge.replaces? && edge.prefix.empty? && prefixed.includes?(edge.key) })
    end

    private def only_hapi_plugin?(file : String) : Bool
      return false unless hapi_plugin_count(file) == 1
      @only_hapi_plugins.fetch(file) do
        code = Noir::JSLiteralScanner.blank_literals(Noir::JSRouteExtractor.strip_js_comments(read_source(file)))
        @only_hapi_plugins[file] = hapi_plugin_body(code).try do |open, close|
          code.scan(HAPI_ROUTE_CALL_RE).all? { |m| open < m.byte_begin(0) < close }
        end || false
      end
    end

    HAPI_ROUTE_CALL_RE = /\.\s*(?:route|register)\s*\(/
    @only_hapi_plugins = Hash(String, Bool).new

    # The byte range of the body of the file's `register(server) { … }`.
    private def hapi_plugin_body(code : String) : Tuple(Int32, Int32)?
      key = code.match(HAPI_PLUGIN_KEY_RE) || return
      head = Noir::TextFile.byte_window(code, key.byte_begin(0), 128).match(/\Aregister\s*(?::\s*(?:async\s+)?(?:function\b[^(]*)?)?\(/) || return
      params_close = Noir::JSLiteralScanner.find_matching_paren_at_byte(code, key.byte_begin(0) + head.byte_end(0) - 1) || return
      lead = Noir::TextFile.byte_window(code, params_close + 1, 256).match(/\A\s*(?::[^={};]*)?(?:=>\s*)?(?=\{)/) || return
      open = params_close + 1 + lead.byte_end(0)
      close = Noir::JSLiteralScanner.find_matching_brace_at_byte(code, open) || return
      {open, close}
    end

    # The registered value is the module's default export and that export
    # skips override (see `Noir::FastifyPluginEncapsulation`).
    private def skips_override?(target : Tuple(Noir::LocatorKey(Array(String)), String)) : Bool
      return false unless target[0] == ExpressConstants.file_key(target[1])
      content = Noir::JSRouteExtractor.strip_js_comments(read_source(target[1]))
      Noir::FastifyPluginEncapsulation.skip_override(content) == true
    rescue File::Error | IO::Error
      false
    end

    # Only a file that names Fastify (`FastifyInstance`, a `fastify` param)
    # hands its instance to a plugin by a plain call; any other module's
    # `validate(input)` would cost an import resolution per file.
    private def direct_plugin_calls?(content : String) : Bool
      content.includes?("astify") && content.matches?(DIRECT_PLUGIN_CALL_RE)
    end

    # Yields each cross-file mount site as {child expression, prefix, origin,
    # direct call, prefix of the enclosing inline plugins}.
    private def each_plugin_mount(content : String, file : String, &)
      if @framework == :fastify
        # `register(async (v1) => { v1.register(users) }, { prefix: '/api/v1' })`:
        # a register inside an inline plugin's body inherits that plugin's
        # prefix. Byte ranges of the inline plugins' arguments, each with its
        # full prefix (enclosing plugins included), in source order.
        inline_plugins = [] of Tuple(Int32, Int32, String)
        enclosing_prefix = ->(offset : Int32) do
          inline_plugins.reverse_each { |open, close, prefix| return prefix if open <= offset <= close }
          ""
        end
        code = Noir::JSLiteralScanner.blank_literals(content, preserve_template_expressions: true)
        code.scan(REGISTER_CALL_RE) do |m|
          args_start = m.byte_end(0)
          scanned = Noir::JSLiteralScanner.extract_paren_content_at_byte(content, args_start) || next
          args = scanned.content
          plugin = first_top_level_argument(args)
          options = args[plugin.size..]
          prefix_match = options.match(REGISTER_PREFIX_RE)
          prefix = prefix_match.try { |pm| pm[1]? || pm[2] } || ""
          # `{ prefix: API_PREFIX }`, `{ prefix: `${API_PREFIX}/users` }`: read
          # like an Express mount path; one still unread keeps the marker.
          if !prefix_match && options.matches?(REGISTER_PREFIX_KEY_RE)
            expression = register_prefix_expression(options) || next
            prefix = Noir::JSMountPrefix.read(expression, Noir::JSRouteExtractor.file_string_constants(file, content), content)
          end
          # Fastify adds the leading slash itself: `{ prefix: 'api/v1' }`.
          prefix = "/#{prefix}" unless prefix.empty? || prefix.lchop(Noir::JSMountPrefix::UNREAD).starts_with?('/') || prefix == Noir::JSMountPrefix::UNREAD.to_s
          enclosing = enclosing_prefix.call(args_start)
          prefix = Noir::JSMountPrefix.join(enclosing, prefix) unless enclosing.empty?
          if plugin.matches?(INLINE_PLUGIN_RE)
            inline_plugins << {args_start, scanned.end_pos, prefix} unless prefix.empty?
            next
          end
          yield plugin, prefix, args_start, false, enclosing
        end
        # `await registerUsersRouter(server)`: a plugin called directly on the
        # instance adds its routes to that instance, under its prefix.
        if direct_plugin_calls?(content)
          content.scan(DIRECT_PLUGIN_CALL_RE) do |m|
            enclosing = enclosing_prefix.call(m.byte_begin(1))
            yield m[1], enclosing, m.byte_begin(1), true, enclosing
          end
        end
      elsif @framework == :hapi
        content.scan(REGISTER_CALL_RE) do |m|
          args = extract_use_call_args(content, m.byte_end(0))
          first = first_top_level_argument(args)
          options_prefix = hapi_call_prefix(args[first.size..], file, content)
          options_prefix = nil if options_prefix == "" && !hapi_receiver?(file, content, m.byte_begin(0), args)
          first = first.strip
          items = first.starts_with?('[') && first.ends_with?(']') ? split_at_top_level_commas(first[1...-1]) : [first]
          each_hapi_plugin_item(items, options_prefix, file, content) { |plugin, prefix| yield plugin, prefix, m.byte_begin(0), false, "" }
        end
        content.scan(GLUE_PLUGIN_LIST_RE) do |m|
          open = m.end(0) - 1
          close = Noir::JSLiteralScanner.find_matching_bracket(content, open) || next
          items = split_at_top_level_commas(content[(open + 1)...close])
          each_hapi_plugin_item(items, "", file, content) { |plugin, prefix| yield plugin, prefix, m.byte_begin(0), false, "" }
        end
      else
        content.scan(APPLY_ROUTES_RE) { |m| yield m[1], m[2]? || m[3], m.byte_begin(0), false, "" }
        content.scan(RESTIFY_ADD_RE) { |m| yield m[3], m[1]? || m[2], m.byte_begin(0), false, "" }
      end
    end

    # The value expression of the `prefix` key of a register call's options
    # (the text after its plugin argument).
    private def register_prefix_expression(options : String) : String?
      open = options.index('{') || return
      close = Noir::JSLiteralScanner.find_matching_brace(options, open) || return
      Noir::TopLevelSplit.split(options[(open + 1)...close], ',', Noir::TopLevelSplit::Rules::JS_POSITIONAL_ARGS).each do |entry|
        if m = entry.match(/\A\s*['"]?prefix['"]?\s*:\s*(.+)\z/m)
          return m[1].strip
        end
      end
      nil
    end

    # `{ plugin: <x>, routes: { prefix } }` items (the prefix may also sit
    # under `options`), or a bare plugin taking the call's own prefix.
    # Nothing is yielded for one whose options are not readable here.
    private def each_hapi_plugin_item(items : Array(String), options_prefix : String?, file : String, content : String, &)
      items.each do |item|
        item = item.strip
        if item.starts_with?('{') && item.ends_with?('}')
          fields = split_at_top_level_commas(item[1...-1])
          plugin = fields.find_value { |field| field.match(HAPI_PLUGIN_FIELD_RE).try(&.[1]) }
          # The plugin's own options may hold any key; only the item's count.
          routes = fields.find(&.matches?(HAPI_ROUTES_FIELD_RE))
          prefix = hapi_literal_prefix(item) || (routes ? hapi_routes_prefix(routes, file, content) : "")
          # An item's own `routes.prefix` replaces the inherited one.
          @item_prefix = !routes.nil? && !prefix.nil? && !prefix.empty?
          prefix = options_prefix if prefix.nil? ? options_prefix.presence : prefix.empty?
        else
          plugin, prefix = item, options_prefix
        end
        yield plugin, prefix if plugin && prefix
      ensure
        @item_prefix = false
      end
    end

    @item_prefix = false

    # `container.register(Users, { useValue })`, `metrics.register(server)`:
    # other things than a server register too. Consulted where no prefix
    # tells them apart.
    private def hapi_receiver?(file : String, content : String, offset : Int32, args : String) : Bool
      return false if args.matches?(/\buse(?:Value|Class|Factory|Existing)\b/)
      from = Math.max(offset - 128, 0)
      name = content.byte_slice(from, offset - from).scrub.match(/([A-Za-z_$][\w$]*)\s*\z/).try(&.[1]) || return true
      return true if name.matches?(/server|hapi/i)
      return false if name.matches?(/container|registry|injector/i)
      @hapi_receivers.fetch({file, name}) do |key|
        escaped = Regex.escape(name)
        made = /\b(?:const|let|var)\s+(?:#{escaped}\b|\{[^}]*\b#{escaped}\b[^}]*\})[^=;]*=\s*(?:require\b|new\b(?!\s+(?:[\w$]+\.)?Server\b))|\bimport\b[^;'"]*\b#{escaped}\b[^;'"]*\bfrom\b/
        @hapi_receivers[key] = !content.matches?(made)
      end
    end

    @hapi_receivers = Hash(Tuple(String, String), Bool).new

    HAPI_ROUTES_FIELD_RE = /\A\s*routes\s*:/
    HAPI_ROUTES_KEY_RE   = /\broutes['"]?\s*(:\s*\{)?/

    # The prefix in the options after a register call's plugin argument: ""
    # when they name none, nil when they are not written out.
    private def hapi_call_prefix(rest : String, file : String, content : String) : String?
      options = rest.lchop(',').strip.rchop(',').rstrip
      return "" if options.empty?
      return unless options.starts_with?('{')
      hapi_routes_prefix(options, file, content)
    end

    private def hapi_literal_prefix(text : String) : String?
      text.match(HAPI_ROUTES_PREFIX_RE).try { |m| m[1]? || m[2] }
    end

    @hapi_constants = Hash(String, Hash(String, String)).new

    private def hapi_routes_prefix(text : String, file : String, content : String) : String?
      hapi_literal_prefix(text).try { |literal| return literal }
      code = Noir::JSLiteralScanner.blank_literals(text)
      routes = code.match(HAPI_ROUTES_KEY_RE)
      return code.includes?("...") ? nil : "" unless routes
      return unless routes[1]?
      rest = text[(routes.end(0) - 1)..]
      close = Noir::JSLiteralScanner.find_matching_brace(rest, 0) || return
      rest = rest[0..close]
      return rest.includes?("...") ? nil : "" unless rest.matches?(REGISTER_PREFIX_KEY_RE)
      expression = register_prefix_expression(rest) || return
      constants = @hapi_constants[file] ||= Noir::JSRouteExtractor.file_string_constants(file, content)
      constants[expression]? || Noir::JSMountPrefix.read(expression, constants, content)
    end

    private def descend_register_mounts(file : String, parent : String,
                                        edges : Hash(String, Array(PluginEdge)),
                                        locator : CodeLocator, on_path : Set(String),
                                        visited : Set(Tuple(String, String, String?)),
                                        scope : Array(Tuple(Int32, Int32))? = nil,
                                        excluded : Array(Tuple(Int32, Int32))? = nil)
      edges[file]?.try &.each do |edge|
        # Entered through a directly called function: that function's own
        # registrations (and its same-file helpers'), not every plugin its
        # module mounts.
        next if scope && scope.none? { |from, to| from <= edge.origin <= to }
        next if excluded && excluded.any? { |from, to| from <= edge.origin <= to }
        target = edge.target
        next if on_path.includes?(target)
        combined = if edge.replaces?
                     edge.prefix
                   else
                     edge.prefix.empty? ? parent : Noir::JSMountPrefix.join(parent, edge.prefix)
                   end
        if @framework == :hapi
          seen = @hapi_prefixes[edge.key] ||= Set(String).new
          next if seen.size >= MAX_HAPI_PREFIXES && !seen.includes?(combined)
          seen << combined
        end
        # "" too: a plugin also registered unprefixed at the root keeps its
        # root URL next to the prefixes it inherits elsewhere. Pushed before
        # the memo: two named exports of one file are two keys.
        push_prefix_to_locator(locator, edge.key, combined, "Mapped plugin mount prefix: #{target} => #{combined}")
        # A file's own mounts walked once under a prefix are not walked
        # again: plugins registered from several parents would otherwise fan
        # out exponentially.
        next unless visited.add?({target, combined, edge.scope})
        on_path << target
        inner = edge.scope.try { |name| plugin_function_spans(target, name) }
        # A same-file helper the plugin hands its instance to registers on
        # the same instance: its own routes take the prefix too.
        inner.try &.each do |helper, _|
          next if helper == edge.scope
          push_prefix_to_locator(locator, ExpressConstants.function_key(target, helper), combined, "Mapped plugin helper prefix: #{target}:#{helper} => #{combined}")
        end
        descend_register_mounts(target, combined, edges, locator, on_path, visited, inner.try(&.map(&.[1])))
        on_path.delete(target)
      end
    end

    # A cross-file plugin mount: `prefix` from the register site at byte
    # `origin` of the mounting file. `scope` names the function a direct
    # call (`registerUsers(server)`) entered, nil for a `register(...)`.
    # `replaces`: the prefix stands in place of the parent's.
    record PluginEdge, prefix : String, key : Noir::LocatorKey(Array(String)), target : String, origin : Int32, scope : String?, replaces : Bool = false do
      def replaces? : Bool
        replaces
      end
    end

    # `const name = async (server) => { … }` / `function name(server) { … }`
    # in `file`, as the byte range of its body, when the body routes on,
    # registers on, or hands on its first parameter (`server.route(`,
    # `server.register(`, `registerUsers(server)`). Offsets index the
    # comment-stripped source, as edge origins do.
    PLUGIN_USE_OF_PARAM = ->(param : String) { /(?<![\w$.])#{Regex.escape(param)}\s*\.\s*(?:register|route|get|post|put|patch|delete|del|head|options|all)\s*[<(]|(?<![\w$.])[A-Za-z_$][\w$]*\s*\(\s*#{Regex.escape(param)}\s*[,)]/ }
    # `registerLocal(server)` inside a plugin's body: a same-file function
    # handed the plugin's instance.
    HANDED_PARAM_CALL = ->(param : String) { /(?<![\w$.])([A-Za-z_$][\w$]*)\s*\(\s*#{Regex.escape(param)}\s*[,)]/ }
    @plugin_function_spans = Hash(Tuple(String, String), Array(Tuple(String, Tuple(Int32, Int32)))?).new

    # The body spans of plugin function `name` in `file` and of the same-file
    # functions it hands its instance to, transitively, each with its name;
    # nil when `name` is no plugin (see `find_function_body`).
    private def plugin_function_spans(file : String, name : String) : Array(Tuple(String, Tuple(Int32, Int32)))?
      key = {file, name}
      return @plugin_function_spans[key] if @plugin_function_spans.has_key?(key)
      @plugin_function_spans[key] = collect_plugin_function_spans(file, name)
    end

    private def collect_plugin_function_spans(file : String, name : String) : Array(Tuple(String, Tuple(Int32, Int32)))?
      content = Noir::JSRouteExtractor.strip_js_comments(read_source(file))
      first = find_function_body(content, name) || return
      return unless content.byte_slice(first[0], first[1] - first[0] + 1).matches?(PLUGIN_USE_OF_PARAM.call(first[2]))
      spans = [{name, {first[0], first[1]}}]
      queue = [first]
      seen = Set{name}
      while body = queue.shift?
        content.byte_slice(body[0], body[1] - body[0] + 1).scan(HANDED_PARAM_CALL.call(body[2])) do |m|
          helper = m[1]
          next unless seen.add?(helper)
          found = find_function_body(content, helper) || next
          spans << {helper, {found[0], found[1]}}
          queue << found
        end
      end
      spans
    rescue File::Error | IO::Error
      nil
    end

    # `const name = async (server) => { … }` / `function name(server) { … }`:
    # its body's `{`, matching `}` and first parameter. A `{` counts only
    # right after `=>` (or a function's `)`), past a return-type annotation;
    # an expression body (`(s) => s.user`) has none.
    private def find_function_body(content : String, name : String) : Tuple(Int32, Int32, String)?
      escaped = Regex.escape(name)
      arrow = true
      head = content.match(/\b(?:const|let|var)\s+#{escaped}\s*(?::[^=]+)?=\s*(?:async\s+)?(\()\s*([A-Za-z_$][\w$]*)/)
      unless head
        arrow = false
        head = content.match(/\b(?:const|let|var)\s+#{escaped}\s*(?::[^=]+)?=\s*(?:async\s+)?function\b[^(]*(\()\s*([A-Za-z_$][\w$]*)/) ||
               content.match(/\bfunction\s+#{escaped}\s*(\()\s*([A-Za-z_$][\w$]*)/) || return
      end
      function_body_after(content, head, arrow)
    end

    # The body `{`, matching `}` and first parameter of the function whose
    # parameter list opens at `head`'s first group.
    private def function_body_after(content : String, head : Regex::MatchData, arrow : Bool) : Tuple(Int32, Int32, String)?
      params_close = Noir::JSLiteralScanner.find_matching_paren_at_byte(content, head.byte_begin(1)) || return
      rest = Noir::TextFile.byte_window(content, params_close + 1, 256)
      lead = rest.match(arrow ? ARROW_BODY_START : FUNCTION_BODY_START) || return
      open = params_close + 1 + lead.byte_end(0)
      close = Noir::JSLiteralScanner.find_matching_brace_at_byte(content, open) || return
      {open, close, head[2]}
    end

    ARROW_BODY_START    = /\A\s*(?::[^={};]*)?=>\s*(?=\{)/
    FUNCTION_BODY_START = /\A\s*(?::[^={};]*)?(?=\{)/

    # `app.use('/api', routes(router))` with `routes/index.js` being
    # `module.exports = (router) => { users(router); require('./notes')(router) }`:
    # the module's prefix is the router's, so a module whose exported
    # function the factory hands that router to, and which routes on it,
    # is served under the same prefixes. Followed transitively; a target
    # is re-queued only when it gains a prefix, so a require cycle ends.
    # Only default exports are resolved. Named factory exports are skipped.
    DEFAULT_EXPORT_ARROW_RE    = /(?:\bmodule\s*\.\s*exports\s*=|\bexport\s+default)\s*(?:async\s+)?(\()\s*([A-Za-z_$][\w$]*)/
    DEFAULT_EXPORT_FUNCTION_RE = /(?:\bmodule\s*\.\s*exports\s*=|\bexport\s+default)\s*(?:async\s+)?function\b[^(]*(\()\s*([A-Za-z_$][\w$]*)/
    HANDED_REQUIRE_CALL        = ->(param : String) { /\brequire\s*\(\s*['"]([^'"]+)['"]\s*\)\s*\(\s*#{Regex.escape(param)}\s*[,)]/ }
    @factory_targets = Hash(String, Array(String)).new

    private def carry_factory_prefixes(main_files : Array(String), locator : CodeLocator)
      queue = Deque(String).new(main_files.map { |file| Noir::PathScope.expand(file) })
      while file = queue.shift?
        prefixes = locator.all(ExpressConstants.file_key(file))
        next if prefixes.empty?
        factory_targets(file).each do |target|
          key = ExpressConstants.file_key(target)
          grew = false
          prefixes.each do |prefix|
            @middleware.try &.carry(ExpressConstants.file_key(file).name, key.name, prefix)
            next if locator.all(key).includes?(prefix)
            push_prefix_to_locator(locator, key, prefix, "Mapped factory hand-off prefix: #{file} -> #{target} => #{prefix}")
            grew = true
          end
          queue << target if grew
        end
      end
    end

    # Modules whose default-exported function `file`'s default-exported
    # function hands its first parameter to, when that function routes on
    # (or hands on) the parameter it receives.
    private def factory_targets(file : String) : Array(String)
      @factory_targets[file] ||= begin
        targets = [] of String
        if body = default_export_body(file)
          content, open, close, param = body
          span = content.byte_slice(open, close - open + 1)
          imports = parse_imports(content, file)
          span.scan(HANDED_PARAM_CALL.call(param)) { |m| (target = imports[:require_map][m[1]]?) && targets << target }
          span.scan(HANDED_REQUIRE_CALL.call(param)) { |m| resolve_require_path(file, m[1]).try { |target| targets << target } }
          targets.select! do |target|
            next false if target == file
            inner = default_export_body(target) || next false
            inner[0].byte_slice(inner[1], inner[2] - inner[1] + 1).matches?(PLUGIN_USE_OF_PARAM.call(inner[3]))
          end
        end
        targets.uniq
      end
    end

    private def default_export_body(file : String) : Tuple(String, Int32, Int32, String)?
      content = read_source(file)
      return unless content.includes?("exports") || content.includes?("export default")
      content = Noir::JSRouteExtractor.strip_js_comments(content)
      found = content.match(DEFAULT_EXPORT_ARROW_RE).try { |head| function_body_after(content, head, true) } ||
              content.match(DEFAULT_EXPORT_FUNCTION_RE).try { |head| function_body_after(content, head, false) } || return
      {content, found[0], found[1], found[2]}
    rescue File::Error | IO::Error
      nil
    end

    # The handler is the last argument: `onRequest(app)` / `onRequest({ region }, app)`.
    FIREBASE_APP_HANDLER = /(?:\A|,)\s*([A-Za-z_$][\w$]*)\s*\z/

    # `exports.api = functions.https.onRequest(app)` serves the Express `app`
    # under `/api`, the function's name. The app is defined in this file or
    # imported into it (`const app = require("./app")`).
    private def seed_firebase_function_mounts(main_files : Array(String), locator : CodeLocator)
      main_files.each do |file|
        content = read_source(file)
        apps = Noir::FirebaseFunctionsExtractor.extract(content).compact_map do |trigger|
          next unless trigger.kind == "onRequest"
          trigger.args.match(FIREBASE_APP_HANDLER).try { |m| {trigger.name, m[1]} }
        end
        # A prefix applies to all apps in the file.
        next unless apps.size == 1

        name, app = apps.first
        escaped = Regex.escape(app)
        spec = content.match(/\b#{escaped}\b[^=;\n]*=\s*require\s*\(\s*['"]([^'"]+)['"]/) ||
               content.match(/\bimport\s+(?:#{escaped}|\{[^}]*\b#{escaped}\b[^}]*\})\s+from\s+['"]([^'"]+)['"]/)
        target = spec.try { |m| resolve_require_path(file, m[1]) } || file
        push_prefix_to_locator(locator, ExpressConstants.file_key(Noir::PathScope.expand(target)), "/#{name}",
          "Firebase function mount: /#{name} -> #{target}")
      rescue e
        @logger.debug "Firebase function mount scan failed for #{file}: #{e.message}"
      end
    end

    # Comments are stripped after this gate, so only require the
    # member name, not an immediately adjacent opening parenthesis.
    MOUNT_HINT        = /\.\s*(?:all|use|route)\b|\.\s*\/[*\/]/
    MIDDLEWARE_ALL_RE = /\b(?!Promise\s*\.)([\w$]+)\s*\.\s*all\s*\(/

    # Process a single file for router mounts
    private def process_file_for_mounts(
      main_file : String,
      locator : CodeLocator,
      file_contexts : Hash(String, FileContext),
      global_deferred_mounts : Array(Mount),
    )
      content = read_source(main_file)

      # Cheap pre-filter: every code path in this scanner is downstream
      # of a `.use(...)` or `.route(...)` call (literal mount, no-prefix
      # mount, the `defaultRoutes.forEach(... router.use(...))`
      # config-array form, plus Hono-style `app.route('/api', child)`
      # mounts). Substring-checking once skips the imports parse + three
      # full-content regex scans on the vast majority of files in a large
      # codebase (tests, helpers, UI components, fixtures), which contain
      # no router mounts at all.
      return unless content.matches?(MOUNT_HINT, options: Noir::TextFile::MATCH_OPTIONS) ||
                    @forwarder_res.each_key.any? { |name| content.includes?(".#{name}(") }
      # A file that imports a *different* shared-extractor framework is not
      # ours to mount. Its own analyzer resolves its prefixes (koa.cr's
      # `resolve_koa_mount_prefixes`, oak.cr's equivalent) and writes them to
      # the same locator table this scanner writes to, so processing it here
      # does not merely waste work — it adds a competing prefix. The route
      # pass already refuses these files (`other_shared_extractor_framework?`
      # guards every `extract_routes` call); the mount pass has to refuse them
      # for the same reason, or the prefix it invents resurfaces as a whole
      # second copy of the other framework's routes.
      return if Noir::JSRouteExtractor.other_shared_extractor_framework?(content, @framework)

      # A test app that mounts the router under a prefix of its own (or none)
      # adds a phantom prefixed copy of every production route.
      return if Noir::JSRouteExtractor.test_file?(main_file, content)
      # The mount scans are regexes over call arguments: a comment in
      # `.use(/* x */ '/api', router)` must not hide the prefix, and a
      # commented-out mount must not add one. Lines and columns are kept.
      content = Noir::JSRouteExtractor.strip_js_comments(content)

      # Search only executable receivers. Keep the source for the path
      # and module arguments at the same byte offsets.
      code = Noir::JSLiteralScanner.blank_literals(content, preserve_template_expressions: true)

      # Promise.all is common in UI code. It passes the raw call gate but
      # never registers middleware. Check the same receiver the .all pass
      # reads, after blanking comments that may separate a receiver and dot.
      return unless code.matches?(/\.\s*(?:use|route)\s*\(/) ||
                    code.matches?(MIDDLEWARE_ALL_RE) ||
                    @forwarder_res.each_key.any? { |name| content.includes?(".#{name}(") }

      deferred_start = global_deferred_mounts.size
      # Parse imports
      @export_bindings[main_file] = Noir::JSRouteExtractor.export_bindings(content)
      imports = parse_imports(content, main_file, code)
      require_map = imports[:require_map]
      function_map = imports[:function_map]
      var_to_function = imports[:var_to_function]
      prefix_constants = extract_string_constants(content)
      prefix_constants.merge!(mount_constants(main_file, content)) if @framework.in?(:express, :hono)
      # `const { API_PATH } = require('./paths')`: the module's own constant.
      function_map.each do |name, file|
        next if prefix_constants.has_key?(name)
        value = module_string_constants(file)[name]?
        prefix_constants[name] = value if value
      end

      if middleware = @middleware
        code.scan(MIDDLEWARE_ALL_RE) do |match|
          args = split_at_top_level_commas(extract_use_call_args(content, match.byte_end(0)))
          next if args.size < 2
          first = args.shift
          express_mount_prefixes(first, prefix_constants, content, main_file).each do |prefix|
            middleware.register(Noir::ExpressMiddleware::Use.new(Noir::PathScope.expand(main_file), match[1], match.byte_begin(0), prefix, args, "all", Noir::ExpressMiddleware.literal_scope(first, prefix)))
          end
        end
      end

      # Store arrays of prefixes per router variable to support multi-mount scenarios
      var_prefix = Hash(String, Array(String)).new { |h, k| h[k] = [] of String }

      # Scan for mount calls with explicit path prefixes. Express-style
      # `.use('/prefix', router)` and Hono-style `.route('/prefix', childApp)`
      # both contribute cross-file prefixes to the same locator table.
      scan_literal_mount_calls(content, code, "use", main_file, locator,
        require_map, function_map, var_to_function, var_prefix, global_deferred_mounts, prefix_constants)
      scan_literal_mount_calls(content, code, "route", main_file, locator,
        require_map, function_map, var_to_function, var_prefix, global_deferred_mounts, prefix_constants)
      @forwarder_res.each_key do |name|
        next unless content.includes?(".#{name}(")
        scan_literal_mount_calls(content, code, name, main_file, locator,
          require_map, function_map, var_to_function, var_prefix, global_deferred_mounts, prefix_constants)
      end

      # Prefixed chain links first, like the literal scans above: a path-less
      # `api.use(x)` resolves through the prefix they give `api`.
      scan_chained_router_mounts(content, main_file, locator, require_map, function_map,
        var_to_function, var_prefix, global_deferred_mounts, prefix_constants, with_prefix: true)

      # Scan for .use(router) patterns where prefix is omitted (defaults to '/')
      # The negative lookahead `(?!\s*['"])` prevents matching calls that have a
      # string literal as the first argument, avoiding double processing with the above scan.
      use_call = @framework == :express ? USE_CALL : /(\w+)\.use\s*\(/
      code.scan(use_call) do |m|
        next unless m.size >= 2

        caller = m[1]
        prefix = "/"
        # Position scanner to start right after the opening parenthesis
        match_end = m.byte_end(0)
        args = extract_use_call_args(content, match_end)
        next if explicit_mount_prefix_args?(args, prefix_constants) && !Noir::JSRouteExtractor.mount_middleware?(first_top_level_argument(args), content, main_file)

        process_use_call(content, match_end, caller, prefix, main_file, locator,
          require_map, function_map, var_to_function, var_prefix, global_deferred_mounts, path_scoped: false)
      end

      scan_chained_router_mounts(content, main_file, locator, require_map, function_map,
        var_to_function, var_prefix, global_deferred_mounts, prefix_constants, with_prefix: false)

      # Scan for route-config-array + forEach iteration:
      #   const defaultRoutes = [
      #     { path: '/auth', route: authRoute },
      #     { path: '/users', route: userRoute },
      #   ];
      #   defaultRoutes.forEach((r) => router.use(r.path, r.route));
      #
      # Each array entry acts like a literal `router.use('/path', routeVar)`
      # call, so feed them through the same store_*_mount machinery.
      scan_config_array_mounts(content, main_file, locator,
        require_map, function_map, var_to_function, var_prefix, global_deferred_mounts)

      # Hono sub-app mount `.route('/prefix', ChildApp)`. Unlike the
      # `.use('/p', r)` scans above this needs no named caller — Hono
      # commonly mounts on an anonymous fluent chain
      # (`export default new Hono().use(...).route('/api', TodoAPI)`), so
      # bind on the call itself. A two-argument `.route('/prefix', Ident)`
      # is unambiguously a mount (Express's `.route('/path')` takes a
      # single arg), and an imported `Ident` resolves to the child file
      # whose routes inherit the prefix. Same-file local children
      # (`const book = new Hono()`) aren't in require/function maps and are
      # handled by the parser's first-pass `.route(...)` scan instead.
      scan_hono_route_mounts(content, code, main_file, locator, require_map, function_map)

      # Only deferred placements need this file's imports and local prefixes
      # again. Immediate placements have already consumed them.
      if global_deferred_mounts.size == deferred_start && !(@framework == :express && Noir::ExpressRouteClassMounts.candidate?(content))
        @export_bindings.delete(main_file)
        return
      end
      file_contexts[main_file] = {
        require_map:     require_map,
        function_map:    function_map,
        var_to_function: var_to_function,
        var_prefix:      var_prefix,
      }
    rescue e : File::NotFoundError | File::Error | IO::Error
      @logger.debug "Error scanning #{main_file} for router mounts (#{e.class}): #{e.message}"
    end

    # Process a single .use() call
    private def process_use_call(
      content : String,
      match_end : Int32,
      caller : String,
      prefix : String,
      main_file : String,
      locator : CodeLocator,
      require_map : Hash(String, String),
      function_map : Hash(String, String),
      var_to_function : Hash(String, String),
      var_prefix : Hash(String, Array(String)),
      global_deferred_mounts : Array(Mount),
      path_scoped : Bool = true,
      written : String? = nil,
      register_scope : Bool = true,
    )
      # Extract arguments with literal-aware scanning
      args = extract_use_call_args(content, match_end)

      site = if middleware = @middleware
               steps = split_at_top_level_commas(args).reject(&.blank?)
               use = Noir::ExpressMiddleware::Use.new(Noir::PathScope.expand(main_file), caller, match_end, path_scoped ? prefix : nil, steps, written: written)
               middleware.register(use) if register_scope
               use
             end

      # Extract router reference from args
      ref = extract_router_reference(args, require_map, function_map, var_to_function)
      router_var = ref[:router_var]
      router_file_direct = ref[:router_file_direct]

      return unless router_var || router_file_direct

      # `app.use('/p', usersRouter, postsRouter)` / `app.use('/p', [a, b])`:
      # every imported router of the call is mounted.
      routers = [router_var]
      routers.concat(other_imported_routers(args, router_var, require_map, function_map)) if router_var && !router_file_direct
      routers.each do |mounted|
        target = router_prefix_target(mounted, router_file_direct, main_file, require_map, function_map, var_to_function)
        next unless target
        steps = site.try(&.before_child(router_file_direct || mounted, router_file_direct)) || [] of String
        mount = Mount.new(main_file, caller, prefix, target, site, steps)
        context = {require_map: require_map, function_map: function_map, var_to_function: var_to_function, var_prefix: var_prefix}
        global_deferred_mounts << mount unless place_if_known(mount, context, locator)
      end
    end

    # The identifiers of a `.use(...)` call other than `chosen` that are
    # imported from a file declaring routes.
    private def other_imported_routers(args : String, chosen : String, require_map : Hash(String, String), function_map : Hash(String, String)) : Array(String)
      routers = [] of String
      args.gsub(/'[^']*'|"[^"]*"|`[^`]*`/, "").scan(/(?<![.\w$])([A-Za-z_$][\w$]*)(?![\w$]|\s*[(.\[])/) do |m|
        name = m[1]
        next if name == chosen || routers.includes?(name)
        file = require_map[name]? || function_map[name]?
        routers << name if file && file_has_routes?(file)
      end
      routers
    end

    # `const api = Router()\n  .use(items)` and `export default
    # Router().use('/api', api)`: the `.use(` links of a chain on a fresh
    # router have no `name.` in front of them for the scans above. The
    # chain's head names the caller: the bound variable, or, for an
    # `export default` chain, the module itself ("" falls back to the
    # file's own prefix).
    CHAINED_ROUTER_HEAD_RE = /(?:\b(?:const|let|var)\s+([A-Za-z_$][\w$]*)\s*=\s*|\bexport\s+default\s+)(?:new\s+)?(?:express\s*\.\s*)?Router\s*\((?:[^()]|\([^()]*\))*\)(?=\s*\.use\s*\()/
    CHAINED_USE_RE         = /\G\s*\.use\s*\(/

    private def scan_chained_router_mounts(
      content : String,
      main_file : String,
      locator : CodeLocator,
      require_map : Hash(String, String),
      function_map : Hash(String, String),
      var_to_function : Hash(String, String),
      var_prefix : Hash(String, Array(String)),
      global_deferred_mounts : Array(Mount),
      prefix_constants : Hash(String, String),
      with_prefix : Bool,
    )
      return unless content.includes?("Router(")
      content.scan(CHAINED_ROUTER_HEAD_RE) do |m|
        caller = m[1]? || ""
        pos = m.byte_end(0)
        while link = CHAINED_USE_RE.match_at_byte_index(content, pos)
          args_start = link.byte_end(0)
          args = extract_use_call_args(content, args_start)
          first = first_top_level_argument(args)
          has_prefix = explicit_mount_prefix_args?(args, prefix_constants) &&
                       !(@framework == :express && Noir::JSRouteExtractor.mount_middleware?(first, content, main_file))
          prefixes = if has_prefix
                       (@framework == :express ? express_mount_prefixes(first, prefix_constants, content, main_file) : extract_mount_prefixes_from_array(first, prefix_constants))
                     else
                       [] of String
                     end
          if with_prefix
            prefixes.each do |prefix|
              process_use_call(content, args_start + first.bytesize + 1, caller, prefix, main_file, locator,
                require_map, function_map, var_to_function, var_prefix, global_deferred_mounts)
            end
          elsif !has_prefix
            process_use_call(content, args_start, caller, "/", main_file, locator,
              require_map, function_map, var_to_function, var_prefix, global_deferred_mounts, path_scoped: false)
          end
          pos = args_start + args.bytesize + 1
        end
      end
    end

    private def scan_literal_mount_calls(
      content : String,
      code : String,
      call_name : String,
      main_file : String,
      locator : CodeLocator,
      require_map : Hash(String, String),
      function_map : Hash(String, String),
      var_to_function : Hash(String, String),
      var_prefix : Hash(String, Array(String)),
      global_deferred_mounts : Array(Mount),
      prefix_constants : Hash(String, String),
    )
      if (@framework == :express && call_name != "route") || (@framework == :hono && call_name == "route")
        pattern = case call_name
                  when "use"   then USE_CALL
                  when "route" then ROUTE_CALL
                  else              @forwarder_calls[call_name] ||= /([\w$]+)\s*\.\s*#{Regex.escape(call_name)}\s*\(/
                  end
        code.scan(pattern) do |m|
          args = extract_use_call_args(content, m.byte_end(0))
          first = first_top_level_argument(args)
          next unless @framework == :hono ? first.bytesize < args.bytesize : explicit_mount_prefix_args?(args, prefix_constants)
          next if @framework == :express && Noir::JSRouteExtractor.mount_middleware?(first, content, main_file)
          prefixes = express_mount_prefixes(first, prefix_constants, content, main_file)
          prefixes.each do |prefix|
            process_use_call(content, m.byte_end(0) + first.bytesize + 1, m[1], prefix, main_file, locator,
              require_map, function_map, var_to_function, var_prefix, global_deferred_mounts,
              written: Noir::ExpressMiddleware.literal_scope(first, prefix), register_scope: call_name == "use")
          end
        end
        return
      end

      string_re, backtick_re, ident_re, array_re = MOUNT_RES[call_name]? || @forwarder_res[call_name]
      content.scan(string_re) do |m|
        next if code.byte_at(m.byte_begin(0)) == ' '.ord
        next unless m.size >= 3

        caller = m[1]
        prefix = m[2]
        match_end = m.byte_end(0)

        process_use_call(content, match_end, caller, prefix, main_file, locator,
          require_map, function_map, var_to_function, var_prefix, global_deferred_mounts, register_scope: call_name == "use")
      end

      content.scan(backtick_re) do |m|
        next if code.byte_at(m.byte_begin(0)) == ' '.ord
        next unless m.size >= 3

        caller = m[1]
        # `/${rootPath}`: known constants are substituted; an unknown one
        # stays a placeholder segment rather than dropping the mount.
        prefix = Noir::JSRouteExtractor.resolve_mount_template(m[2], main_file, content)
        next unless mount_prefix?(prefix)
        match_end = m.byte_end(0)

        process_use_call(content, match_end, caller, prefix, main_file, locator,
          require_map, function_map, var_to_function, var_prefix, global_deferred_mounts, register_scope: call_name == "use")
      end

      content.scan(ident_re) do |m|
        next if code.byte_at(m.byte_begin(0)) == ' '.ord
        next unless m.size >= 3

        prefix = prefix_constants[m[2]]?
        next unless prefix

        caller = m[1]
        match_end = m.byte_end(0)

        process_use_call(content, match_end, caller, prefix, main_file, locator,
          require_map, function_map, var_to_function, var_prefix, global_deferred_mounts, register_scope: call_name == "use")
      end

      content.scan(array_re) do |m|
        next if code.byte_at(m.byte_begin(0)) == ' '.ord
        next unless m.size >= 3

        caller = m[1]
        prefixes = extract_mount_prefixes_from_array(m[2], prefix_constants)
        next if prefixes.empty?

        match_end = m.byte_end(0)
        prefixes.each do |prefix|
          process_use_call(content, match_end, caller, prefix, main_file, locator,
            require_map, function_map, var_to_function, var_prefix, global_deferred_mounts, register_scope: call_name == "use")
        end
      end
    end

    @mount_constants = {} of String => Hash(String, String)

    private def mount_constants(file, content)
      @mount_constants[file] ||= Noir::JSRouteExtractor.file_string_constants(file, content, true)
    end

    private def express_mount_prefixes(first : String, constants : Hash(String, String), content : String, file : String) : Array(String)
      expression = first.strip
      return extract_mount_prefixes_from_array(first, constants) if expression.starts_with?('[')
      previous = expression.starts_with?('`') && expression.ends_with?('`') ? Noir::JSRouteExtractor.resolve_mount_template(expression[1...-1], file, content) : nil
      [Noir::JSMountPrefix.read(expression, mount_constants(file, content), content, previous, legacy_constants: constants)]
    end

    private def extract_string_constants(content : String) : Hash(String, String)
      constants = Hash(String, String).new
      content.scan(/(?:const|let|var)\s+(\w+)\s*=\s*['"]([^'"]+)['"]/) do |m|
        next unless m.size >= 3
        value = m[2]
        constants[m[1]] = value if mount_prefix?(value)
      end
      content.scan(/(?:const|let|var)\s+(\w+)\s*=\s*`([^`$]+)`/) do |m|
        next unless m.size >= 3
        value = m[2]
        constants[m[1]] = value if mount_prefix?(value)
      end
      constants
    end

    @module_constants = Hash(String, Hash(String, String)).new

    private def module_string_constants(file : String) : Hash(String, String)
      @module_constants[file] ||= begin
        extract_string_constants(Noir::JSRouteExtractor.strip_js_comments(read_source(file)))
      rescue File::Error | IO::Error
        Hash(String, String).new
      end
    end

    private def extract_mount_prefixes_from_array(body : String, constants : Hash(String, String)) : Array(String)
      prefixes = [] of String
      body.scan(/['"]([^'"]+)['"]|`([^`$]+)`|\b(\w+)\b/) do |m|
        value = m[1]? || m[2]?
        if value.nil?
          identifier = m[3]?
          value = constants[identifier]? if identifier
        end
        next unless value && mount_prefix?(value)
        prefixes << value unless prefixes.includes?(value)
      end
      prefixes
    end

    private def mount_prefix?(value : String) : Bool
      value.starts_with?("/") || value == "*"
    end

    private def explicit_mount_prefix_args?(args : String, constants : Hash(String, String)) : Bool
      first_arg = first_top_level_argument(args).strip
      return false if first_arg.empty?
      return true if first_arg.starts_with?("'") || first_arg.starts_with?("\"") || first_arg.starts_with?("`")
      return true if first_arg.starts_with?("[") && !extract_mount_prefixes_from_array(first_arg, constants).empty?

      if first_arg =~ /\A(\w+)\z/
        return true if constants.has_key?($1)
        return @framework == :express && args.bytesize > first_top_level_argument(args).bytesize
      end

      @framework == :express && args.bytesize > first_top_level_argument(args).bytesize &&
        !first_arg.matches?(/\A(?:async\s+)?(?:function\b|\([^)]*\)\s*=>|[\w$]+\s*=>)/)
    end

    private def first_top_level_argument(args : String) : String
      depth = 0
      quote = nil.as(Char?)
      escaped = false
      args.each_char_with_index do |char, index|
        if quote
          if escaped
            escaped = false
          elsif char == '\\'
            escaped = true
          elsif char == quote
            quote = nil
          end
          next
        end

        case char
        when '\'', '"', '`'
          quote = char
        when '(', '[', '{'
          depth += 1
        when ')', ']', '}'
          depth -= 1 if depth > 0
        when ','
          return args[0...index] if depth == 0
        end
      end

      args
    end

    # Detect mounts synthesized from a config array iterated via forEach/map,
    # e.g.
    #   const defaultRoutes = [
    #     { path: '/auth', route: authRoute },
    #     { path: '/users', route: userRoute },
    #   ];
    #   defaultRoutes.forEach((r) => router.use(r.path, r.route));
    #
    # Resolves the array declaration locally (same file), then yields each
    # entry into the same prefix placement path
    # the explicit scans use.
    private def scan_config_array_mounts(
      content : String,
      main_file : String,
      locator : CodeLocator,
      require_map : Hash(String, String),
      function_map : Hash(String, String),
      var_to_function : Hash(String, String),
      var_prefix : Hash(String, Array(String)),
      global_deferred_mounts : Array(Mount),
    )
      # ARRAY.forEach(...=> CALLER.use(<param>.path, <param>.route) ...)
      # Also matches `.map(...)` for the rare case someone uses it for side effects.
      pattern = /(\w+)\s*\.\s*(?:forEach|map)\s*\(\s*(?:async\s+)?(?:\(\s*\w+(?:\s*,\s*\w+)?\s*\)|\w+)\s*=>\s*\{?\s*(\w+)\s*\.\s*use\s*\(\s*\w+\s*\.\s*path\s*,\s*\w+\s*\.\s*route\s*\)/

      content.scan(pattern) do |m|
        next unless m.size >= 3
        array_name = m[1]
        caller = m[2]

        extract_route_config_array(content, array_name).each do |entry|
          prefix, router_identifier = entry
          next if prefix.empty? || router_identifier.empty?

          # Identifiers can arrive via three different import/assignment
          # shapes; match the lookup set `extract_router_reference` uses
          # for literal `.use(…)` calls so destructured imports
          # (`const { foo } = require('./bar')`) and factory-returned
          # routers (`const router = makeRouter()`) also resolve.
          router_var : String? = nil
          if require_map.has_key?(router_identifier) ||
             function_map.has_key?(router_identifier) ||
             var_to_function.has_key?(router_identifier)
            router_var = router_identifier
          end
          next unless router_var
          target = router_prefix_target(router_var, nil, main_file, require_map, function_map, var_to_function)
          next unless target
          site = Noir::ExpressMiddleware::Use.new(Noir::PathScope.expand(main_file), caller, m.byte_begin(0), prefix, [] of String) if @middleware
          mount = Mount.new(main_file, caller, prefix, target, site, [] of String)
          context = {require_map: require_map, function_map: function_map, var_to_function: var_to_function, var_prefix: var_prefix}
          global_deferred_mounts << mount unless place_if_known(mount, context, locator)
        end
      end
    end

    private alias RouteClasses = Noir::ExpressRouteClassMounts

    private def scan_route_class_mounts(files, contexts, deferred, locator)
      loops = {} of String => Array(RouteClasses::Loop)
      contexts.each_key do |file|
        content = read_source(file)
        next unless RouteClasses.candidate?(content)
        entries = RouteClasses.loops(content, file)
        loops[file] = entries unless entries.empty?
      end
      return if loops.empty?

      owner_files = loops.keys.to_h { |file| {Noir::PathScope.expand(file), file} }
      owners = loops.transform_values do |entries|
        entries.select(&.constructor).compact_map(&.owner).to_set
      end
      calls = Hash(Tuple(String, String, Bool), Array(Tuple(String, RouteClasses::Invocation))).new do |hash, key|
        hash[key] = [] of Tuple(String, RouteClasses::Invocation)
      end
      imports = {} of String => FileContext
      defaults = {} of String => String?
      files.each do |file|
        functions = loops[file]?.try { |entries| entries.reject(&.constructor).compact_map(&.owner).to_set } || Set(String).new
        content = read_source(file)
        next if functions.empty? && !content.matches?(/\bnew\s/)
        next if Noir::JSRouteExtractor.test_file?(file, content) || Noir::JSRouteExtractor.other_shared_extractor_framework?(content, @framework)
        context = imports[file] ||= contexts[file]? || route_class_imports(file, content)
        constructors = {} of String => Tuple(String, String)
        owners[file]?.try &.each { |name| constructors[name] = {file, name} }
        context[:function_map].each do |local, target|
          owner_file = owner_files[Noir::PathScope.expand(target)]? || next
          name = exported_name(file, local)
          constructors[local] = {owner_file, name} if owners[owner_file].includes?(name)
        end
        context[:require_map].each do |local, target|
          owner_file = owner_files[Noir::PathScope.expand(target)]? || next
          names = owners[owner_file]
          next if names.empty?
          unless defaults.has_key?(target)
            target_content = read_source(target)
            exports = Noir::JSRouteExtractor.export_bindings(target_content)
            defaults[target] = RouteClasses.default_class_name(target_content, target) ||
                               names.find { |candidate| exports[candidate]?.try(&.includes?("default")) }
          end
          name = defaults[target] || next
          constructors[local] = {owner_file, name} if names.includes?(name)
        end
        next if constructors.empty? && functions.empty?
        RouteClasses.invocations(content, file, constructors.keys.to_set, functions).each do |call|
          owner_file, name = call.constructor ? constructors[call.name] : {file, call.name}
          calls[{owner_file, name, call.constructor}] << {file, call}
        end
      end

      classes = {} of String => Array(RouteClasses::RouteClass)
      loops.each do |file, entries|
        context = contexts[file]
        entries.each do |loop_mount|
          invocations = loop_mount.owner.try { |owner| calls[{file, owner, loop_mount.constructor}] }
          if invocations && !invocations.empty?
            invocations.each do |call_file, call|
              members = loop_mount.classes || loop_mount.parameter.try { |index| call.lists[index]? } || next
              members_file = loop_mount.classes ? file : call_file
              place_route_class_loop(loop_mount, members, members_file, file, context, imports,
                classes, deferred, locator, call_file, call)
            end
          elsif members = loop_mount.classes
            place_route_class_loop(loop_mount, members, file, file, context, imports, classes, deferred, locator)
          end
        end
      end
    end

    private def route_class_imports(file : String, content : String) : FileContext
      imports = parse_imports(Noir::JSRouteExtractor.strip_js_comments(content), file)
      imports.merge({var_prefix: {} of String => Array(String)})
    end

    private def place_route_class_loop(loop_mount, members, members_file, file, context, imports, classes, deferred, locator,
                                       call_file : String? = nil, call : RouteClasses::Invocation? = nil)
      return if members.empty?
      content = read_source(file)
      constants = mount_constants(file, content).dup
      loop_mount.bindings.each do |binding|
        argument = call.try(&.arguments[binding.index]?)
        value = if argument && argument != "undefined" && call_file
                  call_content = read_source(call_file)
                  Noir::JSMountPrefix.read(argument, mount_constants(call_file, call_content), call_content)
                elsif default = binding.default
                  Noir::JSMountPrefix.read(default, constants, content) + Noir::JSMountPrefix::DEFAULT
                else
                  Noir::JSMountPrefix::UNREAD.to_s
                end
        constants[binding.name] = value
      end

      member_imports = imports[members_file] ||= route_class_imports(members_file, read_source(members_file))
      args = loop_mount.arguments
      expression = args.first
      has_prefix = args.size > 1 && !Noir::JSRouteExtractor.mount_middleware?(expression, content, file)
      steps = args.skip(has_prefix ? 1 : 0)
      members.each do |member|
        named = member_imports[:function_map][member]?
        default = member_imports[:require_map][member]?
        target_file = named || default || members_file
        target_content = read_source(target_file)
        next if Noir::JSRouteExtractor.test_file?(target_file, target_content) ||
                Noir::JSRouteExtractor.other_shared_extractor_framework?(target_content, @framework)
        candidates = classes[target_file] ||= RouteClasses.classes(target_content, target_file)
        name = named ? exported_name(members_file, member) : member
        target_class = candidates.find { |candidate| default ? candidate.default_export : candidate.name == name } || next
        target_path = Noir::PathScope.expand(target_file)
        key = ExpressConstants.class_key(target_path, target_class.name)
        prefix = "/"
        if has_prefix
          loop_mount.path_members.each { |part| constants[part] = target_class.path || Noir::JSMountPrefix::UNREAD.to_s }
          prefix = Noir::JSMountPrefix.read(expression, constants, content)
        end
        names = ExpressConstants.class_names_key(target_path)
        locator.push(names, target_class.name) unless locator.all(names).includes?(target_class.name)
        site = if @middleware
                 Noir::ExpressMiddleware::Use.new(Noir::PathScope.expand(file), loop_mount.caller, loop_mount.offset,
                   has_prefix ? prefix : nil, steps, written: has_prefix ? Noir::ExpressMiddleware.literal_scope(expression, prefix) : nil)
               end
        target = {key: key, note: " (route class): #{target_file}:#{target_class.name}", var: nil}
        mount = Mount.new(file, loop_mount.caller, prefix, target, site, steps[0...-1])
        deferred << mount unless place_if_known(mount, context, locator)
      end
    end

    # Hono `<chain>.route('/prefix', ChildApp)` mounts. Registers the
    # prefix on the child's file when `ChildApp` is an imported router,
    # regardless of (or in the absence of) a named caller.
    HONO_ROUTE_MOUNT_RE = /\.route\s*\(\s*['"]([^'"]+)['"]\s*,\s*(\w+)\s*\)/

    private def scan_hono_route_mounts(
      content : String,
      code : String,
      main_file : String,
      locator : CodeLocator,
      require_map : Hash(String, String),
      function_map : Hash(String, String),
    )
      content.scan(HONO_ROUTE_MOUNT_RE) do |m|
        next unless code.byte_at(m.byte_begin(0)) == '.'.ord
        next unless m.size >= 3
        prefix = m[1]
        child = m[2]
        next unless mount_prefix?(prefix)

        child_file = require_map[child]? || function_map[child]?
        next unless child_file

        key = ExpressConstants.file_key(child_file)
        push_prefix_to_locator(locator, key, prefix,
          "Mapped Hono .route mount: #{child_file} => #{prefix}")
      end
    end

    # Extract `{ path: '…', route: <identifier>, … }` entries from an
    # array literal bound to `array_name`. Non-conforming entries are
    # skipped. The property order inside each entry doesn't matter
    # (`{ path: '/a', route: x }` and `{ route: x, path: '/a' }` both
    # work), and extra keys beyond `path`/`route` are tolerated.
    #
    # The inner-object regex requires flat objects — a nested option bag
    # like `{ path: '/a', route: x, options: { strict: true } }` would
    # not match. In practice Express route configs are flat; if a real
    # project needs nested options, we'll revisit with a brace-balanced
    # scan.
    private def extract_route_config_array(content : String, array_name : String) : Array(Tuple(String, String))
      entries = [] of Tuple(String, String)

      array_re = /(?:const|let|var)\s+#{Regex.escape(array_name)}\s*=\s*\[([\s\S]*?)\]/
      match = content.match(array_re)
      return entries unless match

      body = match[1]
      body.scan(/\{([^{}]+)\}/) do |obj_match|
        obj_body = obj_match[1]
        path_match = obj_body.match(/\bpath\s*:\s*['"]([^'"]+)['"]/)
        route_match = obj_body.match(/\broute\s*:\s*(\w+)/)
        if path_match && route_match
          entries << {path_match[1], route_match[1]}
        end
      end

      entries
    end

    # Collect all JavaScript/TypeScript files to scan
    private def collect_js_files : Array(String)
      main_files = [] of String

      @all_files.each do |file|
        next unless ExpressConstants::JS_EXTENSIONS.any? { |ext| file.ends_with?(ext) }
        next unless @base_paths.any? { |base| Noir::PathScope.under_root?(file, base) }
        main_files << file
      end

      # Fallback: if file_map is empty, scan common entrypoints only
      if main_files.empty?
        @base_paths.each do |base|
          ExpressConstants::ENTRY_FILENAMES.each do |filename|
            potential_path = File.join(base, filename)
            main_files << potential_path if File.exists?(potential_path)

            ExpressConstants::ENTRY_SUBDIRS.each do |subdir|
              subdir_path = File.join(base, subdir, filename)
              main_files << subdir_path if File.exists?(subdir_path)
            end
          end
        end
      end

      main_files
    end

    # Parse require/import statements from file content
    private def parse_imports(content : String, main_file : String, code : String? = nil) : NamedTuple(require_map: Hash(String, String), function_map: Hash(String, String), var_to_function: Hash(String, String))
      require_map = Hash(String, String).new
      function_map = Hash(String, String).new
      var_to_function = Hash(String, String).new

      # Pattern: const { funcA, funcB: aliasB } = require('./path/to/file')
      content.scan(/(?:const|let|var)\s*\{\s*((?:[^{}]|\{(?:[^{}]|\{[^{}]*\})*\})*?)\s*\}\s*=\s*require\s*\(\s*['"]([^'"]+)['"]\s*\)/) do |m|
        if m.size >= 3
          mask = code ||= Noir::JSLiteralScanner.blank_literals(content)
          next if mask.byte_at(m.byte_begin(0)) == ' '.ord
          names = m[1]
          require_path = m[2]
          resolved_path = resolve_require_path(main_file, require_path)
          if resolved_path
            parse_destructured_names(names).each do |name|
              function_map[name] = resolved_path unless name.empty?
            end
            names.scan(RENAMED_IMPORT_RE) { |r| (@import_names[main_file] ||= {} of String => String)[r[2]] = r[1] }
          end
        end
      end

      # Consecutive bindings in a mixed or named import share a lookup,
      # including a miss for a package outside the scan.
      previous = nil.as(String?)
      resolved = nil.as(String?)
      Noir::JSRouteImports.each(content, code) do |local, specifier, exported|
        if previous != specifier
          previous = specifier
          resolved = resolve_require_path(main_file, specifier)
        end
        target = resolved || next
        if exported
          function_map[local] = target
          if exported != local
            (@import_names[main_file] ||= {} of String => String)[local] = exported
          end
        else
          require_map[local] = target
        end
      end

      maps = {require_map: require_map, function_map: function_map, var_to_function: var_to_function}
      return maps if require_map.empty? && function_map.empty?

      # Pattern: const varName = functionName(...)
      content.scan(/(?:const|let|var)\s+(\w+)\s*=\s*(\w+)\s*\(/) do |m|
        if m.size >= 3
          var_name = m[1]
          func_name = m[2]
          next unless function_map.has_key?(func_name) || require_map.has_key?(func_name)
          call_args = Noir::JSLiteralScanner.extract_paren_content_at_byte(content, m.byte_end(0)).try(&.content) || ""
          unless wraps_import?(call_args, require_map, function_map)
            var_to_function[var_name] = func_name
          end
        end
      end

      maps
    end

    # `withAuth(apiRouter)`, `wrap(ctrl)`: a call handed an imported binding
    # wraps it; only a call on literals/locals (`itemsController('/b')`) is
    # taken for a router factory.
    private def wraps_import?(call_args : String, require_map : Hash(String, String), function_map : Hash(String, String)) : Bool
      call_args.gsub(/'[^']*'|"[^"]*"|`[^`]*`/, "").scan(/(?<![.\w$])([A-Za-z_$][\w$]*)/).any? do |m|
        require_map.has_key?(m[1]) || function_map.has_key?(m[1])
      end
    end

    # Extract router reference from .use() arguments
    private def extract_router_reference(args : String, require_map : Hash(String, String), function_map : Hash(String, String), var_to_function : Hash(String, String)) : NamedTuple(router_var: String?, router_file_direct: String?)
      router_var : String? = nil
      router_file_direct : String? = nil

      # Check for inline require('./path') ANYWHERE in args (not just at end)
      # This handles patterns like: app.use('/x', require('./routes'), middleware)
      if args =~ /require\s*\(\s*['"]([^'"]+)['"]\s*\)/
        router_file_direct = $1
      end

      # If no inline require, check for factory function call or identifiers
      unless router_file_direct
        # Check for factory function call: createRouter(), itemsController('/b')
        if args =~ /(\w+)\s*\(((?:[^()]|\([^()]*\))*)\)\s*$/
          factory_name = $1
          if (function_map[factory_name]? || require_map[factory_name]? || var_to_function[factory_name]?) &&
             !wraps_import?($2, require_map, function_map)
            router_var = factory_name
          end
        end

        # If no factory call, look for identifier or property access
        unless router_var
          if args =~ /(\w+)\.(\w+)\s*$/ || args =~ /(\w+)\[['"](\w+)['"]\]\s*$/
            router_var = "#{$1}.#{$2}"
          else
            # Collect all candidate identifiers
            candidates = [] of String
            args.scan(/(?<![.=])\b(\w+)\b(?!\s*[(\[=>])/) do |id_match|
              candidate = id_match[1]
              # `err`/`error` name handler arguments, unless the file
              # imports a router under that name (`import error from './error'`).
              next if ExpressConstants::SKIP_IDENTIFIERS.includes?(candidate) &&
                      !require_map.has_key?(candidate) && !function_map.has_key?(candidate)
              candidates << candidate
            end

            # Find the best router candidate by checking which file has routes
            router_var = find_best_router_candidate(candidates, require_map, function_map, var_to_function)
          end
        end
      end

      {router_var: router_var, router_file_direct: router_file_direct}
    end

    # Find the best router candidate from a list of identifiers
    # Uses file content analysis to distinguish routers (files with routes) from middleware
    private def find_best_router_candidate(
      candidates : Array(String),
      require_map : Hash(String, String),
      function_map : Hash(String, String),
      var_to_function : Hash(String, String),
    ) : String?
      return if candidates.empty?
      return candidates.first if candidates.size == 1

      # Primary approach: check which files actually contain route definitions
      # Routers have .get(), .post(), etc. calls; middleware files don't
      candidates.each do |candidate|
        file_path = require_map[candidate]? || function_map[candidate]?
        if file_path && file_has_routes?(file_path)
          return candidate
        end
      end

      # Secondary: check var_to_function mappings
      candidates.each do |candidate|
        if func_name = var_to_function[candidate]?
          if file_path = function_map[func_name]?
            return candidate if file_has_routes?(file_path)
          end
        end
      end

      # Tertiary: naming/path heuristics as fallback
      # Check for /routes/ directory or route-like naming
      candidates.each do |candidate|
        if file_path = require_map[candidate]? || function_map[candidate]?
          if file_path.includes?("/routes/") || file_path.ends_with?("routes.js") || file_path.ends_with?("routes.ts")
            return candidate
          end
        end
        lower = candidate.downcase
        if lower.includes?("route") || lower.includes?("router")
          return candidate
        end
      end

      # Final fallback: first candidate that's a known import
      candidates.each do |candidate|
        if require_map[candidate]? || function_map[candidate]? || var_to_function[candidate]?
          return candidate
        end
      end

      # Ultimate fallback: last identifier
      candidates.last
    end

    ROUTE_CALL_RE = /\.(get|post|put|delete|patch|all|head|options)\s*\(/

    # Check if a file contains route definitions (get/post/put/delete/patch/all)
    private def file_has_routes?(file_path : String) : Bool
      return false unless File.file?(file_path)

      begin
        content = CodeLocator.instance.read_source(file_path) || ""
        # Look for common route definition patterns
        # Matches: router.get(, router.post(, .get(, .post(, etc.
        # A commented-out `// router.get(...)` in a middleware module must not
        # make it the mounted router; strip only once the raw text matches.
        content.matches?(ROUTE_CALL_RE) &&
          Noir::JSRouteExtractor.strip_js_comments(content).matches?(ROUTE_CALL_RE)
      rescue
        false
      end
    end

    # Push prefix to CodeLocator with deduplication
    private def push_prefix_to_locator(locator : CodeLocator, key : Noir::LocatorKey(Array(String)), prefix : String, debug_msg : String)
      unless locator.all(key).includes?(prefix)
        locator.push(key, prefix)
        @logger.debug debug_msg.delete(Noir::JSMountPrefix::UNREAD)
      end
    end

    # Return the key along with each prefix so the child inherits the
    # middleware of the exact placement that supplied its served path.
    private record Parent, key : String, prefix : String

    private def parent_prefixes(mount : Mount, ctx : FileContext, locator : CodeLocator) : Array(Parent)
      caller = mount.caller
      file = mount.file
      absolute_file = Noir::PathScope.expand(file)
      if (prefixes = ctx[:var_prefix][caller]?) && !prefixes.empty?
        key = ExpressConstants.binding_key(absolute_file, caller).name
        return prefixes.map { |prefix| Parent.new(key, prefix) }
      end

      imported = if target = ctx[:require_map][caller]?
                   module_key(target)
                 elsif factory = ctx[:var_to_function][caller]?
                   if target = ctx[:function_map][factory]?
                     named_export_key(target, exported_name(file, factory))
                   end
                 elsif target = ctx[:function_map][caller]?
                   named_export_key(target, exported_name(file, caller))
                 end
      if imported
        parents = locator.all(imported).map { |prefix| Parent.new(imported.name, prefix) }
        return parents unless parents.empty?
      end

      parents = [] of Parent
      @export_bindings[file]?.try(&.[caller]?).try &.each do |exported|
        key = ExpressConstants.function_key(absolute_file, exported)
        locator.all(key).each { |prefix| parents << Parent.new(key.name, prefix) }
      end
      return parents unless parents.empty?

      key = ExpressConstants.file_key(file)
      key = ExpressConstants.file_key(absolute_file) if locator.all(key).empty?
      locator.all(key).map { |prefix| Parent.new(key.name, prefix) }
    end

    # Extract arguments from .use() call using literal-aware scanning
    private def extract_use_call_args(content : String, match_end : Int32) : String
      result = Noir::JSLiteralScanner.extract_paren_content_at_byte(content, match_end)
      result ? result.content : ""
    end

    # Where a mount's prefix lands in `CodeLocator`, and which local
    # variable (if any) should remember it.
    #
    # The unplaced-mount pass asks "would this mount land on a key that is still empty?"
    # *before* any mount is written. Asking after the first write would
    # make the pass order-dependent: two unplaced mounts onto the same
    # child would let whichever ran first veto the other.
    alias PrefixTarget = NamedTuple(
      key: Noir::LocatorKey(Array(String))?,
      note: String,
      var: String?)

    private def router_prefix_target(
      router_var : String?,
      router_file_direct : String?,
      main_file : String,
      require_map : Hash(String, String),
      function_map : Hash(String, String),
      var_to_function : Hash(String, String),
    ) : PrefixTarget?
      # Handle inline require('./path') directly
      if router_file_direct
        router_file = resolve_require_path(main_file, router_file_direct)
        return unless router_file
        return {key: module_key(router_file), note: " (inline require): #{router_file}", var: nil}
      end

      # Handle path-like router_var as inline require (for deferred mounts)
      if router_var && (router_var.starts_with?("./") || router_var.starts_with?("../") ||
         router_var.starts_with?("@/") || router_var.starts_with?("~/"))
        router_file = resolve_require_path(main_file, router_var)
        return unless router_file
        return {key: module_key(router_file), note: " (inline require): #{router_file}", var: nil}
      end

      return unless router_var

      # Check require_map (default imports)
      if router_file = require_map[router_var]?
        return {key: module_key(router_file), note: ": #{router_file}", var: router_var}
      end

      # Check var_to_function (factory variable assignments)
      if func_name = var_to_function[router_var]?
        # `const c = itemsController('/c')`: a default-exported factory.
        if router_file = require_map[func_name]?
          return {key: module_key(router_file), note: " (factory var): #{router_file}", var: router_var}
        end
        router_file = function_map[func_name]?
        return unless router_file
        return {key:  named_export_key(router_file, exported_name(main_file, func_name)),
                note: " (factory var): #{router_file}:#{func_name}",
                var:  router_var}
      end

      # Check function_map (destructured imports / factory functions)
      # Note: We do NOT store file-level keys here to avoid prefix bleed to other
      # factory functions in the same file that were not mounted.
      if router_file = function_map[router_var]?
        return {key:  named_export_key(router_file, exported_name(main_file, router_var)),
                note: " (factory direct): #{router_file}:#{router_var}",
                var:  router_var}
      end

      # Handle property-based router access: routers.user or routers['user']
      # Note: We do NOT store file-level keys here to avoid prefix bleed to other
      # properties in the same module that were not mounted.
      if router_var.includes?(".")
        parts = router_var.split(".", 2)
        base_obj = parts[0]
        prop_name = parts[1]?
        if prop_name
          if router_file = require_map[base_obj]? || function_map[base_obj]?
            return {key:  named_export_key(router_file, prop_name),
                    note: " (property): #{router_file}:#{prop_name}",
                    var:  router_var}
          end
        end
        # No resolvable module behind the property, but the local variable
        # still carries the prefix for same-file nested mounts.
        return {key: nil, note: "", var: router_var}
      end

      # A same-file router (`const v1 = express.Router()`): nothing to key,
      # but its imported children (`v1.use('/users', usersRouter)`) resolve
      # their parent prefix through the variable.
      {key: nil, note: "", var: router_var} if router_var.matches?(LOCAL_ROUTER_VAR_RE)
    end

    LOCAL_ROUTER_VAR_RE = /\A[A-Za-z_$][\w$]*\z/

    private def place_if_known(mount : Mount, ctx : FileContext, locator : CodeLocator) : Bool
      if mount.caller == "app"
        place(mount, nil, ctx, locator)
        return true
      end
      parents = parent_prefixes(mount, ctx, locator)
      parents.each { |parent| place(mount, parent, ctx, locator) }
      !parents.empty?
    end

    private def place(mount : Mount, parent : Parent?, ctx : FileContext, locator : CodeLocator)
      prefix = parent ? Noir::JSMountPrefix.join(parent.prefix, mount.prefix) : mount.prefix
      target = mount.target
      if key = target[:key]
        push_prefix_to_locator(locator, key, prefix, "Mapped router prefix#{target[:note]} => #{prefix}")
      end
      if var = target[:var]
        prefixes = ctx[:var_prefix][var]
        prefixes << prefix unless prefixes.includes?(prefix)
      end

      return unless (middleware = @middleware) && (site = mount.site)
      file = site.file
      keys = [key.try(&.name), var.try { |name| ExpressConstants.binding_key(file, name).name }].compact
      frame = Noir::ExpressMiddleware::Frame.new(site, parent.try(&.prefix) || "", mount.before_child)
      middleware.place(keys, prefix, parent.try(&.key), frame)
    end

    # Process deferred mounts in pass 2
    # Uses a fix-point loop to resolve multi-level deferred chains.
    # Each iteration resolves mounts whose parents became known in a prior iteration.
    # The loop terminates when no further progress is made or after a safety limit.
    private def process_deferred_mounts(
      global_deferred_mounts : Array(Mount),
      file_contexts : Hash(String, FileContext),
      locator : CodeLocator,
    )
      remaining = resolve_deferred_fix_point(global_deferred_mounts, file_contexts, locator)

      # Pass 3 is Express's alone. Its "no other mount reached this child"
      # guard reads the shared prefix table, so it is only sound for a
      # scanner that saw every mount. Hono's scanner skips Express files: it
      # missed `app.use('/legacy', groups())`, placed the unplaced
      # `router.use('/api/v3/groups', …)` at the root, and whether Express
      # then reported a phantom `/api/v3/groups/:gid` depended on which
      # analyzer started first. (A `.use()` is never a Hono sub-app mount.)
      return unless @framework == :express

      # A same-file router mounted on an app that is not named `app`
      # (`server.use('/api', apiRouter)`) is placed at the root first, so
      # the routers it mounts in turn resolve under it rather than at `/`.
      if place_unplaced_local_mounts(remaining, file_contexts, locator)
        remaining = resolve_deferred_fix_point(remaining, file_contexts, locator)
      end
      # Root mounts first: a file that a still-unplaced mount reaches gets
      # its prefix from that mount, so its own mounts wait for it instead of
      # landing at their bare prefix (`setupApi() { api.use('/admin', …) }`
      # behind `backend.use('/api', require('./api'))`).
      MAX_DEFERRED_ITERATIONS.times do
        break unless place_unplaced_mounts(remaining, file_contexts, locator)
        remaining = resolve_deferred_fix_point(remaining, file_contexts, locator)
      end
    end

    MAX_DEFERRED_ITERATIONS = 10

    # Mounts of same-file routers whose parent was never located: their
    # variable takes the mount prefix, as `place_unplaced_mounts` does for
    # imported children. Returns whether any variable was placed.
    private def place_unplaced_local_mounts(remaining : Array(Mount), file_contexts : Hash(String, FileContext), locator : CodeLocator) : Bool
      eligible = remaining.select do |mount|
        var = mount.target[:var]
        var && mount.target[:key].nil? && file_contexts[mount.file][:var_prefix][var].empty?
      end
      eligible.each { |mount| place(mount, nil, file_contexts[mount.file], locator) }
      !eligible.empty?
    end

    private def resolve_deferred_fix_point(remaining : Array(Mount), file_contexts : Hash(String, FileContext), locator : CodeLocator) : Array(Mount)
      MAX_DEFERRED_ITERATIONS.times do
        pending = remaining.reject { |mount| place_if_known(mount, file_contexts[mount.file], locator) }
        break if pending.size == remaining.size
        remaining = pending
      end
      remaining
    end

    # PASS 3: mounts whose parent router was never located.
    #
    # A mount written as
    # `router.use('/api/v3/users', require('./users')())` only produces a
    # prefix once we know where `router` itself is mounted. When the router
    # arrives as a function parameter — NodeBB's
    # `Write.reload = async (params) => { const { router } = params; ... }`
    # is the shape — there is nothing in the file to resolve it against and
    # the fix-point loop above spins out with the mount still deferred.
    # Dropping it is not neutral: the child's routes are then emitted at the
    # bare path (`/+bySlug/:userslug*?` instead of
    # `/api/v3/users/+bySlug/:userslug*?`), which is strictly further from
    # the truth than the mount prefix alone.
    #
    # So place what is left at the root, but only onto children that no
    # other mount reached. The guard is what keeps this from inventing a
    # second copy of an already-correctly-mounted router: a child with a
    # prefix already recorded keeps it and the unplaced mount is discarded.
    # Eligibility is decided for every remaining mount before the first
    # write so the outcome does not depend on iteration order.
    private def place_unplaced_mounts(
      remaining : Array(Mount),
      file_contexts : Hash(String, FileContext),
      locator : CodeLocator,
    ) : Bool
      return false if remaining.empty?

      targets = Set(String).new
      eligible = remaining.select do |mount|
        key = mount.target[:key] || next false
        targets << key.name
        locator.all(key).empty?
      end
      roots = eligible.reject do |mount|
        own = module_key(Noir::PathScope.expand(mount.file)).name
        targets.any? { |t| t == own || t.starts_with?("#{own}:") }
      end
      eligible = roots unless roots.empty?
      eligible.each { |mount| place(mount, nil, file_contexts[mount.file], locator) }
      !eligible.empty?
    end

    # Parse destructured import/require names from JavaScript/TypeScript syntax.
    #
    # This is a heuristic parser that extracts variable names from destructuring patterns.
    # It handles the most common patterns found in Express.js codebases but is not a
    # complete JavaScript parser.
    #
    # ## Algorithm
    #
    # 1. **Preprocessing**: Strip comments (block and line) to simplify parsing.
    #
    # 2. **Tokenization by comma**: Split the input into items at top-level commas only.
    #    We track nesting depth for braces `{}`, brackets `[]`, and parentheses `()`,
    #    as well as string literal state (single/double quotes, backticks).
    #    Commas inside nested structures or strings are preserved.
    #
    # 3. **Name extraction**: For each item, extract the local variable name by:
    #    - Removing spread operator (`...`)
    #    - Removing default values (`= defaultValue`)
    #    - Handling ES6 import aliases (`original as alias` → `alias`)
    #    - Handling object property renaming (`key: localName` → `localName`)
    #    - Recursively parsing nested destructuring patterns
    #
    # ## Supported Patterns
    #
    # ```javascript
    # // Simple destructuring
    # { a, b, c }                        → ["a", "b", "c"]
    #
    # // With aliases (ES6 import style)
    # { foo as bar }                     → ["bar"]
    #
    # // With renaming (object destructuring style)
    # { originalKey: localVar }          → ["localVar"]
    #
    # // With defaults
    # { a = 1, b = "default" }           → ["a", "b"]
    #
    # // Spread operator
    # { ...rest }                        → ["rest"]
    #
    # // Nested destructuring (recursive)
    # { outer: { inner } }               → ["inner"]
    # { arr: [first, second] }           → ["first", "second"]
    #
    # // Mixed patterns
    # { a, b: renamed, c = 3, ...rest }  → ["a", "renamed", "c", "rest"]
    # ```
    #
    # ## Known Limitations
    #
    # - **Computed property names**: `{ [expr]: value }` is not supported.
    # - **Complex default expressions**: Defaults with nested function calls or
    #   objects containing commas may cause issues (though string literals are handled).
    # - **Template literal interpolation**: Backtick strings with `${...}` containing
    #   quotes may confuse the string state tracking.
    # - **Escaped characters**: Only simple backslash-quote escapes are handled;
    #   unicode escapes or other complex escapes are not.
    #
    # ## Design Decision
    #
    # This approach was chosen over a full parser because:
    # 1. We only need variable names, not full AST
    # 2. The patterns in real Express.js code are typically simple
    # 3. A full JS parser would be significantly more complex and slower
    # 4. False negatives (missing a name) are acceptable; false positives are rare
    #
    private def parse_destructured_names(names : String) : Array(String)
      # Step 1: Remove comments to simplify parsing
      cleaned = names
        .gsub(/\/\*.*?\*\//m, "") # Block comments
        .gsub(/\/\/[^\n]*/, "")   # Line comments

      # Step 2: Split into items at top-level commas
      items = split_at_top_level_commas(cleaned)

      # Step 3: Extract variable names from each item
      extracted = [] of String
      items.each do |item|
        name = item.strip
        next if name.empty?

        # Remove spread operator: `...rest` → `rest`
        name = name.sub(/^\.\.\./, "").strip

        # Remove default value (first pass): `a = 1` → `a`
        name = name.split("=", 2)[0].strip

        # Handle ES6 import alias syntax: `original as alias` → `alias`
        if name.includes?(" as ")
          parts = name.split(/\s+as\s+/, 2)
          name = parts.size == 2 ? parts[1].strip : name
          # Handle object property renaming: `key: localName` → `localName`
        elsif name.includes?(":")
          parts = name.split(":", 2)
          name = parts.size == 2 ? parts[1].strip : name
        end

        # Handle nested object destructuring: `{ inner }` → recurse
        if name.starts_with?("{") && name.ends_with?("}")
          inner = name[1..-2]
          extracted.concat(parse_destructured_names(inner))
          next
          # Handle nested array destructuring: `[ first, second ]` → recurse
        elsif name.starts_with?("[") && name.ends_with?("]")
          inner = name[1..-2]
          extracted.concat(parse_destructured_names(inner))
          next
        end

        # Remove any remaining default value after alias/rename processing
        # This handles cases like `key: localName = default`
        name = name.split("=", 2)[0].strip
        extracted << name unless name.empty?
      end

      extracted
    end

    # `Rules::JS` on five of seven axes — same nest kinds, same three quote
    # characters, same per-kind depth counters, same clamp, same
    # `Escape::InQuotes`. It diverges on `strip` and `empties` only, and only
    # because the hand-rolled body it replaces never stripped and kept its
    # interior empties: `Rules::JS` strips and drops every empty part.
    #
    # Both divergences are invisible to the single caller — the loop in
    # `parse_destructured_names` does `item.strip` and skips the result when it
    # is empty — so this is faithfulness to the replaced body, not a behavior
    # requirement. File-local because no other splitter in the tree wants this
    # combination, and promoting a preset for one caller whose two distinctive
    # axes are unobservable would be misleading.
    SPLIT_COMMA_RULES = Noir::TopLevelSplit::Rules.new(
      nest: Noir::TopLevelSplit::Nest::Paren | Noir::TopLevelSplit::Nest::Bracket |
            Noir::TopLevelSplit::Nest::Brace,
      quotes: "\"'`",
      escape: Noir::TopLevelSplit::Escape::InQuotes,
      strip: false,
      empties: Noir::TopLevelSplit::Empties::DropTrailing,
      per_kind: true,
      clamp: true,
    )

    # Split a string at top-level commas, respecting nesting and string literals.
    #
    # This is a literal-aware tokenizer that splits on commas only when they are
    # not inside nested structures (braces, brackets, parentheses) or string literals.
    #
    # Example: "a, b = {x: 1, y: 2}, c" → ["a", " b = {x: 1, y: 2}", " c"]
    #
    # The hand-rolled body this replaces closed a quoted run with a one-character
    # lookback (`ch == in_string && prev_char != '\\'`) rather than an escape
    # flag. A lookback cannot tell an escaped quote from an escaped backslash
    # followed by a quote, so `'C:\\uploads\\'` was read as an unterminated
    # string: the closing quote looked escaped, the run never ended, and every
    # remaining top-level comma was swallowed, collapsing the whole argument list
    # into one part. `Escape::InQuotes` consumes the backslash AND the character
    # after it, so a doubled backslash consumes itself and the quote that follows
    # closes the run — while a genuinely escaped quote (`'it\'s'`) still does not.
    private def split_at_top_level_commas(input : String) : Array(String)
      Noir::TopLevelSplit.split(input, ',', SPLIT_COMMA_RULES)
    end

    # Resolve a require path relative to the requiring file
    # Follows Node.js module resolution: file -> file+ext -> directory/index
    # Delegates to the shared resolver so the helper scanner in this
    # directory resolves `require('./x')` exactly the way the mount scanner
    # does — the two passes have to agree on which file a specifier names
    # or a helper's routes land under a prefix meant for a different file.
    # Every specifier matcher below reads quoted literals; computed
    # `__dirname` specifiers are rewritten to them first.
    private def read_source(file : String) : String
      JsModuleResolver.normalize_computed_specifiers(CodeLocator.instance.read_source(file) || "")
    end

    private def resolve_require_path(from_file : String, require_path : String) : String?
      JsModuleResolver.resolve(from_file, require_path, base_path_for_file(from_file))
    end

    private def base_path_for_file(file : String) : String
      Noir::PathScope.longest_base(file, @base_paths) || @base_path
    end
  end
end
