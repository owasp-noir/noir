require "../../../../models/code_locator"
require "../../../../utils/path_scope"
require "../../../../utils/char_offsets"
require "../../../../utils/top_level_split"
require "../../../../utils/url_path"
require "../../../../utils/text_file"
require "../../../../miniparsers/js_route_extractor"
require "../../../../miniparsers/js_registrar_defaults"
require "../express_constants"
require "./js_module_resolver"

module Analyzer::Javascript
  # Express routes registered through a project-local *forwarding helper*
  # rather than by calling `router.get(...)` at the call site.
  #
  #   // src/routes/helpers.js
  #   helpers.setupApiRoute = function (...args) {
  #     const [router, verb, name] = args;
  #     ...
  #     router[verb](name, middlewares, tryRoute(controller));
  #   };
  #
  #   // src/routes/write/categories.js
  #   const { setupApiRoute } = require('../helpers');
  #   setupApiRoute(router, 'get', '/:cid', [], controllers.write.categories.get);
  #
  # The verb and the path are *arguments*, so no verb-DSL pattern matches
  # the call site, and the helper's own body carries no literal path — the
  # route is invisible to every other pass. NodeBB registers its entire
  # write API (208 calls), its page routes (69) and its admin page routes
  # (61) this way.
  #
  # ## What counts as a forwarding helper
  #
  # A function whose body calls `<recv>[<verb>](<path>, …)` or
  # `<recv>.<literal verb>(<path>, …)` where `<recv>` and `<path>` are both
  # bound to that function's own parameters. The binding may be direct
  # (`function (router, verb, name)`) or through a rest parameter that is
  # destructured positionally (`function (...args)` +
  # `const [router, verb, name] = args`), which is the shape NodeBB uses.
  #
  # ## Why this does not mint routes for arbitrary calls
  #
  # An earlier audit found ~250 NodeBB "endpoints" that were really HTTP
  # *client* calls in `test/*.js`. Anything that lets a plain function call
  # produce a route risks reopening that, so acceptance is deliberately
  # narrow:
  #
  #   * The receiver, the path — and, for the computed form, the verb —
  #     must all be parameters of the same function. `request.get(url)`
  #     inside `function fetch(url)` fails on the receiver.
  #   * The forwarded call must pass at least one argument after the path.
  #     A one-argument `client.get(url)` is not a registration.
  #   * The receiver parameter must be named like a router (`router`,
  #     `app`, `server`, `*Router`, `*App`, `*Server`). That is what
  #     separates a route helper from a generic client wrapper such as
  #     `function request(client, method, url) { client[method](url, o) }`,
  #     which satisfies every other condition.
  #   * A known verb is required. Dynamic path arguments retain a placeholder.
  #   * Definitions and call sites in test-stub / minified files are
  #     skipped, exactly as `JSRouteExtractor.extract_routes` skips them.
  class RouteHelperScanner
    include ExpressConstants

    HTTP_VERBS = %w[get post put delete patch head options all]

    # A forwarded registration inside a helper body. The receiver, the verb
    # and the path are all resolved to parameter positions of the helper.
    #
    #   router[verb](name, …)         → verb_arg: 1, path_arg: 2
    #   router.get(name, …)           → verb: "get", path_arg: 1
    #   router.get(`/api${name}`, …)  → verb: "get", path_arg: 1,
    #                                   path_before: "/api"
    record ForwardArgument, source : String, position : Int32?

    record Forward,
      receiver : String,
      verb : String?,
      verb_arg : Int32?,
      path_arg : Int32,
      path_parameter : String,
      path_before : String,
      path_after : String,
      line : Int32,
      middleware : Array(ForwardArgument),
      handler_arg : Int32? = nil,
      chain : Bool = false do
      def site(file : String) : Site
        Site.new(file, line, verb.to_s.upcase, template)
      end

      def template : String
        path_before + "${" + path_parameter + "}" + path_after
      end
    end

    record Site, file : String, line : Int32, verb : String, template : String do
      def matches?(endpoint : Endpoint) : Bool
        line == endpoint.details.code_paths.first?.try(&.line) &&
          (verb.empty? || verb == "ALL" || verb == endpoint.method) && endpoint.url.ends_with?(template)
      end

      def replaced_param?(param : Param, url : String) : Bool
        param.param_type == "path" && template.includes?("${" + param.name + "}") &&
          !url.matches?(/(?:[:*]|\{)#{Regex.escape(param.name)}(?!\w)/)
      end
    end

    # A helper definition: which argument carries the router, and what the
    # body forwards.
    record HelperSpec,
      name : String,
      file : String,
      local_name : String,
      params_open : Int32,
      variadic : Bool,
      router_arg : Int32,
      forwards : Array(Forward),
      has_plain_chain : Bool,
      has_plain_verb : Bool do
      # Route-chain forwards are judged apart from verb-call forwards, so
      # adding them never changes how a verb-call forward is held.
      def template_only?(forward : Forward) : Bool
        !(forward.chain ? has_plain_chain : has_plain_verb)
      end
    end

    # One route recovered from a call site. `args` and `path_arg` let the
    # analyzer walk the handler arguments for callees.
    record HelperRoute,
      method : String,
      url : String,
      line : Int32,
      args : Array(Tuple(String, Int32)),
      path_arg : Int32,
      receiver : String,
      prefix : String,
      offset : Int32,
      path_resolution : String?,
      prefix_template : Endpoint::PrefixTemplate?,
      site : Site?,
      steps : Array(RouteMiddleware),
      handler_arg : Int32? = nil

    # The forwarded-registration shape, used both as the per-file gate and
    # as the extractor. Group 1 is the receiver, group 2 the verb variable
    # of the computed form, group 3 a literal verb, group 4 the path
    # expression. The trailing comma is what enforces "at least one
    # argument after the path".
    FORWARD_CALL_RE = /([A-Za-z_$][\w$]*)\s*(?:\[\s*([A-Za-z_$][\w$]*)\s*\]|\.\s*(get|post|put|delete|patch|head|options|all))\s*\(\s*(`[^`\n]*`|[A-Za-z_$][\w$]*)\s*,/

    # `FORWARD_CALL_RE` minus its leading receiver: a necessary condition for
    # it, checked first. The full pattern opens with an identifier class, so
    # PCRE2 has no first byte to skip to and tries it at every position of
    # the file; this one opens at a `[` or `.`, which it can search for.
    # Over 15k JS/TS files (78 MB) the gate alone takes 23ms against 330ms
    # for the full pattern, and it rejects all but a few hundred files.
    FORWARD_CALL_GATE = /(?:\[\s*[A-Za-z_$][\w$]*\s*\]|\.\s*(?:get|post|put|delete|patch|head|options|all))\s*\(\s*(?:`[^`\n]*`|[A-Za-z_$][\w$]*)\s*,/

    # `recv.route(path).get(…).post(…)`: Express's route builder. The path
    # sits in the head and each verb in a later link, so `FORWARD_CALL_RE`
    # never sees it. Group 1 is the receiver, group 2 the sole argument.
    ROUTE_CHAIN_RE   = /(?<![\w$.])([A-Za-z_$][\w$]*)\s*(?:\?\.|\.)\s*route\s*\(\s*(`[^`\n]*`|[A-Za-z_$][\w$]*)\s*\)/
    ROUTE_CHAIN_GATE = /\.\s*route\s*\(\s*(?:`[^`\n]*`|[A-Za-z_$][\w$]*)\s*\)\s*\??\./

    # One link after the head, anchored at its end: a computed `[`, a member
    # call (`.get(` / `?.get(`), or a member without a call (`.x`, `?.`, `.`).
    CHAIN_LINK_RE = /\s*(?:(\[)|\??\.\s*([A-Za-z_$][\w$]*)\s*(\()?|(\??\.))/

    # Function definitions whose parameter list can be read positionally.
    # The captured name is the local one; for `helpers.setupApiRoute = …`
    # it is the last dotted segment, which is also the name importers see
    # through `const { setupApiRoute } = require('./helpers')`.
    #
    # Every pattern ends at the opening parenthesis of the parameter list,
    # so `end(0) - 1` is that parenthesis.
    FUNCTION_DEF_RES = [
      /\bfunction\s+([A-Za-z_$][\w$]*)\s*\(/,
      /(?:const|let|var)\s+([A-Za-z_$][\w$]*)\s*=\s*(?:async\s+)?function\s*\*?\s*\(/,
      /(?:const|let|var)\s+([A-Za-z_$][\w$]*)\s*=\s*(?:async\s+)?\(/,
      /(?:^|[;{}\n])\s*(?:[A-Za-z_$][\w$]*\s*\.\s*)+([A-Za-z_$][\w$]*)\s*=\s*(?:async\s+)?function\s*\*?\s*\(/,
      /(?:^|[;{}\n])\s*(?:[A-Za-z_$][\w$]*\s*\.\s*)+([A-Za-z_$][\w$]*)\s*=\s*(?:async\s+)?\(/,
    ]

    # Between the parameter list and the body there may only be syntactic
    # glue: `=>`, a TypeScript return type, whitespace. Anything else means
    # the `{` we found opens a later construct, not this function's body.
    FUNCTION_GLUE_RE  = /\A[\s=>:|,.<>\[\]A-Za-z_$0-9]*\z/
    FUNCTION_GLUE_MAX = 120

    # Ceiling on `functions x forward matches` in one file, past which the
    # innermost-enclosing-function attribution is abandoned rather than run.
    MAX_ATTRIBUTION_WORK = 1_000_000

    # `const [router, verb, name] = args` — the positional read of a rest
    # parameter. Holes (`const [, verb] = args`) keep their position.
    REST_DESTRUCTURE_RE = /(?:const|let|var)\s*\[([^\]\n]*)\]\s*=\s*([A-Za-z_$][\w$]*)/

    # A router-shaped parameter name. Required of the receiver, whichever
    # form the forward takes.
    #
    # This is the load-bearing false-positive guard. Without it a generic
    # client wrapper — `exports.request = function (client, method, url) {
    # return client[method](url, opts) }`, called as
    # `request(axios, 'get', '/api/remote/users')` — satisfies every other
    # condition, and every such call becomes a route. The computed
    # `recv[verb](path, …)` shape looked distinctive enough to exempt until
    # a hostile fixture showed it is exactly how a verb-parameterised HTTP
    # client is called.
    #
    # `api` is deliberately absent: `api[method](url, body)` on an axios
    # instance is a common client idiom. The cost of the rule is that a
    # helper whose router parameter is named something else (`r`, `mux`) is
    # not recognised, which is the narrow-but-defensible side of the trade.
    ROUTER_PARAM_RE = /\A_?(?:router|app|server|[A-Za-z_$][\w$]*(?:Router|App|Server|router|app|server))\z/

    # A test tree, matched on the scan-base-relative path. Broader than
    # `JSRouteExtractor.test_stub_only?`, which only fires on dedicated
    # mock/e2e directories and so lets a plain `test/api.js` through —
    # NodeBB's does exactly that. A route helper invoked from a test is
    # never a production registration, and this pass only ever *adds*
    # endpoints, so excluding the whole test tree costs nothing real.
    TEST_TREE_RE = %r{(?:\A|/)(?:tests?|specs?|e2e|e2e-tests|__tests__|__mocks__|cypress|playwright)/|[.\-](?:test|spec)\.[jt]sx?\z}

    NAMED_IMPORT_RES = [
      /(?:const|let|var)\s*\{\s*([^{}]*?)\s*\}\s*=\s*require\s*\(\s*['"]([^'"]+)['"]\s*\)/,
      /import\s*\{\s*([\s\S]*?)\s*\}\s*from\s*['"]([^'"]+)['"]/,
    ]

    MODULE_IMPORT_RES = [
      /(?:const|let|var)\s+([A-Za-z_$][\w$]*)\s*=\s*require\s*\(\s*['"]([^'"]+)['"]\s*\)/,
      /import\s+([A-Za-z_$][\w$]*)\s+from\s*['"]([^'"]+)['"]/,
    ]

    # Defining file → helper name → spec.
    getter helpers : Hash(String, Hash(String, HelperSpec))

    private record DefaultArgument, span : Range(Int32, Int32), parameter : String, value : String

    private record Registrar, name : String, local_name : String, params_open : Int32,
      positions : Hash(String, Int32), calls = [] of Hash(String, String)

    private record HelperCall, spec : HelperSpec, open : Int32, offset : Int32, line : Int32,
      args : Array(Tuple(String, Int32))
    private record HelperFile, source : Noir::CharOffsets, calls : Array(HelperCall)

    @registrar_sites = Hash(Tuple(String, Int32), Registrar).new
    @helper_files = Hash(String, HelperFile?).new
    @helper_names : Regex?
    @registrars = Hash(String, Hash(String, Registrar)).new

    @defaults = Hash(String, Array(DefaultArgument)).new
    @registrar_files = [] of String
    @registrar_lock = Mutex.new
    @site_defaults = Hash(Site, Array(String)).new

    def initialize(
      @all_files : Array(String),
      @base_paths : Array(String),
      @base_path : String,
      @logger : NoirLogger,
    )
      @helpers = Hash(String, Hash(String, HelperSpec)).new
      @call_regex_cache = Hash(String, Regex).new
    end

    def any_helpers? : Bool
      !@helpers.empty?
    end

    # PASS 1: index every forwarding helper in the tree.
    def index : Nil
      # {target file, argument position} -> module passed there (nil: callers disagree)
      module_arguments = Hash(Tuple(String, Int32), String?).new
      js_files = [] of String
      @all_files.each do |file|
        next unless ExpressConstants::JS_EXTENSIONS.any? { |ext| file.ends_with?(ext) }
        next unless @base_paths.any? { |base| Noir::PathScope.under_root?(file, base) }

        content = begin
          JsModuleResolver.normalize_computed_specifiers(CodeLocator.instance.read_source(file) || "")
        rescue e : File::NotFoundError | File::Error | IO::Error
          @logger.debug "Error reading #{file} for route helpers (#{e.class}): #{e.message}"
          next
        end

        collect_module_arguments(file, content, module_arguments) if content.includes?("require")
        if content.includes?("Object.keys") && content.includes?("forEach") && !test_tree?(file) && !Noir::JSRouteExtractor.minified_content?(content)
          @registrar_files << file
        end

        # An outside reference needs an import. A file defining its own
        # helper is included below even when it imports nothing.
        imports = content.includes?("require") || content.includes?("import")
        js_files << file if imports
        next unless (content.matches?(FORWARD_CALL_GATE, options: Noir::TextFile::MATCH_OPTIONS) &&
                    content.matches?(FORWARD_CALL_RE, options: Noir::TextFile::MATCH_OPTIONS)) ||
                    (content.includes?("route") && content.matches?(ROUTE_CHAIN_GATE, options: Noir::TextFile::MATCH_OPTIONS))
        next if Noir::JSRouteExtractor.minified_content?(content)
        next if test_tree?(file)
        next if Noir::JSRouteExtractor.test_stub_only?(file, content)

        found = index_file(file, Noir::JSRouteExtractor.strip_js_comments(content))
        # Keyed absolute, because `JsModuleResolver` hands back absolute
        # paths and `@all_files` is relative whenever the scan base is.
        unless found.empty?
          @helpers[Noir::PathScope.expand(file)] = found
          js_files << file unless imports
        end
      end
      bind_module_parameters(module_arguments)
      return if @helpers.empty?
      @helper_names = reference_names(@helpers)
      index_nested_registrars(js_files)
    end

    # Named imports and property calls mention the exported name, even if
    # aliased. Default imports mention the module basename, except directory
    # indexes and tsconfig aliases. Leave the gate open for those.
    private def reference_names(definitions) : Regex?
      names = Set(String).new
      definitions.each do |file, specs|
        specs.each_value do |spec|
          if spec.local_name == "module.exports"
            stem = File.basename(file, File.extname(file))
            return if stem == "index" || !CodeLocator.instance.files_by_basename("tsconfig.json").empty?
            names << stem
          else
            names << spec.name
          end
        end
      end
      Regex.union(names.to_a)
    end

    private def refers_to_helper?(source, names) : Bool
      !names || source.matches?(names, options: Noir::TextFile::MATCH_OPTIONS)
    end

    # Both import forms in callable_helpers end in one of these literal
    # specifiers. Look ahead at the literal without consuming it, since a
    # match in a comment or string can overlap the actual import. If a
    # comment separates the tokens, defer to the comment-stripped reader.
    IMPORT_SPECIFIER = /(?:require\s*\(\s*|from\s*)(?=['"]([^'"]+)['"])|(?:require\s*(?:\(\s*)?|from\s*)\/[\/*]/

    private def import_targets(file, raw) : Set(String)?
      targets = Set(String).new
      root = Noir::PathScope.longest_base(file, @base_paths) || @base_path
      raw.scan(IMPORT_SPECIFIER) do |match|
        specifier = match[1]? || return
        return if specifier.includes?("/*") || specifier.includes?("//")
        target = resolve_module(file, specifier, root)
        targets << target if target
      end
      targets
    end

    @resolved_modules = Hash(Tuple(String, String, String), String?).new

    private def resolve_module(file, specifier, root)
      key = {File.dirname(file), specifier, root}
      @resolved_modules.fetch(key) { @resolved_modules[key] = JsModuleResolver.resolve(file, specifier, root) }
    end

    private def imports_definition?(file, raw, definitions, imports)
      targets = imports.fetch(file) { imports[file] = import_targets(file, raw) }
      targets.nil? || targets.any? { |path| definitions.has_key?(path) }
    end

    # Bind the outer call's arguments to a registrar that calls a forwarding
    # helper. Keep one environment per invocation so arguments from different
    # calls cannot combine, and reuse the same module/alias rules at both hops.
    private def index_nested_registrars(js_files)
      imports = Hash(String, Set(String)?).new
      js_files.each do |file|
        raw = CodeLocator.instance.read_source(file) || next
        target = Noir::PathScope.expand(file)
        next unless refers_to_helper?(raw, @helper_names) || @helpers.has_key?(target)
        next if test_tree?(file) || Noir::JSRouteExtractor.minified_content?(raw)
        helper_file = read_helper_file(file, raw) if @helpers.has_key?(target) || imports_definition?(file, raw, @helpers, imports)
        @helper_files[file] = helper_file
        next unless helper_file
        src = helper_file.source
        functions = nil
        params_by_function = {} of Int32 => Hash(String, Int32)
        helper_file.calls.each do |call|
          open = call.open
          helper = call.spec
          path_args = helper.forwards.compact_map { |f| call.args[f.path_arg]?.try(&.[0]) }.uniq!
          next unless path_args.any? { |arg| arg.includes?("${") || arg.matches?(IDENTIFIER) }
          functions ||= function_defs(src)
          func = functions.select { |f| f.body_start < open < f.body_end }.min_by? { |f| f.body_end - f.body_start } || next
          positions = params_by_function[func.params_open] ||= parameter_positions(src, func)
          next unless positions.has_key?(call.args[helper.router_arg]?.try(&.[0]))
          next unless positions.any? { |name, _| path_args.any? { |path| path == name || path.includes?("${" + name + "}") } }
          specs = @registrars[target] ||= {} of String => Registrar
          unless registrar = specs[func.name]?
            declaration = "function registrar" + src.slice(func.params_open, func.body_end + 1)
            unique = Noir::JSMountPrefix.unique_bindings(declaration, file, positions.keys)
            registrar = specs[func.name] = Registrar.new(func.name, func.local_name, func.params_open,
              positions.select { |name, _| unique.includes?(name) })
          end
          @registrar_sites[{target, open}] = registrar
        end
      end
      return if @registrars.empty?
      names = reference_names(@registrars)
      js_files.each do |file|
        next if test_tree?(file)
        raw = CodeLocator.instance.read_source(file) || next
        own = @registrars[Noir::PathScope.expand(file)]?
        next unless own || refers_to_helper?(raw, names)
        next if Noir::JSRouteExtractor.minified_content?(raw)
        next unless own || imports_definition?(file, raw, @registrars, imports)
        content = @helper_files[file]?.try(&.source.content) || Noir::JSRouteExtractor.strip_js_comments(raw)
        constants = nil
        callable_helpers(file, content, @registrars).each do |expr, registrar|
          content.scan(call_regex(expr)) do |m|
            open = m.end(0) - 1
            next if registrar.params_open == open && own.try(&.has_key?(registrar.name))
            close = Noir::JSRouteExtractor.find_matching_paren(content, open) || next
            args = Noir::TopLevelSplit.split(content[open + 1...close], ',', Noir::TopLevelSplit::Rules::JS_POSITIONAL_ARGS)
            values = {} of String => String
            registrar.positions.each do |name, position|
              raw_arg = args[position]?.try(&.strip) || next
              constants ||= path_constants(file, content) unless string_literal(raw_arg)
              if value = argument_value(raw_arg, constants)
                values[name] = value
              end
            end
            registrar.calls << values unless registrar.calls.includes?(values)
          end
        end
      end
    end

    # ------------------------------------------------------------------
    # Modules handed to a required module's exported function
    # ------------------------------------------------------------------
    #
    #   // routes/index.js
    #   const controllers = require('../controllers');
    #   const _mounts = { api: require('./api') };
    #   _mounts.api(router, middleware, controllers);
    #
    #   // routes/api.js
    #   module.exports = function (app, middleware, controllers) {
    #     router.get('/topic/pagination/:topic_id', …, controllers.topics.pagination);
    #
    # `controllers` in api.js is the module index.js imported, so its
    # handlers resolve there. Bound only when every direct call of the
    # function passes the same imported module at that position; a computed
    # call (`_mounts[name](…)`) is not followed.

    MODULE_REQUIRE_CALL = /\brequire\s*\(\s*['"]([^'"]+)['"]\s*\)\s*\(/
    MODULE_REQUIRE_BIND = /\b(?:const|let|var)\s+([A-Za-z_$][\w$]*)\s*=\s*require\s*\(\s*['"]([^'"]+)['"]\s*\)\s*[;\n]/
    MODULE_REQUIRE_OBJ  = /\b(?:const|let|var)\s+([A-Za-z_$][\w$]*)\s*=\s*\{/
    MODULE_OBJ_MEMBER   = /(?:^|[{,])\s*(?:([A-Za-z_$][\w$]*)|['"]([^'"]+)['"])\s*:\s*require\s*\(\s*['"]([^'"]+)['"]\s*\)/m
    MODULE_EXPORT_FN    = /^[ \t]*module\s*\.\s*exports\s*=\s*(?:async\s+)?(?:function\b[^(\n]*)?\(/m
    IDENTIFIER          = /\A[A-Za-z_$][\w$]*\z/

    # `name(`, `obj.key(`, `obj['key'](`: what a file calls, so only the
    # bindings it calls are resolved on disk.
    CALL_SITE = /(?<![\w$.])([A-Za-z_$][\w$]*)\s*(?:\.\s*([A-Za-z_$][\w$]*)\s*|\[\s*['"]([^'"]+)['"]\s*\]\s*)?\(/

    private def collect_module_arguments(file : String, raw : String, module_arguments) : Nil
      return if test_tree?(file)
      called = Set(String).new
      raw.scan(CALL_SITE) { |m| called << ((key = m[2]? || m[3]?) ? "#{m[1]}.#{key}" : m[1]) }
      # Only project modules: `express()` is a package call.
      direct = raw.scan(MODULE_REQUIRE_CALL).any?(&.[1].starts_with?('.'))
      bound = false
      raw.scan(MODULE_REQUIRE_BIND) { |m| bound ||= m[2].starts_with?('.') && called.includes?(m[1]) }
      unless bound
        # `obj.key(` callees by `obj`: a set lookup per object literal, not a
        # scan of every callee (quadratic on a bundle).
        called_objects = Set(String).new
        called.each { |name| (dot = name.index('.')) && called_objects << name[0, dot] }
        bound = raw.scan(MODULE_REQUIRE_OBJ).any? { |m| called_objects.includes?(m[1]) }
      end
      return unless direct || bound

      content = Noir::JSRouteExtractor.strip_js_comments(raw)
      # Char positions over `CharOffsets`, as in `index_file`: a bundled
      # non-ASCII file can carry thousands of `require` objects and calls.
      src = Noir::CharOffsets.new(content)
      root = Noir::PathScope.longest_base(file, @base_paths) || @base_path
      calls = [] of Tuple(String, Int32) # {target, open paren}
      content.scan(MODULE_REQUIRE_CALL) do |m|
        target = resolve_module(file, m[1], root) || next
        calls << {target, src.end(m) - 1}
      end
      callees = Hash(String, String).new
      content.scan(MODULE_REQUIRE_BIND) do |m|
        next unless called.includes?(m[1])
        target = resolve_module(file, m[2], root) || next
        callees[m[1]] = target
      end
      content.scan(MODULE_REQUIRE_OBJ) do |m|
        open = src.end(m) - 1
        close = Noir::JSLiteralScanner.find_matching_brace(src, open) || next
        src.slice(open, close + 1).scan(MODULE_OBJ_MEMBER) do |mm|
          callee = "#{m[1]}.#{mm[1]? || mm[2]}"
          next unless called.includes?(callee)
          target = resolve_module(file, mm[3], root) || next
          callees[callee] = target
        end
      end
      callees.each do |callee, target|
        base, _, key = callee.partition('.')
        re = if key.empty?
               /(?<![\w$.])#{Regex.escape(base)}\s*\(/
             else
               /(?<![\w$.])#{Regex.escape(base)}\s*(?:\.\s*#{Regex.escape(key)}|\[\s*['"]#{Regex.escape(key)}['"]\s*\])\s*\(/
             end
        content.scan(re) { |m| calls << {target, src.end(m) - 1} }
      end
      return if calls.empty?

      imports = Noir::JSHandlerResolver.imports_of(content, file)
      functions = nil
      calls.each do |target, open|
        close = Noir::JSLiteralScanner.find_matching_paren(src, open) || next
        args = Noir::TopLevelSplit.split(src.slice(open + 1, close), ',', Noir::TopLevelSplit::Rules::JS_POSITIONAL_ARGS).map(&.strip)
        args.each_with_index do |arg, idx|
          passed = nil.as(String?)
          if arg.matches?(IDENTIFIER) && (spec = imports[arg]?) && spec[1].nil?
            functions ||= function_defs(src)
            shadowed = functions.any? do |func|
              func.body_start < open && open < func.body_end && parameter_positions(src, func).has_key?(arg)
            end
            passed = resolve_module(file, spec[0], root) unless shadowed
          end
          key = {target, idx}
          if module_arguments.has_key?(key)
            module_arguments[key] = nil unless module_arguments[key] == passed
          else
            module_arguments[key] = passed
          end
        end
      end
    rescue e
      @logger.debug "Module-argument pass failed for #{file}: #{e.message}"
    end

    private def bind_module_parameters(module_arguments) : Nil
      by_target = Hash(String, Array(Tuple(Int32, String))).new { |h, k| h[k] = [] of Tuple(Int32, String) }
      module_arguments.each do |key, passed|
        by_target[key[0]] << {key[1], passed} if passed
      end
      by_target.each do |target, positions|
        raw = CodeLocator.instance.read_source(target) rescue nil
        next unless raw
        content = Noir::JSRouteExtractor.strip_js_comments(raw)
        head = content.match(MODULE_EXPORT_FN) || next
        open = head.end(0) - 1
        close = Noir::JSRouteExtractor.find_matching_paren(content, open) || next
        params = Noir::TopLevelSplit.split(content[open + 1...close], ',', Noir::TopLevelSplit::Rules::JS_POSITIONAL_ARGS).map(&.strip)
        imports = Noir::JSHandlerResolver.imports_of(content, target)
        src = Noir::CharOffsets.new(content)
        body_start = src.index('{', close + 1) || next
        next if body_start - close > FUNCTION_GLUE_MAX
        next unless src.slice(close + 1, body_start).matches?(FUNCTION_GLUE_RE)
        body_end = Noir::JSLiteralScanner.find_matching_brace(src, body_start) || next
        scope = body_start...body_end
        other_bindings = function_defs(src).reject { |func| func.params_open == open }.map do |func|
          {func.body_start, parameter_positions(src, func)}
        end
        positions.each do |idx, passed|
          name = params[idx]?.try(&.match(/\A([A-Za-z_$][\w$]*)\s*(?:=|\z)/).try(&.[1])) || next
          next if imports.has_key?(name)
          next if content.matches?(/\b(?:const|let|var)\s+#{Regex.escape(name)}\b/)
          # Only look up a reused parameter inside the exported registrar.
          # A declaration inside that registrar can shadow it there too.
          shadows = other_bindings.select { |_, bindings| bindings.has_key?(name) }
          next if shadows.any? { |at, _| scope.includes?(at) }
          Noir::JSHandlerResolver.bind_parameter(target, name, passed, shadows.empty? ? nil : scope)
          @logger.debug "Bound #{target}:#{name} to #{passed}"
        end
      end
    end

    # These defaults have just two consumers: a template helper body, and a
    # helper called with an unread path. Keep candidate paths until the first
    # such lookup; ordinary Object.keys/forEach files otherwise need no AST.
    private def load_registrar_defaults : Nil
      return if @registrar_files.empty?
      @registrar_lock.synchronize do
        bind_registrar_defaults
        @registrar_files.clear
      end
    end

    private def bind_registrar_defaults : Nil
      targets = Hash(String, Array({String, Int32, String})).new
      @registrar_files.each do |file|
        raw = CodeLocator.instance.read_source(file) rescue nil
        next unless raw
        candidates = Noir::JSRegistrarDefaults.extract(JsModuleResolver.normalize_computed_specifiers(raw), file)
        root = Noir::PathScope.longest_base(file, @base_paths) || @base_path
        candidates.each do |candidate|
          if specifier = candidate.import_path
            target = resolve_module(file, specifier, root) || next
            name = "module.exports"
          else
            target = Noir::PathScope.expand(file)
            name = candidate.function
          end
          (targets[target] ||= [] of {String, Int32, String}) << {name, candidate.position, candidate.value}
        end
      end
      targets.each do |file, args|
        content = CodeLocator.instance.read_source(file) || next
        src = Noir::CharOffsets.new(Noir::JSRouteExtractor.strip_js_comments(content))
        defs = function_defs(src)
        args.each do |name, position, value|
          matches = defs.select { |f| f.local_name == name }
          next unless matches.size == 1
          func = matches.first
          parameter = parameter_positions(src, func).key_for?(position) || next
          # A reassignment or shadowing declaration inside this registrar
          # makes the file-wide substitution unsafe.
          declaration = "function registrar" + src.slice(func.params_open, func.params_close + 1) + src.slice(func.body_start, func.body_end + 1)
          next unless Noir::JSMountPrefix.unique_bindings(declaration, file, [parameter]).includes?(parameter)
          binding = DefaultArgument.new(func.body_start..func.body_end, parameter, value)
          (@defaults[file] ||= [] of DefaultArgument) << binding
          if spec = @helpers[file]?.try(&.[func.name]?)
            next unless spec.params_open == func.params_open
            spec.forwards.each do |forward|
              next unless forward.path_arg == position
              site = forward.site(spec.file)
              (@site_defaults[site] ||= [] of String) << forward.path_before + value + forward.path_after
            end
          end
        end
      end
    end

    # Direct verb registrations in a registry function whose only call is
    # computed. Preserve the source spelling for a potential handler collision.
    def default_bodies(site : Site, endpoint : Endpoint) : Array(Endpoint)
      load_registrar_defaults
      paths = @site_defaults[site]? || return [] of Endpoint
      template = Endpoint::PrefixTemplate.new(endpoint.url.delete(Noir::JSMountPrefix::UNREAD))
      paths.map do |path|
        ep = endpoint
        ep.prefix_template = template
        ep.url = endpoint.url.rchop(site.template) + path
        ep.params = endpoint.params.reject { |p| site.replaced_param?(p, ep.url) }
        ep.mark_resolution("prefix", Endpoint::RESOLUTION_HEURISTIC)
      end
    end

    # Lines of the forwarded calls inside the helpers defined in `file`.
    # `Express` uses them to drop the phantom endpoint the generic parser
    # mints from a helper's own `router.get(`/api${name}`, …)`: that line
    # declares a rewrite, it does not register a path.
    def forward_lines(file : String) : Set(Int32)
      lines = Set(Int32).new
      if specs = @helpers[Noir::PathScope.expand(file)]?
        specs.each_value { |spec| spec.forwards.each { |forward| lines << forward.line unless forward.chain || spec.template_only?(forward) } }
      end
      lines
    end

    # The route-chain counterpart of `forward_lines`, matched by line, verb
    # and template, so another registration on the same line is kept.
    def chain_sites(file : String) : Array(Site)
      sites = [] of Site
      @helpers[Noir::PathScope.expand(file)]?.try &.each_value do |spec|
        spec.forwards.each { |f| sites << f.site(spec.file) if f.chain && !spec.template_only?(f) }
      end
      sites
    end

    # Keep the body as evidence until a caller supplies a path. A dynamically
    # dispatched registrar may have no statically identifiable call sites.
    def template_sites(file : String) : Array(Site)
      sites = [] of Site
      @helpers[Noir::PathScope.expand(file)]?.try &.each_value do |spec|
        spec.forwards.each { |f| sites << f.site(spec.file) if spec.template_only?(f) }
      end
      sites
    end

    private def read_helper_file(file, raw) : HelperFile?
      source = Noir::JSRouteExtractor.strip_js_comments(raw)
      callables = callable_helpers(file, source)
      return if callables.empty?

      src = Noir::CharOffsets.new(source)
      calls = [] of HelperCall
      callables.each do |expr, spec|
        source.scan(call_regex(expr)) do |match|
          open = src.end(match) - 1
          close = Noir::JSLiteralScanner.find_matching_paren(src, open) || next
          args = Noir::TopLevelSplit.split_spans(source, ',', Noir::TopLevelSplit::Rules::JS_POSITIONAL_ARGS, open + 1, close)
          calls << HelperCall.new(spec, open, match.byte_begin(0), src.line(src.begin(match)), args)
        end
      end
      HelperFile.new(src, calls)
    end

    def helper_candidate?(file : String, content : String) : Bool
      return !@helper_files[file].nil? if @helper_files.has_key?(file)
      any_helpers? && (@helpers.has_key?(Noir::PathScope.expand(file)) ||
        ((content.includes?("require") || content.includes?("import")) && refers_to_helper?(content, @helper_names)))
    end

    # PASS 2: routes registered by calling an indexed helper from `file`.
    def routes_for(file : String, content : String) : Array(HelperRoute)
      routes = [] of HelperRoute
      helper_file = @helper_files.fetch(file) do
        return routes unless helper_candidate?(file, content)
        return routes if test_tree?(file) || Noir::JSRouteExtractor.minified_content?(content)
        read_helper_file(file, content)
      end
      return routes unless helper_file
      return routes if Noir::JSRouteExtractor.test_stub_only?(file, content)
      content = helper_file.source.content

      prefixes = file_prefixes(file)
      constants = nil
      loops = nil
      target_file = Noir::PathScope.expand(file)

      helper_file.calls.each do |call|
        spec = call.spec
        open_paren = call.open
        next if file == spec.file && open_paren == spec.params_open
        args = call.args
        next if args.size <= spec.router_arg

        spec.forwards.each do |forward|
          method = call_site_verb(forward, args)
          next unless method
          raw = args[forward.path_arg]?.try(&.[0].strip) || next
          next if raw.empty?
          constants ||= path_constants(file, content) if !string_literal(raw) || raw.includes?("${")
          path, unread = call_site_path(forward, raw, constants)
          paths = [] of {String, String?, Bool}
          if unread
            load_registrar_defaults
            registrar = @registrar_sites[{target_file, open_paren}]?
            bindings = registrar.try(&.calls.map { |values| {values, false} }) || [] of {Hash(String, String), Bool}
            @defaults[target_file]?.try &.each do |binding|
              next unless binding.span.includes?(open_paren)
              default_values = {binding.parameter => binding.value + Noir::JSMountPrefix::DEFAULT}
              bindings << {default_values, true}
            end
            bindings << {Hash(String, String).new, false} if bindings.empty?
            loops ||= Noir::JSRegistrarDefaults.loop_calls(content, file)
            loop_binding = loops[open_paren]?
            bindings.each do |binding, registry_default|
              values = (constants || {} of String => String).merge(binding)
              arguments = [raw]
              if loop_binding && (expanded = loop_binding.expand(string_literal(raw) || raw))
                arguments = expanded.map { |arg| "`#{arg}`" }
              end
              arguments.each do |argument|
                candidate, partial = call_site_path(forward, argument, values)
                paths << {candidate, partial ? Endpoint::RESOLUTION_UNRESOLVED : nil, registry_default} if candidate.starts_with?('/')
              end
            end
          elsif path.starts_with?('/')
            paths << {path, nil, false}
          end
          site = forward.site(spec.file) if spec.template_only?(forward)
          binding = args[spec.router_arg][0].strip
          local = CodeLocator.instance.all(ExpressConstants.binding_key(target_file, binding))
          next if forward.chain && local.empty? && (mounted_here?(content, binding) || (prefixes == [""] && !express_app?(content, binding)))
          mounted = local.empty? ? prefixes : prefixes.flat_map { |outer| local.map { |inner| Noir::JSMountPrefix.join(outer, inner) } }
          paths.uniq!
          # A route chain reports only a path read in full at the call site.
          paths.reject! { |candidate, resolution, fallback| resolution || fallback || Noir::JSMountPrefix.marked?(candidate) } if forward.chain
          verbs = method == "ALL" ? ANY_ROUTE_HTTP_METHODS : [method]
          mounted.each do |prefix|
            steps = helper_middleware(forward, spec, file, args, prefix)
            paths.each do |candidate, resolution, registry_default|
              template = if registry_default
                           symbolic = prefix.empty? ? path : Noir::JSMountPrefix.join(prefix, path)
                           Endpoint::PrefixTemplate.new(Noir::JSMountPrefix.visible(symbolic))
                         end
              url = prefix.empty? ? candidate : Noir::JSMountPrefix.join(prefix, candidate)
              verbs.each do |verb|
                routes << HelperRoute.new(verb, url, call.line, args, forward.path_arg, binding, prefix, call.offset, resolution, template, site, steps, call_site_handler(forward, args))
              end
            end
          end
        end
      end

      routes
    end

    # ------------------------------------------------------------------
    # Helper indexing
    # ------------------------------------------------------------------

    private record ForwardMatch,
      pos : Int32,
      open_paren : Int32,
      receiver : String,
      verb_var : String?,
      literal_verb : String?,
      path_expr : String,
      verb_pos : Int32? = nil

    private record FunctionDef,
      name : String,
      local_name : String,
      params_open : Int32,
      params_close : Int32,
      body_start : Int32,
      body_end : Int32

    private def index_file(file : String, content : String) : Hash(String, HelperSpec)
      specs = Hash(String, HelperSpec).new

      # Every position here is a char index, and on a non-ASCII file each
      # `String`-level char lookup (`MatchData#begin`, `index`, `[]`, the
      # matchers' `chars`) is O(offset): per function and per forward that
      # was quadratic, and vikunja's vendored 3.5 MB `scalar.standalone.js`
      # held the whole scan for 12 s. `CharOffsets` keeps them O(1)/O(log n).
      src = Noir::CharOffsets.new(content)
      matches = forward_matches(src)
      chains = route_chain_matches(src)
      return specs unless matches.any?(&.receiver.matches?(ROUTER_PARAM_RE)) || chains.any?(&.receiver.matches?(ROUTER_PARAM_RE))

      functions = function_defs(src)
      return specs if functions.empty?
      # Attribution below is O(functions x matches). Both are small in real
      # source (NodeBB's helpers.js: 5 x 5), but a generated file could push
      # the product high enough to matter, and no route is worth an
      # unbounded walk. Give up on the file instead.
      if functions.size.to_i64 * matches.size > MAX_ATTRIBUTION_WORK
        @logger.debug "Skipping #{file} for route helpers (#{functions.size} functions x #{matches.size} forwards)"
        return specs
      end
      # Route chains only join within the same budget.
      matches.concat(chains) unless functions.size.to_i64 * (matches.size + chains.size) > MAX_ATTRIBUTION_WORK

      # Attribute each forwarded call to the innermost function containing
      # it, so a callback nested in a helper does not turn its enclosing
      # helper into a second, wider definition.
      by_function = Hash(Int32, Array(ForwardMatch)).new { |h, k| h[k] = [] of ForwardMatch }
      matches.each do |match|
        best = nil.as(Int32?)
        best_span = Int32::MAX
        functions.each_with_index do |func, idx|
          next unless func.body_start < match.pos && match.pos < func.body_end
          span = func.body_end - func.body_start
          if span < best_span
            best_span = span
            best = idx
          end
        end
        by_function[best] << match if best
      end

      by_function.each do |func_idx, func_matches|
        func = functions[func_idx]
        param_index = parameter_positions(src, func)
        next if param_index.empty?

        body = if func_matches.any?(&.verb_pos)
                 Noir::JSLiteralScanner.blank_literals(src.slice(func.body_start + 1, func.body_end))
               else
                 ""
               end
        direct_positions = direct_statement_positions(src, func_matches, body, func.body_start + 1)
        rebind_cache = Hash(Tuple(String, String?), Bool).new

        forwards = [] of Forward
        seen_forwards = Set(Tuple(String?, Int32?, Int32, String, String)).new
        func_matches.each do |match|
          if match.verb_pos
            next unless direct_positions.includes?(src.byte(match.pos))
            path_parameter = parse_path_expression(match.path_expr).try(&.[0])
            key = {match.receiver, path_parameter}
            next if rebind_cache.fetch(key) { |binding| rebind_cache[binding] = rebinds?(body, binding[0], binding[1]) }
          end
          forward = build_forward(file, src, match, param_index)
          next unless forward
          key = {forward.verb, forward.verb_arg, forward.path_arg, forward.path_before, forward.path_after}
          next unless seen_forwards.add?(key)
          forwards << forward
        end
        next if forwards.empty?
        router_arg = param_index[forwards.first.receiver]?
        next unless router_arg && router_arg >= 0

        has_plain_chain = forwards.any? { |forward| forward.chain && forward.path_before.empty? && forward.path_after.empty? }
        has_plain_verb = forwards.any? { |forward| !forward.chain && forward.path_before.empty? && forward.path_after.empty? }
        specs[func.name] = HelperSpec.new(func.name, file, func.local_name, func.params_open, src.slice(func.params_open + 1, func.params_close).includes?("..."), router_arg, forwards, has_plain_chain, has_plain_verb)
        @logger.debug "Indexed Express route helper #{file}:#{func.name} (#{forwards.size} forward(s))"
      end

      specs
    end

    private def forward_matches(src : Noir::CharOffsets) : Array(ForwardMatch)
      matches = [] of ForwardMatch
      bytes = src.content.to_slice
      src.content.scan(FORWARD_CALL_RE) do |m|
        # The pattern puts only `\s*` between the call's `(` and group 4.
        open_byte = m.byte_begin(4) - 1
        while open_byte > 0 && bytes[open_byte].unsafe_chr.ascii_whitespace?
          open_byte -= 1
        end
        next unless bytes[open_byte] == '('.ord.to_u8
        matches << ForwardMatch.new(src.begin(m), src.char(open_byte), m[1], m[2]?, m[3]?, m[4])
      end
      matches
    end

    private def build_forward(file : String, src : Noir::CharOffsets, match : ForwardMatch,
                              param_index : Hash(String, Int32)) : Forward?
      return unless param_index.has_key?(match.receiver)

      return unless match.receiver.matches?(ROUTER_PARAM_RE)

      verb : String? = nil
      verb_arg : Int32? = nil
      if verb_var = match.verb_var
        verb_arg = param_index[verb_var]?
        return unless verb_arg && verb_arg >= 0
      elsif literal_verb = match.literal_verb
        verb = literal_verb.downcase
      else
        return
      end

      path_parameter, before, after = parse_path_expression(match.path_expr) || return
      path_arg = param_index[path_parameter]?
      return unless path_arg && path_arg >= 0

      arguments = if close = Noir::JSLiteralScanner.find_matching_paren(src, match.open_paren)
                    Noir::TopLevelSplit.split(src.slice(match.open_paren + 1, close), ',', Noir::TopLevelSplit::Rules::JS_POSITIONAL_ARGS)
                      .reject(&.blank?).skip(match.verb_pos ? 0 : 1)
                  else
                    [] of String
                  end
      middleware = arguments.map { |arg| ForwardArgument.new(arg, param_index[arg.strip]?) }
      # The terminal argument may be passed through a transparent wrapper.
      text = arguments.last?.try(&.strip) || ""
      3.times do
        inner = Noir::JSHandlerResolver.unwrap(text, src.content, file) || break
        text = inner[0]
      end
      Forward.new(match.receiver, verb, verb_arg, path_arg, path_parameter, before, after,
        src.line(match.verb_pos || match.pos), middleware, param_index[text]?, !match.verb_pos.nil?)
    end

    # One match per verb link of `recv.route(path).v1(…).v2(…)`, positioned
    # at the head; `verb_pos` is the verb, where the parser puts the route.
    # Any link other than a verb call with arguments (`.foo(h)`, `[k](h)`,
    # `?.get(h)`, `.get()`) drops the whole chain.
    private def route_chain_matches(src : Noir::CharOffsets) : Array(ForwardMatch)
      matches = [] of ForwardMatch
      content = src.content
      return matches unless content.includes?("route")
      content.scan(ROUTE_CHAIN_RE) do |m|
        links = [] of ForwardMatch
        pos = m.byte_end(0)
        complete = true
        while link = CHAIN_LINK_RE.match_at_byte_index(content, pos, options: Regex::MatchOptions::ANCHORED)
          open = link[3]? ? link.byte_begin(3) : -1
          close = open >= 0 ? Noir::JSLiteralScanner.find_matching_paren_at_byte(content, open) : nil
          verb = link[2]?
          if close.nil? || verb.nil? || !HTTP_VERBS.includes?(verb) || content.byte_slice(open + 1, close - open - 1).blank?
            complete = false
            break
          end
          # `.all(auth)` is as often middleware as a handler: not forwarded.
          links << ForwardMatch.new(src.begin(m), src.char(open), m[1], nil, verb, m[2], src.char(link.byte_begin(2))) unless verb == "all"
          pos = close + 1
        end
        matches.concat(links) if complete
      end
      matches
    end

    # A route chain written directly in `func`'s body: at the top nesting
    # level and at the start of a statement, so no nested callback, arrow
    # or block can rebind the helper's parameters around it.
    private def direct_statement_positions(src : Noir::CharOffsets, matches : Array(ForwardMatch), code : String,
                                           start : Int32) : Set(Int32)
      positions = matches.compact_map { |match| src.byte(match.pos) if match.verb_pos }
      positions.uniq!
      positions.sort!
      direct = Set(Int32).new
      return direct if positions.empty?

      depth = 0
      balanced = true
      last_significant = nil.as(Char?)
      position_idx = 0
      start_byte = src.byte(start)
      reader = Char::Reader.new(code)
      while reader.has_next?
        while position_idx < positions.size && positions[position_idx] == start_byte + reader.pos
          if balanced && depth == 0 && (last_significant.nil? || last_significant.in?(';', '{', '}', ')'))
            direct << positions[position_idx]
          end
          position_idx += 1
        end

        char = reader.current_char
        case char
        when '(', '[', '{' then depth += 1
        when ')', ']', '}'
          depth -= 1
          balanced = false if depth < 0
        end
        last_significant = char unless char.whitespace?
        reader.next_char
      end

      direct
    end

    # The chain's router or path parameter assigned or redeclared anywhere in
    # the helper body (`app = express.Router()`, `base += '/x'`,
    # `[base] = …`, `let base`), so the call-site argument may not be what
    # the chain sees.
    private def rebinds?(body : String, receiver : String, path_parameter : String?) : Bool
      names = [receiver, path_parameter].compact
      names.any? do |name|
        n = Regex.escape(name)
        body.matches?(/(?<![\w$.])#{n}\s*(?:\*\*|<<|>>>?|&&|\|\||\?\?|[-+*\/%&|^])?=(?![=>])|(?:\+\+|--)\s*#{n}(?![\w$])|(?<![\w$.])#{n}\s*(?:\+\+|--)|\b(?:let|var|const|function|class)\s+#{n}(?![\w$])|[\[{][^\[\]{}=;]*(?<![\w$.])#{n}(?![\w$])[^\[\]{}=;]*[\]}]\s*=(?![=>])|\b(?:let|var|const)\s*[\[{][^=;]*(?<![\w$.])#{n}(?![\w$])/)
      end
    end

    # Fixed signatures let us follow each argument of the actual registration
    # to its source. A rest helper can build its stack at runtime. Preserve
    # the call-site evidence there and for the unresolved-prefix heuristic.
    private def helper_middleware(forward, spec, file, args, prefix)
      if spec.variadic || forward.middleware.empty? || prefix.includes?(Noir::JSMountPrefix::UNREAD)
        sources = args.each_with_index.compact_map do |(source, _), idx|
          {source, file} unless idx == spec.router_arg || idx == forward.verb_arg || idx == forward.path_arg || source.blank?
        end.to_a
      else
        sources = forward.middleware.compact_map do |step|
          if index = step.position
            args[index]?.try { |arg| {arg[0], file} }
          else
            {step.source, spec.file}
          end
        end
      end
      sources.map_with_index { |(source, path), i| RouteMiddleware.new(source, path, :helper, i == sources.size - 1) }
    end

    # `name` → the parameter itself; `` `/api${name}` `` → the parameter
    # wrapped in literal text. A template carrying anything other than a
    # single `${param}` interpolation is refused: the rest of it would have
    # to be guessed at.
    private def parse_path_expression(expr : String) : Tuple(String, String, String)?
      return {expr, "", ""} unless expr.starts_with?('`')
      m = expr[1...-1].match(/\A([^$`]*)\$\{\s*([A-Za-z_$][\w$]*)\s*\}([^$`]*)\z/)
      {m[2], m[1], m[3]} if m
    end

    private def function_defs(src : Noir::CharOffsets) : Array(FunctionDef)
      defs = [] of FunctionDef
      seen = Set(Int32).new

      FUNCTION_DEF_RES.each do |pattern|
        src.content.scan(pattern) do |m|
          params_open = src.end(m) - 1
          next unless seen.add?(params_open)

          params_close = Noir::JSLiteralScanner.find_matching_paren(src, params_open)
          next unless params_close

          body_start = src.index('{', params_close + 1)
          next unless body_start
          next if body_start - params_close > FUNCTION_GLUE_MAX
          next unless src.slice(params_close + 1, body_start).matches?(FUNCTION_GLUE_RE)

          body_end = Noir::JSLiteralScanner.find_matching_brace(src, body_start)
          next unless body_end

          member = m[0].match(/([\w$]+(?:\s*\.\s*[\w$]+)+)\s*=/)
          local_name = member.try(&.[1].gsub(/\s+/, "")) || m[1]
          defs << FunctionDef.new(m[1], local_name, params_open, params_close, body_start, body_end)
        end
      end

      defs
    end

    # Parameter name → positional index. A rest parameter contributes the
    # positions its positional destructuring assigns inside the body.
    private def parameter_positions(src : Noir::CharOffsets, func : FunctionDef) : Hash(String, Int32)
      positions = Hash(String, Int32).new
      params = Noir::TopLevelSplit.split_spans(src.slice(func.params_open + 1, func.params_close), ',',
        Noir::TopLevelSplit::Rules::JS_POSITIONAL_ARGS)

      rest_name : String? = nil
      params.each_with_index do |entry, idx|
        text = entry[0].strip
        next if text.empty?
        if text.starts_with?("...")
          rest_name = text[3..].strip.split(/[\s:=]/).first?
          break
        end
        # Destructured or defaulted parameters have no positional name to
        # forward; they still occupy their position.
        next unless text =~ /\A([A-Za-z_$][\w$]*)\s*(?::|=|\z)/
        positions[$1] = idx
      end

      if rest = rest_name
        # `const controller = args[args.length - 1]`: a position from the end.
        body = src.slice(func.body_start, func.body_end + 1)
        body.scan(/(?:const|let|var)\s+([A-Za-z_$][\w$]*)\s*=\s*#{Regex.escape(rest)}\s*\[\s*#{Regex.escape(rest)}\s*\.\s*length\s*-\s*([1-9])\s*\]\s*[;\n]/) do |m|
          positions[m[1]] = -m[2].to_i unless positions.has_key?(m[1])
        end
        body.scan(REST_DESTRUCTURE_RE) do |m|
          next unless m[2] == rest
          m[1].split(',').each_with_index do |part, idx|
            name = part.strip
            next if name.empty? || name.starts_with?("...")
            next unless name =~ /\A([A-Za-z_$][\w$]*)\z/
            positions[name] = idx unless positions.has_key?(name)
          end
        end
      end

      positions
    end

    # ------------------------------------------------------------------
    # Call sites
    # ------------------------------------------------------------------

    # Helper call expressions reachable from `file`: helpers it defines
    # itself, helpers it destructures out of a relative import, and
    # `module.helper` property access on a whole-module import.
    private def callable_helpers(file : String, content : String, definitions : Hash(String, Hash(String, T)) = @helpers) forall T
      callables = [] of Tuple(String, T)

      if own = definitions[Noir::PathScope.expand(file)]?
        own.each_value { |spec| callables << {spec.local_name, spec} }
      end

      root = Noir::PathScope.longest_base(file, @base_paths) || @base_path

      NAMED_IMPORT_RES.each do |pattern|
        content.scan(pattern) do |m|
          specs = resolve_module(file, m[2], root).try { |target| definitions[target]? }
          next unless specs
          destructured_names(m[1]).each do |local, source|
            if spec = specs[source]?
              callables << {local, spec}
            end
          end
        end
      end

      # Whole-module imports, reachable two ways.
      module_specs = Hash(String, Hash(String, T)).new
      MODULE_IMPORT_RES.each do |pattern|
        content.scan(pattern) do |m|
          specs = resolve_module(file, m[2], root).try { |target| definitions[target]? }
          next unless specs
          module_specs[m[1]] = specs
          #   const routeHelpers = require('../helpers')
          #   routeHelpers.setupApiRoute(…)
          specs.each do |name, spec|
            callables << {spec.local_name == "module.exports" ? m[1] : "#{m[1]}.#{name}", spec}
          end
        end
      end

      #   const routeHelpers = require('../helpers')
      #   const { setupApiRoute } = routeHelpers
      # NodeBB writes it this way in every one of its 15 write-API route
      # modules, so the one-step `= require(...)` form above is not enough.
      unless module_specs.empty?
        # Brace-free body: with `[\s\S]*?` an earlier `const { id } = req.params;`
        # failed at `.params`, then stretched to the next `}` and swallowed
        # this destructuring.
        content.scan(/(?:const|let|var)\s*\{\s*([^{}]*?)\s*\}\s*=\s*([A-Za-z_$][\w$]*)\s*[;\n]/) do |m|
          specs = module_specs[m[2]]?
          next unless specs
          destructured_names(m[1]).each do |local, source|
            if spec = specs[source]?
              callables << {local, spec}
            end
          end
        end
      end

      callables.uniq { |entry| entry[0] }
    end

    # `{ a, b: c, d as e }` → `{local, exported}` pairs:
    # `[{"a","a"}, {"c","b"}, {"e","d"}]`.
    private def destructured_names(body : String) : Array(Tuple(String, String))
      names = [] of Tuple(String, String)
      body.split(',').each do |raw|
        item = raw.strip
        next if item.empty?
        if item =~ /\A([A-Za-z_$][\w$]*)\s+as\s+([A-Za-z_$][\w$]*)\z/
          names << {$2, $1}
        elsif item =~ /\A([A-Za-z_$][\w$]*)\s*:\s*([A-Za-z_$][\w$]*)\z/
          names << {$2, $1}
        elsif item =~ /\A([A-Za-z_$][\w$]*)\z/
          names << {$1, $1}
        end
      end
      names
    end

    # `setupApiRoute(` but not `helpers.setupApiRoute(` — the dotted form
    # is indexed under its own call expression, and matching both would
    # emit every route twice.
    private def call_regex(call_expr : String) : Regex
      @call_regex_cache.fetch(call_expr) do
        escaped = call_expr.split('.').map { |part| Regex.escape(part) }.join("\\s*\\.\\s*")
        @call_regex_cache[call_expr] = Regex.new("(?<![.\\w$])#{escaped}\\s*\\(")
      end
    end

    private def call_site_verb(forward : Forward, args : Array(Tuple(String, Int32))) : String?
      if verb = forward.verb
        return Noir::JSRouteExtractor.normalize_http_method(verb)
      end
      idx = forward.verb_arg
      return unless idx
      raw = args[idx]?.try(&.[0])
      return unless raw
      literal = string_literal(raw)
      return unless literal
      return unless HTTP_VERBS.includes?(literal.downcase)
      Noir::JSRouteExtractor.normalize_http_method(literal)
    end

    # The call-site argument the helper serves the request with, as an index
    # into `args`; nil unless it comes after the path.
    private def call_site_handler(forward : Forward, args : Array(Tuple(String, Int32))) : Int32?
      idx = forward.handler_arg || return
      idx += args.size if idx < 0
      idx if idx > forward.path_arg && idx < args.size
    end

    # The extractor's constants are file-wide. A parameter or reassignment
    # of the same name prevents using that value as a definite call argument.
    private def path_constants(file : String, content : String) : Hash(String, String)
      constants = Noir::JSRouteExtractor.file_string_constants(file, content, true)
      return constants if constants.empty?
      names = constants.keys.map(&.split('.').first).uniq!
      unique = Noir::JSMountPrefix.unique_bindings(content, file, names)
      constants.select { |key, _| unique.includes?(key.split('.').first) }
    end

    private def argument_value(raw : String, constants : Hash(String, String)?) : String?
      value = string_literal(raw) || constants.try(&.[raw]?)
      return value if value || !raw.starts_with?("process.env")
      default = Noir::JSMountPrefix.read(raw, constants || {} of String => String)
      default if default.includes?(Noir::JSMountPrefix::DEFAULT)
    end

    private def call_site_path(forward : Forward, raw : String, constants : Hash(String, String)?) : Tuple(String, Bool)
      value = argument_value(raw, constants)
      value = Noir::JSRouteExtractor.resolve_template(value, constants) if value && constants && raw.starts_with?('`')
      unread = value.nil? || value.includes?("${")
      value ||= "${" + forward.path_parameter + "}"
      path = forward.path_before + value + forward.path_after
      path = "/" + path if unread && forward.path_before.empty? && !path.starts_with?('/')
      {path, unread}
    end

    # A router mounted in the call-site file (`app.use('/shop', shop)`) has a
    # prefix this pass does not apply. A route chain registered on it, or on
    # a non-identifier receiver, is not reported rather than reported at the
    # root.
    private def mounted_here?(content : String, binding : String) : Bool
      return true unless binding.matches?(IDENTIFIER)
      content.matches?(/\.\s*use\s*\((?:[^()]|\([^()]*\))*?(?<![\w$.])#{Regex.escape(binding)}\s*[,)]/)
    end

    # `const app = express()`: served at the root. Any other router in a file
    # nobody mounts may be mounted anywhere, or nowhere.
    private def express_app?(content : String, binding : String) : Bool
      content.matches?(/\b(?:const|let|var)\s+#{Regex.escape(binding)}\s*=\s*express\s*\(\s*\)/)
    end

    # A quoted or backticked literal, with the quotes removed. Backticks
    # keep any `${…}` they carry: the optimizer normalises those into
    # `{name}` placeholders, exactly as it does for the generic parser.
    private def string_literal(raw : String) : String?
      text = raw.strip
      return unless text.size >= 2
      first = text[0]
      return unless first == '\'' || first == '"' || first == '`'
      return unless text[-1] == first
      body = text[1...-1]
      return if body.includes?(first)
      body
    end

    private def test_tree?(file : String) : Bool
      CodeLocator.instance.base_relative(file).matches?(TEST_TREE_RE)
    end

    # File-level mount prefixes recorded by `RouterMountScanner`, or a
    # single empty prefix when the file is not mounted anywhere.
    private def file_prefixes(file : String) : Array(String)
      prefixes = CodeLocator.instance.all(ExpressConstants.file_key(Noir::PathScope.expand(file)))
      prefixes.empty? ? [""] : prefixes
    end
  end
end
