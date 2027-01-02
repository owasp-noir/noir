require "../../engines/javascript_engine"
require "../../../miniparsers/import_graph"
require "../../../miniparsers/js_callee_extractor"
require "../../../miniparsers/js_handler_resolver"
require "../../../miniparsers/js_route_extractor"
require "../../../miniparsers/nest_route_table"
require "../../../miniparsers/ts_dto_resolver"
require "../../../miniparsers/ts_decorator_extractor"
require "../../../utils/top_level_split"
require "../../../utils/js_literal_scanner"

module Analyzer::Javascript
  class Nestjs < JavascriptEngine
    analyzer_for "js_nestjs"

    # Request-object fields read in handler bodies, paired with the param
    # type they map to. Iterated in this order when extracting params.
    REQUEST_OBJECT_FIELDS    = { {"query", "query"}, {"body", "body"}, {"headers", "header"}, {"params", "path"} }
    REQUEST_OBJECT_SOURCE_RE = Regex.union(".query", ".body", ".headers", ".params")

    # `matcher` is the compiled pattern; nil keeps the literal comparison for
    # an entry not fully read or whose meaning depends on the Nest version.
    # `plain_star` is set when the trailing `*` is known to be a plain
    # character there, so it stands for no other path. `versioned` is set when
    # it is compared with the route including its URI version (Nest 8 and 9).
    private record GlobalPrefixExclude, path : String, method : String? = nil, matcher : Regex? = nil, plain_star : Bool = false, versioned : Bool = false

    # The Nest an app installs. `drops_trailing_slash` says whether that
    # release reads the exclude `auth/` as `auth`; nil when its range spans
    # releases that disagree.
    private record NestVersion, major : Int32, drops_trailing_slash : Bool? do
      # Nest 10 is the first to compare excludes without the URI version.
      def versioned_excludes? : Bool
        major < 10
      end
    end

    # What a route's URL and verb no longer say, but a `setGlobalPrefix`
    # exclude is compared with: the URI version segment it was built with,
    # whether Nest's own path ends in a slash (`@Controller('auth')` +
    # `@Get()` is `/auth/`), and whether the decorator was `@All`.
    private record RouteShape, version : String?, trailing_slash : Bool, all : Bool

    private record GlobalPrefixConfig, prefix : String, excludes : Array(GlobalPrefixExclude), unread : Bool = false

    # `app.enableVersioning({...})`: whether the version is a URL segment
    # (URI, the default) or read from the request (HEADER, MEDIA_TYPE,
    # CUSTOM), plus the raw `defaultVersion` and version-header expressions.
    # `defaults` is `defaultVersion` read as literal versions (what a
    # controller with no version of its own serves under URI versioning) and
    # `prefix` the URI segment's lead (`v` unless `prefix:` says otherwise).
    private record VersioningConfig, uri : Bool, default_version : String?, header : String?,
      defaults : Array(String) = [] of String, prefix : String = "v", options_unread : Bool = false, type_unread : Bool = false, prefix_unread : Bool = false, known_defaults : Set(String)? = nil

    # Name of the `route_conditions` entry that carries a route's raw version
    # list from the per-file scan to `separate_header_versions`.
    VERSION_CONDITION = "nest:version"

    # `(bootstrap file, config)` for every `enableVersioning` in the scan.
    # Read before the parallel scan: the type decides each route's URL.
    @nest_versioning = [] of Tuple(String, VersioningConfig)
    @nest_app_roots : Array(String)? = nil
    # Every file that starts an HTTP app (`NestFactory.create(...)`): within
    # one project root, each config belongs to the app nearest its file.
    @nest_bootstraps = [] of String
    # File => the URI version segments (`v1`) its routes were given, so a
    # `RouterModule` path can go after the version.
    @nest_version_segments = {} of String => Set(String)
    @nest_route_shapes = {} of String => RouteShape
    @nest_version_mutex = Mutex.new
    # `@Module` classes per file (name => controller names), and the
    # endpoints `RouterModule` already prefixed (the global prefix must still
    # apply to those even when the path starts with it).
    @nest_module_decls = {} of String => Hash(String, Array(String))
    @router_prefixed = Set(String).new

    # Keep the scalar text the parser retained and whether its declaration
    # continued beyond the literal or interpolated a runtime expression.
    class LiteralValues < Hash(String, Array(String))
      getter unread = Set(String).new

      def store_literal(key : String, quote : String, value : String, continued : Bool)
        self[key] = [value]
        if continued || (quote == "`" && value.matches?(/(?<!\\)\$\{/))
          unread << key
        else
          unread.delete(key)
        end
      end
    end

    @nest_global_literals : LiteralValues? = nil
    # Module file => its literal table as an importer reads it
    # (`export_literals`). Filled from the parallel scan, so locked.
    @nest_export_literals = {} of String => LiteralValues
    # {exported name, module file} => where re-exports lead it.
    @nest_export_origins = {} of Tuple(String, String) => Tuple(String, String)?
    # Module file => every name it exports itself, literal or not.
    @nest_export_names = {} of String => Set(String)
    @nest_export_mutex = Mutex.new

    @nest_dtos : Noir::TsDtoResolver?

    # Extensions worth scanning for cross-file enum/object constants —
    # the enum may live in a `.ts` file even when the route-scan pass only
    # walks `.js`, so cast a wide net here.
    GLOBAL_LITERAL_EXTENSIONS    = DEFAULT_EXTENSIONS
    GLOBAL_LITERAL_EXTENSION_SET = GLOBAL_LITERAL_EXTENSIONS.map(&.downcase).to_set

    # Keep the original scan order because colliding project constants use
    # the first definition as their fallback. Re-filtering `all_files` in
    # each pre-pass made every Nest scan walk the full file map several times,
    # even though only JS/TS sources can contribute here.
    @nest_project_files : Array(String)? = nil

    private def nest_project_files : Array(String)
      @nest_project_files ||= all_files.select do |path|
        GLOBAL_LITERAL_EXTENSION_SET.includes?(File.extname(path).downcase)
      end
    end

    protected def route_placeholder_pattern : Regex
      Noir::URLPath::COLON_WORD
    end

    def analyze
      analyze_with_extensions([".js", ".jsx"])
    end

    # `export const routesV1 = {`: imported by controllers without `as const`.
    EXPORTED_OBJECT_CONST = /\bexport\s+const\s+[\w$]+\s*(?::[^=\n]+)?=\s*(?:Object\.freeze\s*\(\s*)?\{/

    # Scan every JS/TS source for `enum Foo { Bar = 'x' }` / `const Obj =
    # { k: 'v' } as const` definitions and keep only the DOTTED keys
    # (`Foo.Bar`, `Obj.k`) — those are the shape used cross-file as a
    # `@Controller`/`@Get` prefix. Bare-identifier consts are file-local
    # and collision-prone, so they stay per-file. Gated on `enum `, `as const`
    # or an exported object literal so most files are skipped outright.
    private def collect_global_literal_values : LiteralValues
      acc = LiteralValues.new
      ambiguous = Set(String).new
      nest_project_files.each do |path|
        next if ignored_nest_path?(path)
        content = read_file_content(path)
        next unless content.includes?("enum ") || content.includes?("as const") || content.matches?(EXPORTED_OBJECT_CONST)
        local = extract_literal_values(Noir::JSRouteExtractor.strip_js_comments(content))
        local.each do |key, value|
          next unless key.includes?(".")
          next if ambiguous.includes?(key)
          if previous = acc[key]?
            if previous != value || acc.unread.includes?(key) != local.unread.includes?(key)
              # The global table is only a fallback when the importing file
              # cannot bind a symbol precisely. A same-named enum/object in a
              # second app must not silently borrow the first app's route.
              acc.delete(key)
              acc.unread.delete(key)
              ambiguous << key
            end
            next
          end
          acc[key] = value
          acc.unread << key if local.unread.includes?(key)
        end
      rescue
        next
      end
      acc
    end

    NEST_BOOTSTRAP_CALL = /\bNestFactory\s*\.\s*create\s*[<(]/

    # Every `enableVersioning` in the scan, and (into `@nest_bootstraps`)
    # every file that bootstraps an HTTP app.
    private def collect_versioning_configs : Array(Tuple(String, VersioningConfig))
      configs = [] of Tuple(String, VersioningConfig)
      bootstraps = [] of String
      nest_project_files.each do |path|
        next if ignored_nest_path?(path)
        content = read_file_content(path)
        # Keep the original cheap gate for ordinary source files. The
        # comment/string-aware pass is only needed when a candidate marker
        # appears somewhere in the file.
        next unless content.includes?("enableVersioning") || content.includes?("NestFactory")
        source = Noir::JSRouteExtractor.strip_js_comments(content)
        code = Noir::JSLiteralScanner.blank_literals(source, preserve_template_expressions: true)
        versioning = code.includes?("enableVersioning")
        next unless versioning || code.includes?("NestFactory")
        bootstraps << path if code.matches?(NEST_BOOTSTRAP_CALL)
        next unless versioning
        literal_values = nil
        code.scan(/\.enableVersioning\s*\(/) do |match|
          open_paren = match.end(0) - 1
          next unless close_paren = Noir::JSRouteExtractor.find_matching_paren(source, open_paren)
          literal_values ||= file_literal_values(source, path)
          configs << {path, parse_versioning_options(source[(open_paren + 1)...close_paren], literal_values)}
        end
      rescue
        next
      end
      @nest_bootstraps = bootstraps.sort!
      configs.sort_by!(&.[0])
    end

    # The constants `code` (the file at `path`) can name: its own
    # declarations, then the plain literals its imports bind, then the
    # cross-file enum/object table.
    private def file_literal_values(code : String, path : String) : LiteralValues
      values = extract_literal_values(code)
      merge_literals(values, imported_literal_values(code, path), resolved_only: true)
      @nest_global_literals.try { |global| merge_literals(values, global) }
      values
    end

    private def merge_literals(into : LiteralValues, from : LiteralValues, resolved_only : Bool = false)
      from.each do |key, value|
        unread = from.unread.includes?(key)
        next if into.has_key?(key) || (resolved_only && unread)
        into[key] = value
        into.unread << key if unread
      end
    end

    # Literal values bound by the imports of `code` (the file at `path`),
    # keyed by the local name: `import { A as B }` binds `B` (and `B.key`
    # of an object or enum `A`), a default import the module's
    # `export default`, and `import * as ns` each `ns.A`. Named and default
    # imports follow re-exports. Scoped to this file, so two modules that
    # export the same name stay apart. Values a module does not declare as
    # a plain literal are kept marked unread.
    private def imported_literal_values(code : String, path : String) : LiteralValues
      bound = LiteralValues.new
      Noir::JSHandlerResolver.imports_of(code, path).each do |local, (specifier, exported)|
        target = Noir::JSHandlerResolver.resolve_specifier(path, specifier) || next
        if exported.nil? && !code.matches?(/\bimport\s+#{Regex.escape(local)}\s*(?:,|from\b)/)
          file, name = target, nil
        else
          file, name = export_origin(exported || "default", target) || next
        end
        table = export_literals(file)
        table.each do |key, value|
          local_key = if name.nil?
                        "#{local}.#{key}" unless key == "default"
                      elsif key == name
                        local
                      elsif key.starts_with?("#{name}.")
                        local + key[name.size..]
                      end
          next unless local_key
          bound[local_key] = value
          bound.unread << local_key if table.unread.includes?(key)
        end
      end
      bound
    rescue
      LiteralValues.new
    end

    private def export_origin(name : String, file : String) : Tuple(String, String)?
      key = {name, file}
      found, origin = @nest_export_mutex.synchronize { {@nest_export_origins.has_key?(key), @nest_export_origins[key]?} }
      return origin if found
      origin = declaring_file(name, file, 0) { |f, n| declares_literal?(f, n) }
      @nest_export_mutex.synchronize { @nest_export_origins[key] = origin }
    end

    # Whether `file` itself exports `name`, as a literal or otherwise: its
    # own export shadows what `export *` would bring in. A declaration the
    # module does not export answers no import.
    private def declares_literal?(file : String, name : String) : Bool
      export_literals(file)
      @nest_export_mutex.synchronize { @nest_export_names[file]? }.try(&.includes?(name)) || false
    end

    # The module at `file` without comments and with every function, class
    # and statement block body blanked (newlines kept), so a declaration
    # left in it is one the module binds: `function f() { const X = 'b' }`
    # does not stand for an exported `X`. Object literal and enum bodies stay.
    private def module_scope_code(file : String) : String
      code = Noir::JSRouteExtractor.strip_js_comments(read_file_content(file))
      code_only = Noir::JSLiteralScanner.blank_literals(code).to_slice
      scoped = code.to_slice.dup
      blanked = [] of Bool # per open brace: whether its body is blanked
      hidden = 0
      code_only.each_with_index do |byte, i|
        case byte
        when '{'.ord
          blank = hidden > 0 || !value_brace?(code_only, i)
          scoped[i] = 0x20_u8 if hidden > 0
          blanked << blank
          hidden += 1 if blank
        when '}'.ord
          hidden -= 1 if blanked.pop?
          scoped[i] = 0x20_u8 if hidden > 0
        else
          scoped[i] = 0x20_u8 if hidden > 0 && byte != 0x0a_u8
        end
      end
      String.new(scoped)
    end

    # Whether the `{` at byte `at` opens a value (an object literal or an
    # enum body) rather than a block: it follows `=`, `(`, `,`, `[`, `:`,
    # `?`, `|`, `&`, `export default` or `enum Name`.
    private def value_brace?(code : Bytes, at : Int32) : Bool
      last = at - 1
      while last >= 0 && code[last].unsafe_chr.ascii_whitespace?
        last -= 1
      end
      return false if last < 0
      return true if "=(,[:?|&".includes?(code[last].unsafe_chr)
      from = {last - 63, 0}.max
      String.new(code[from, last - from + 1]).scrub.matches?(/(?:\bdefault|\benum\s+[A-Za-z_$][\w$]*)\z/)
    end

    # `export default 'x'` or `export default NAME` ending its statement.
    EXPORT_DEFAULT_VALUE = /\bexport\s+default\s+(?:(['"])([^'"\n]*)\1|([A-Za-z_$][\w$]*))[ \t]*(?:as[ \t]+const[ \t]*)?(?:[;\r\n]|\z)/

    EXPORT_DECLARATION  = /\bexport\s+(?:declare\s+)?(default\s+)?(?:abstract\s+)?(?:async\s+)?(?:const\s+enum|const|let|var|function\s*\*?|class|enum|namespace)\s*([A-Za-z_$][\w$]*)/
    EXPORT_CLAUSE       = /\bexport\s+(?:type\s+)?\{([^{}]*)\}(?!\s*from\b)/
    BINDING_DECLARATION = /\b(const\s+enum|const|let|var|enum)\s+([A-Za-z_$][\w$]*)/

    # A module's literal table as an importer reads it: only the names the
    # module exports (`export const`, `export { a as b }`, `export
    # default`), each bound to one value for good. A bare name counts as
    # plain only when its literal ends the declaration, and the default
    # export is stored under `default`.
    private def export_literals(file : String) : LiteralValues
      if cached = @nest_export_mutex.synchronize { @nest_export_literals[file]? }
        return cached
      end
      source = Noir::JSLiteralScanner.blank_literals(Noir::JSRouteExtractor.strip_js_comments(read_file_content(file)))
      code = module_scope_code(file)
      bare = Noir::JSLiteralScanner.blank_literals(code)
      locals = extract_literal_values(code, strict: true)
      # A name declared twice at module scope is not pinned to one value.
      kinds = {} of String => String
      bare.scan(BINDING_DECLARATION) { |m| kinds[m[2]] = kinds.has_key?(m[2]) ? "var" : m[1] }

      names = Set(String).new
      bindings = [] of Tuple(String, String) # {exported, local}
      bare.scan(EXPORT_DECLARATION) do |m|
        next if m[1]?
        names << m[2]
        bindings << {m[2], m[2]}
      end
      names << "default" if bare.matches?(/\bexport\s+default\b/)
      bare.scan(EXPORT_CLAUSE) do |m|
        m[1].split(',').each do |entry|
          parts = entry.strip.split(/\s+as\s+/)
          local = parts[0].strip
          next if local.empty? || local.starts_with?("type ")
          exported = (parts[1]? || local).strip
          names << exported
          bindings << {exported, local} unless exported == "default"
        end
      end

      table = LiteralValues.new
      bindings.each do |exported, local|
        next unless pinned_binding?(source, local, kinds[local]?)
        locals.each do |key, value|
          exported_key = if key == local
                           exported
                         elsif key.starts_with?("#{local}.")
                           exported + key[local.size..]
                         end
          next unless exported_key
          table[exported_key] = value
          table.unread << exported_key if locals.unread.includes?(key)
        end
      end
      if export_default = code.match(EXPORT_DEFAULT_VALUE)
        if literal = export_default[2]?
          table.store_literal("default", "'", literal, false)
        elsif (local = export_default[3]?) && (value = locals[local]?) && !locals.unread.includes?(local) && pinned_binding?(source, local, kinds[local]?)
          table["default"] = value
        end
      end
      @nest_export_mutex.synchronize do
        @nest_export_names[file] = names
        @nest_export_literals[file] = table
      end
    rescue
      LiteralValues.new
    end

    ASSIGN_OPERATOR = /\s*(?:\*\*|<<|>>>?|&&|\|\||\?\?|[-+*\/%&|^])?=(?![=>])/

    # Whether the module-scope binding `name`, declared as `kind`, keeps the
    # one value its declaration gives it: a `const` or `enum`, or a
    # `let`/`var` that nothing in `source` (the whole module, comments
    # stripped and literals blanked) assigns again. Its members must not be
    # written either. Anything unsure counts as not pinned.
    private def pinned_binding?(source : String, name : String, kind : String?) : Bool
      return false unless kind
      id = Regex.escape(name)
      return false if source.matches?(/(?<![\w$.])#{id}\s*(?:\??\.\s*[\w$]+|\[[^\]]*\])+#{ASSIGN_OPERATOR.source}/)
      return false if source.matches?(/\b(?:Object\s*\.\s*(?:assign|defineProperty|defineProperties|setPrototypeOf)\s*\(|delete\s+)\s*#{id}(?![\w$])/)
      return true unless kind == "let" || kind == "var"
      return false if source.matches?(/(?:\+\+|--)\s*#{id}(?![\w$])|(?<![\w$.])#{id}\s*(?:\+\+|--)/)
      return false if source.matches?(/\bfor\s*\(\s*#{id}\s+(?:of|in)\b/)
      source.scan(/(?<![\w$.])#{id}#{ASSIGN_OPERATOR.source}/) do |m|
        from = {m.begin(0) - 32, 0}.max
        return false unless source[from...m.begin(0)].matches?(/\b(?:let|var)\s+\z/)
      end
      # Destructuring: `[A, B] = pair`, `({ A } = obj)`.
      source.scan(/[\[{]([^\[\]{}]*)[\]}]\s*=(?![=>])/) do |m|
        return false if m[1].matches?(/(?<![\w$.])#{id}(?![\w$])/)
      end
      true
    end

    # `enableVersioning()` defaults to URI. A CUSTOM extractor's header is
    # the `headers[...]` key it reads.
    private def parse_versioning_options(args : String, literal_values : LiteralValues) : VersioningConfig
      declared_type = args.match(/\btype\s*:\s*VersioningType\.(\w+)/).try(&.[1])
      type = declared_type || "URI"
      options_unread = (!args.strip.empty? && !args.strip.starts_with?('{')) || args.includes?("...")
      type_unread = declared_type.nil? && args.matches?(/\btype\s*[:,}]/)
      prefix_expr = args.match(/\bprefix\s*:\s*([^,}]+)/).try(&.[1].strip)
      prefix_unread = prefix_expr && prefix_expr != "false" && (!prefix_expr.matches?(/\A(['"`])[^'"`]*\1\z/) || prefix_expr.includes?("${"))
      default_version = args.match(/\bdefaultVersion\s*:\s*(\[[^\]]*\]|[^,\n}]+)/).try(&.[1].strip)
      header = args.match(/\bheader\s*:\s*([^,\n}]+)/) || args.match(/\bheaders\s*\[\s*([^\]]+?)\s*\]/)
      known_defaults = default_version.try { |expr| established_versions(expr, literal_values) }
      VersioningConfig.new(type == "URI", default_version, header.try(&.[1].strip),
        default_version.try { |expr| literal_versions(expr, literal_values) } || [] of String, versioning_prefix(args), options_unread, type_unread, !!prefix_unread, known_defaults)
    end

    # `defaultVersion: '1'` / `['1', '2']` / `VERSION_NEUTRAL` /
    # `API_VERSION` (a constant of the bootstrap's file or an imported enum
    # member): the literal versions. An identifier this scan cannot see the
    # value of is dropped rather than rendered as `v<IDENT>`.
    private def literal_versions(expr : String, literal_values : LiteralValues) : Array(String)
      versions = [] of String
      expr.scan(/(['"`])([^'"`]+)\1|\b(VERSION_NEUTRAL|\d[\w.]*)\b|([A-Za-z_$][\w$.]*)/) do |match|
        values = match[4]? ? (literal_values[match[4]]? || [] of String) : [match[2]? || match[3]]
        values.each { |version| versions << version unless versions.includes?(version) }
      end
      versions
    end

    # `prefix: 'v'` (the default), `prefix: false` (bare version), or a
    # template whose interpolations are a deployment context path
    # (`${CONTEXT_PATH}v`): those resolve from the environment, empty unless
    # configured, so only the literal text is kept.
    private def versioning_prefix(args : String) : String
      match = args.match(/\bprefix\s*:\s*(false\b|(['"`])([^'"`]*)\2)/)
      return "v" unless match
      return "" if match[1] == "false"
      match[3].gsub(/\$\{[^}]*\}/, "")
    end

    # The `enableVersioning` governing `path`: the one of its app (see
    # `app_config_for`). Nil (no bootstrap seen, or another app's) keeps the
    # URI reading with no default version: one app's `defaultVersion` does
    # not move a sibling app's controllers.
    private def versioning_for(path : String) : VersioningConfig?
      app_config_for(path, @nest_versioning)
    end

    # The config of `entries` (`{file it was read from, config}`) that governs
    # `path`. Within `path`'s project root the anchors are the app bootstraps
    # and the config files; the ones sharing the most directories with `path`
    # are its app, and their config counts only when they agree on one. A
    # lone config outside every root governs the whole scan.
    private def app_config_for(path : String, entries : Array(Tuple(String, T))) : T? forall T
      return if entries.empty?
      roots = nest_app_roots
      root = nest_app_root_for(path, roots)
      anchors = (@nest_bootstraps + entries.map(&.[0])).uniq!.select { |anchor| nest_app_root_for(anchor, roots) == root }
      if anchors.empty?
        values = entries.map(&.[1]).uniq!
        return values.first if values.size == 1 && entries.all? { |(file, _)| nest_app_root_for(file, roots).empty? }
        return
      end
      best = anchors.max_of { |anchor| shared_dir_depth(anchor, path) }
      nearest = anchors.select { |anchor| shared_dir_depth(anchor, path) == best }
      found = entries.select { |(file, _)| nearest.includes?(file) }.map(&.[1]).uniq!
      found.size == 1 ? found.first : nil
    end

    # How many leading directories `a` and `b` share.
    private def shared_dir_depth(a : String, b : String) : Int32
      dirs_a = File.dirname(a).split('/')
      dirs_b = File.dirname(b).split('/')
      depth = 0
      while depth < dirs_a.size && depth < dirs_b.size && dirs_a[depth] == dirs_b[depth]
        depth += 1
      end
      depth
    end

    # Nest's own markers plus Nx application projects (`project.json` with
    # `"projectType": "application"`, often with no package.json of its own),
    # and each `-b` base when several are given.
    private def nest_app_roots : Array(String)
      @nest_app_roots ||= begin
        roots = discover_js_project_roots(app_root_markers, NEST_CONFIG_BASENAMES)
        get_files_by_basename("project.json").each do |file|
          next if ignored_nest_path?(file)
          next unless read_file_content(file).matches?(/"projectType"\s*:\s*"application"/)
          add_project_root(roots, File.dirname(file))
        rescue
          next
        end
        if @normalized_base_paths.size > 1
          @normalized_base_paths.each { |(_, base)| roots << base unless roots.includes?(base) }
        end
        roots
      end
    end

    # Header-style versioning leaves the URL alone, so controllers of
    # different versions serve one address (`/v2/schedules` in
    # `SchedulesController_2024_04_15` and `_2024_06_11`). Unioned into one
    # row, the first file's handler would stand for both and the guards of
    # both would merge. The route an unversioned request reaches (no
    # version, VERSION_NEUTRAL, or one that includes `defaultVersion`) keeps
    # the plain row; every other version is kept apart by a route condition
    # and, when the header name resolves, a header param naming its version.
    private def separate_header_versions(result : Array(Endpoint))
      return unless result.any? { |endpoint| version_condition(endpoint) }

      constants : Hash(String, String)? = nil
      result.each_index.group_by { |idx| {result[idx].method, result[idx].url} }.each_value do |idxs|
        next unless idxs.any? { |idx| version_condition(result[idx]) }
        shared = idxs.map { |idx| result[idx].handler.try(&.name) }.uniq!.size > 1
        constants ||= project_constants if shared
        idxs.each do |idx|
          endpoint = result[idx]
          next unless condition = version_condition(endpoint)
          endpoint.route_conditions = [] of Param
          if shared && (table = constants)
            config = versioning_for(endpoint.details.code_paths.first?.try(&.path) || "")
            versions = condition.value.split(',').flat_map { |version| resolve_constant(version, table) }
            defaults = config.try(&.default_version).try { |expr| resolve_constant(expr, table).map(&.[0]) } || [] of String
            unless versions.any? { |(value, _)| value == "VERSION_NEUTRAL" || defaults.includes?(value) }
              endpoint.route_conditions = [Param.new(VERSION_CONDITION, versions.map(&.[0]).join(","), "header")]
              # A request sends one version; the first one this route serves.
              header = config.try(&.header).try { |expr| resolve_constant(expr, table).first? }
              endpoint.push_param(Param.new(header[0], versions.first[0], "header")) if header && header[1] && !versions.empty?
            end
          end
          result[idx] = endpoint
        end
      end
    end

    private def version_condition(endpoint : Endpoint) : Param?
      endpoint.route_conditions.find { |param| param.name == VERSION_CONDITION }
    end

    # Every `const NAME = <expr>` in the scan, first definition wins. Version
    # and header constants are usually imported (`@calcom/platform-constants`)
    # and re-cast (`VERSION_X as unknown as VersionValue`), so the per-file
    # literal table cannot see them.
    PROJECT_CONST_RE = /\bconst\s+([A-Za-z_$][\w$]*)\s*(?::[^=\n]+)?=\s*(\[[^\]]*\]|[^;\n]+)/

    private def project_constants : Hash(String, String)
      table = {} of String => String
      nest_project_files.each do |path|
        next if ignored_nest_path?(path)
        content = read_file_content(path)
        next unless content.includes?("const ")
        content.scan(PROJECT_CONST_RE) { |match| table[match[1]] ||= match[2].strip }
      rescue
        next
      end
      table
    end

    # The values `expr` stands for, each with whether it reached a string
    # literal; an identifier that resolves no further stays as itself.
    private def resolve_constant(expr : String, table : Hash(String, String), depth : Int32 = 0) : Array(Tuple(String, Bool))
      # `VERSION_X as unknown as VersionValue` is VERSION_X.
      text = expr.strip.sub(/\A([A-Za-z_$][\w$.]*|(['"`])[^'"`]*\2)\s+as\s[\s\S]*\z/, "\\1")
      if literal = text.match(/\A(['"`])([^'"`]*)\1\z/)
        return [{literal[2], true}]
      end
      if text.starts_with?("[") && text.ends_with?("]")
        return split_top_level(text[1...-1], ',').reject(&.blank?).flat_map { |part| resolve_constant(part, table, depth + 1) }
      end
      bound = table[text]? if depth < 8
      bound ? resolve_constant(bound, table, depth + 1) : [{text, false}]
    end

    protected def analyze_with_extensions(extensions : Array(String)) : Array(Endpoint)
      result = [] of Endpoint
      static_dirs = [] of Hash(String, String)
      include_callee = callees_needed?
      # `(bootstrap file, config)` for every `setGlobalPrefix` in the scan,
      # not just the first one seen. Two NestJS apps under one scan base each
      # set their own prefix, and only the file they live beside tells them
      # apart.
      global_prefix_holder = [] of Tuple(String, GlobalPrefixConfig)
      global_prefix_mutex = Mutex.new

      # Resolve enum/object constants used cross-file as `@Controller(...)`
      # prefixes before the parallel scan so each file's per-file literal
      # table can fall back to them (immich mounts every asset/user/...
      # controller via `@Controller(RouteKey.User)` where `RouteKey` lives
      # in `src/enum.ts`). Built once, single-fiber, then read-only.
      @nest_global_literals = collect_global_literal_values
      @nest_dtos = Noir::TsDtoResolver.new(dto_literal_keys) { |path| read_file_content(path) } if reads_dto?
      @nest_versioning = collect_versioning_configs

      parallel_file_scan(extensions) do |path|
        next if ignored_nest_path?(path)
        analyze_nestjs_file(path, result, static_dirs, include_callee, global_prefix_holder, global_prefix_mutex)
      end

      separate_header_versions(result)

      # Process static directories to create endpoints for static files
      process_js_static_dirs(static_dirs, result)

      # `RouterModule.register([{ path, module }])` mounts a module's
      # controllers under `path`; the global prefix then goes on top of it.
      apply_router_module_prefixes(result)

      # Apply discovered global prefixes (`app.setGlobalPrefix('api')`)
      # — the bootstrap call mounts every controller under that prefix.
      # Unknown settings must not change how competing literal settings
      # are selected. Attribute them using the same bootstrap scope.
      unread, literal = global_prefix_holder.partition { |_, config| config.unread }
      unless unread.empty?
        result.map! do |endpoint|
          file = endpoint.details.code_paths.first?.try(&.path)
          config = file && app_config_for(file, global_prefix_holder)
          endpoint.mark_resolution("prefix") if config && config.unread && !global_prefix_excluded?(endpoint, config.excludes)
          endpoint
        end
      end
      apply_global_prefixes(result, literal + unread.reject { |_, config| config.prefix.empty? })

      result
    end

    ROUTER_REGISTER_CALL = /\bRouterModule\s*\.\s*register\s*\(/
    MODULE_DECORATOR     = /@Module\s*\(/
    MODULE_CLASS         = /\bclass\s+(\w+)/
    STRING_LITERAL       = /(['"`])(?:(?!\1)[^\\\n]|\\.)*\1/
    # {module file, module name, full mount path, whether it is unread}
    private alias RouterMounts = Array(Tuple(String, String, String?, Bool))

    # Prefix the controllers of every module `RouterModule.register` mounts.
    # A controller is identified by (declaring file, class name): two
    # controllers may share a class name in different modules (hedgedoc's
    # private and public `NotesController`). Only a module's own
    # `controllers` array is prefixed, as in Nest; `children` nest paths.
    # A controller listed by several modules is served once per mount path,
    # and also at its plain path when a module that lists it is not mounted,
    # or is part of another app that does not mount it.
    private def apply_router_module_prefixes(result : Array(Endpoint))
      files = nest_project_files.reject { |path| ignored_nest_path?(path) }
      tables = Noir::NestRouteTable.new(files, ->(path : String) { read_file_content(path) }, ->(path : String, name : String) { module_decls(path).has_key?(name) })
      calls = [] of Tuple(RouterMounts, RouterMounts?)
      # Where each module is mounted, and the files with a call not fully read.
      registering = Hash(Tuple(String, String), Set(String)).new { |all, mod| all[mod] = Set(String).new }
      unread_files = Set(String).new
      files.each do |path|
        content = read_file_content(path)
        next unless content.includes?("RouterModule")
        code = Noir::JSRouteExtractor.strip_js_comments(content)
        masked = code.gsub(STRING_LITERAL) { |lit| " " * lit.size }
        masked.scan(ROUTER_REGISTER_CALL) do |match|
          open_paren = match.end(0) - 1
          close_paren = Noir::JSRouteExtractor.find_matching_paren(masked, open_paren) || next
          arg = code[(open_paren + 1)...close_paren].strip
          arg = routes_array_for(arg, path, code) if arg.matches?(/\A[A-Za-z_$][\w$]*\z/)
          found = RouterMounts.new
          collect_router_mounts(arg, "", path, file_literal_values(code, path), code, found, 0) if arg
          table = tables.mounts(path, code.char_index_to_byte_index(open_paren) || 0).try(&.map { |mount| {mount.file, mount.name, mount.path, mount.path.nil?} })
          calls << {found, table}
          registrar = Noir::PathScope.expand(path)
          (table || found).each { |mount| registering[{Noir::PathScope.expand(mount[0]), mount[1]}] << registrar }
          unread_files << registrar unless table
        end
      rescue
        next
      end
      mounts = settle_router_mounts(calls, tables)
      return if mounts.empty?

      unread_controllers = Set(Tuple(String, String)).new
      mounted = Set(Tuple(String, String)).new
      dynamic_modules = Set(Tuple(String, String)).new
      paths_by_controller = {} of Tuple(String, String) => Hash(String, Bool)
      mounts.each do |file, name, prefix, unread|
        mod = {Noir::PathScope.expand(file), name}
        keys = module_controller_keys(file, name)
        if prefix
          mounted << mod
          keys.each do |key|
            paths = (paths_by_controller[key] ||= {} of String => Bool)
            paths[prefix] = unread && paths.fetch(prefix, true)
          end
        else
          dynamic_modules << mod
          unread_controllers.concat(keys)
        end
      end
      return if paths_by_controller.empty? && unread_controllers.empty?

      # The module path belongs to one app: another that reaches the module,
      # but no call that mounts it, serves it as is. Only told when each such
      # call is known to run in some app.
      apps = tables.apps(files.reject { |path| base_relative_path(path).matches?(/(?:\A|\/)(?:tests?|e2e)\//) })
        .map { |app| {app, app.map(&.[0]).to_set} }
      served_plain = ->(mod : Tuple(String, String)) do
        calls_at = registering[mod]
        calls_at.all? { |file| apps.any?(&.[1].includes?(file)) } &&
        apps.any? { |app, app_files| app.includes?(mod) && !app_files.intersects?(calls_at) && !app_files.intersects?(unread_files) }
      end

      # Controllers a module that is not mounted also lists: still served
      # at their own path.
      plain = Set(Tuple(String, String)).new
      files.each do |path|
        next unless read_file_content(path).includes?("@Module")
        module_decls(path).each_key do |name|
          mod = {Noir::PathScope.expand(path), name}
          next if mounted.includes?(mod) && !served_plain.call(mod)
          module_controller_keys(path, name).each do |key|
            plain << key
            unread_controllers.delete(key) unless dynamic_modules.includes?(mod)
          end
        end
      end

      extra = [] of Endpoint
      result.each_with_index do |endpoint, idx|
        handler = endpoint.handler || next
        file = Noir::PathScope.expand(handler.path || next)
        key = {file, handler.name.partition('.')[0]}
        unless paths = paths_by_controller[key]?
          result[idx] = endpoint.mark_resolution("prefix") if unread_controllers.includes?(key)
          next
        end
        original = endpoint
        paths.each_with_index do |(prefix, unread), i|
          prefixed = original
          prefixed.mark_resolution("prefix") if unread
          prefixed.url = join_router_prefix_after_version(prefix, original.url, handler.path)
          route_shape(original).try { |shape| store_route_shape(prefixed, shape) }
          @router_prefixed << router_prefixed_key(prefixed)
          if i == 0
            result[idx] = prefixed
          else
            extra << prefixed
          end
        end
        if plain.includes?(key)
          original.mark_resolution("prefix") if unread_controllers.includes?(key)
          extra << original
        end
      end
      result.concat(extra)
    end

    # Each call's mounts as its table was read, or as the registering file
    # alone shows them. The latter stand where the table has a runtime path,
    # and for a module other calls may mount too: nothing tells which one Nest
    # runs last, so without them its prefix is left unread.
    private def settle_router_mounts(calls : Array(Tuple(RouterMounts, RouterMounts?)), tables : Noir::NestRouteTable) : RouterMounts
      key = ->(mount : Tuple(String, String, String?, Bool)) { {Noir::PathScope.expand(mount[0]), mount[1]} }
      counts = calls.flat_map { |found, table| (found + (table || found)).map(&key).uniq! }.tally
      once = ->(mount : Tuple(String, String, String?, Bool)) { counts[key.call(mount)] == 1 && !tables.doubtful?(mount[1]) }
      plain = calls.flat_map(&.[0]).map(&key).to_set
      calls.flat_map do |found, table|
        next found if table.nil? || (found.present? && table.any?(&.[3]))
        table.compact_map { |mount| once.call(mount) ? mount : ({mount[0], mount[1], nil, true} unless plain.includes?(key.call(mount))) } + found.reject(&once)
      end
    end

    private def router_prefixed_key(endpoint : Endpoint) : String
      cp = endpoint.details.code_paths.first?
      "#{cp.try(&.path)}:#{cp.try(&.line)}:#{endpoint.method}:#{endpoint.url}"
    end

    # Nest builds `/{global}/v{n}/{module path}/{controller}`: the module
    # path goes after a URI version segment.
    private def join_router_prefix_after_version(prefix : String, url : String, file : String?) : String
      segments = file && @nest_version_mutex.synchronize { @nest_version_segments[file]? }
      relative = url.lchop('/')
      if segments && (segment = segments.find { |seg| relative == seg || relative.starts_with?("#{seg}/") })
        return "/#{segment}" + join_router_prefix(prefix, relative[segment.size..].presence || "/")
      end
      join_router_prefix(prefix, url)
    end

    # `[{ path, module, children: [...] }, ...]` into (module, full path).
    private def collect_router_mounts(text : String, parent : String?, file : String,
                                      literals : LiteralValues, code : String,
                                      mounts : Array(Tuple(String, String, String?, Bool)), depth : Int32, parent_unread : Bool = false)
      return if depth > 6 || !text.starts_with?("[") || !text.ends_with?("]")
      split_top_level(text[1...-1], ',').each do |element|
        element = element.strip
        next unless element.starts_with?("{") && element.ends_with?("}")
        path_expr = module_name = children = nil
        split_top_level(element[1...-1], ',').each do |prop|
          key, _, value = prop.partition(':')
          case key.strip
          when "path"     then path_expr = value.strip
          when "module"   then module_name = value.strip
          when "children" then children = value.strip
          end
        end
        path, unread = (expr = path_expr) ? router_path_literal(expr, file, literals, code) : {"", false}
        unread ||= parent_unread
        full = parent && path && join_router_prefix(parent, path)
        if (name = module_name) && name.matches?(/\A\w+\z/)
          if declared = module_file_for(name, file, code)
            mounts << {declared[0], declared[1], full, unread}
          end
        end
        if kids = children
          collect_router_mounts(kids, full, file, literals, code, mounts, depth + 1, unread)
        end
      end
    end

    # `const routes: Routes = [...]` behind `RouterModule.register(routes)`,
    # declared in this file.
    private def routes_array_for(name : String, file : String, code : String) : String?
      decl = code.match(/\b(?:const|let|var)\s+#{Regex.escape(name)}\s*(?::[^=\n]+)?=\s*\[/) || return
      open = decl.end(0) - 1
      close = Noir::JSLiteralScanner.find_matching_bracket(code, open) || return
      code[open..close]
    end

    private def router_path_literal(expr : String, file : String, literals : LiteralValues, code : String) : Tuple(String?, Bool)
      if lit = expr.match(/\A(['"`])([^'"`$]*)\1\z/)
        return {lit[2], false}
      end
      return {nil, true} unless expr.matches?(/\A[\w$.]+\z/)
      # An imported value that is not a plain literal is kept, marked.
      table = literals.has_key?(expr) ? literals : imported_literal_values(code, file)
      value = table[expr]?.try(&.first?)
      {value, value.nil? || table.unread.includes?(expr)}
    end

    private def join_router_prefix(prefix : String, url : String) : String
      base = prefix.empty? ? "" : "/#{prefix.strip('/')}"
      base = "" if base == "/"
      rest = url == "/" ? "" : (url.starts_with?("/") ? url : "/#{url}")
      joined = "#{base}#{rest}"
      joined.empty? ? "/" : joined
    end

    # {file, module name} of the `@Module` class `name` in the routes file:
    # declared there, or imported from a relative module (followed through
    # re-exports). An alias import or a package import resolves to nothing.
    private def module_file_for(name : String, routes_file : String, code : String) : Tuple(String, String)?
      return {routes_file, name} if module_decls(routes_file).has_key?(name)
      code.scan(NAMED_IMPORT) do |imp|
        declared = imported_name(imp[1], name) || next
        next unless imp[2].starts_with?('.')
        target = Noir::ImportGraph.resolve_relative_import(routes_file, imp[2], boundary: import_boundary_for(routes_file)) || next
        return declaring_module_file(declared, target, 0)
      end
      nil
    end

    private def declaring_module_file(name : String, file : String, depth : Int32) : Tuple(String, String)?
      declaring_file(name, file, depth) { |f, n| module_decls(f).has_key?(n) }
    end

    # {file, name} where `declares` finds `name` exported by `file`,
    # following `export { a as name } from` and `export * from` (barrel
    # `index` files) up to four hops.
    private def declaring_file(name : String, file : String, depth : Int32, &declares : String, String -> Bool) : Tuple(String, String)?
      return {file, name} if declares.call(file, name)
      return if depth >= 4
      content = read_file_content(file)
      content.scan(NAMED_REEXPORT) do |m|
        declared = imported_name(m[1], name) || next
        target = Noir::ImportGraph.resolve_relative_import(file, m[2], boundary: import_boundary_for(file)) || next
        return declaring_file(declared, target, depth + 1, &declares)
      end
      content.scan(STAR_REEXPORT) do |m|
        target = Noir::ImportGraph.resolve_relative_import(file, m[1], boundary: import_boundary_for(file)) || next
        if found = declaring_file(name, target, depth + 1, &declares)
          return found
        end
      end
      nil
    rescue
      nil
    end

    # `@Module({ controllers: [...] })` classes of a file: name => controller
    # names. Read once per file.
    private def module_decls(file : String) : Hash(String, Array(String))
      @nest_module_decls[file]? || (@nest_module_decls[file] = begin
        found = {} of String => Array(String)
        content = read_file_content(file)
        if content.includes?("@Module")
          code = Noir::JSRouteExtractor.strip_js_comments(content)
          code.scan(MODULE_DECORATOR) do |match|
            open_paren = match.end(0) - 1
            close_paren = Noir::JSRouteExtractor.find_matching_paren(code, open_paren) || next
            klass = code[(close_paren + 1)..].match(MODULE_CLASS) || next
            list = code[open_paren...close_paren].match(/\bcontrollers\s*:\s*\[([^\]]*)\]/)
            found[klass[1]] = list ? list[1].split(',').map(&.strip).select(&.matches?(/\A\w+\z/)) : [] of String
          end
        end
        found
      rescue
        {} of String => Array(String)
      end)
    end

    # (file, class) of each controller `module_name` lists, `file` being the
    # file declaring the controller as the module file sees it.
    private def module_controller_keys(module_file : String, module_name : String) : Array(Tuple(String, String))
      names = module_decls(module_file)[module_name]? || return [] of Tuple(String, String)
      code = Noir::JSRouteExtractor.strip_js_comments(read_file_content(module_file))
      names.map { |name| {Noir::PathScope.expand(controller_file(name, module_file, code)), name} }
    end

    # The file declaring controller `name` as seen from the module file.
    private def controller_file(name : String, module_file : String, code : String) : String
      code.scan(NAMED_IMPORT) do |imp|
        imported_name(imp[1], name) || next
        next unless imp[2].starts_with?('.')
        target = Noir::ImportGraph.resolve_relative_import(module_file, imp[2], boundary: import_boundary_for(module_file)) || next
        return target
      end
      module_file
    end

    protected def strip_trailing_slashes(endpoints : Array(Endpoint)) : Array(Endpoint)
      endpoints.map do |endpoint|
        endpoint.url = endpoint.url.rstrip('/') if endpoint.url.size > 1
        endpoint
      end
    end

    private def ignored_nest_path?(path : String) : Bool
      # Scan-base-relative, never absolute: a `__tests__/` or `test/`
      # directory ABOVE the scan base is not this project's test tree.
      relative = base_relative_path(path)
      # `app.e2e-spec.ts` is the Nest CLI's e2e suite name.
      relative.includes?(".test.") || relative.includes?(".spec.") || relative.includes?(".e2e-spec.") ||
        relative.includes?("/__tests__/") || relative.includes?("/__mocks__/") ||
        relative.includes?("/functional_test/fixtures/") || relative.includes?("/unit_test/fixtures/") ||
        relative.includes?("/test/fixtures/") || relative.includes?("/tests/fixtures/")
    end

    # Markers that identify a NestJS application root, so a prefix set in
    # one app's bootstrap is not stamped onto another app's controllers.
    NEST_PACKAGE_MARKERS  = ["@nestjs/core", "@nestjs/common"]
    NEST_CONFIG_BASENAMES = ["nest-cli.json"]

    protected def app_root_markers : Array(String)
      NEST_PACKAGE_MARKERS
    end

    # Apply each `setGlobalPrefix` only to the endpoints in its NestJS app.
    private def apply_global_prefixes(result : Array(Endpoint),
                                      entries : Array(Tuple(String, GlobalPrefixConfig)))
      return if entries.empty?

      # Sort before anything picks a winner: the collection order is fiber
      # completion order, which is not stable across runs.
      sorted = entries.sort_by { |(path, _)| path }
      roots = nest_app_roots

      by_root = {} of String => GlobalPrefixConfig
      sorted.each do |(path, config)|
        root = nest_app_root_for(path, roots)
        by_root[root] = config unless by_root.has_key?(root)
      end

      # One app (the overwhelmingly common case, and every project without a
      # discoverable root) keeps the original whole-scan behaviour, including
      # for endpoints that carry no source file such as static-directory ones.
      # A single config inside one of several discovered apps is not that
      # case: it governs its own app only, not the apps that set no prefix.
      # A second app bootstrapped beside it (an Nx or plain `apps/*` layout
      # under one package.json) is not that case either.
      config_files = sorted.map(&.[0])
      if by_root.size <= 1 && (roots.size <= 1 || by_root.has_key?("")) &&
         @nest_bootstraps.all? { |file| config_files.includes?(file) }
        apply_global_prefix(result, sorted.first[1])
        return
      end

      result.each_with_index do |endpoint, idx|
        file = endpoint.details.code_paths.first?.try(&.path)
        next if file.nil?
        config = app_config_for(file, sorted)
        next if config.nil?
        prefixed = prefix_endpoint(endpoint, config)
        result[idx] = prefixed if prefixed
      end
    end

    # The deepest discovered project root containing `path`, or `""` when the
    # scan found no root for it. Deepest, not first: a nested app inside a
    # workspace root must win over the workspace.
    private def nest_app_root_for(path : String, roots : Array(String)) : String
      expanded = Noir::PathScope.expand(path)
      best = ""
      roots.each do |root|
        next unless Noir::PathScope.under_normalized_root?(expanded, root)
        best = root if root.size > best.size
      end
      best
    end

    # Prepend the discovered `app.setGlobalPrefix('api')` value to
    # every endpoint URL. Endpoints whose URL already starts with the
    # normalized prefix (e.g. controllers that hard-coded `/api/...`)
    # are left untouched so we don't double-prefix.
    private def apply_global_prefix(result : Array(Endpoint), config : GlobalPrefixConfig?)
      return unless config

      # `Endpoint` is a struct (value type), so the block-local
      # binding is a copy — write back through the index to make the
      # URL change visible to callers.
      result.each_with_index do |endpoint, idx|
        prefixed = prefix_endpoint(endpoint, config)
        result[idx] = prefixed if prefixed
      end
    end

    # The prefixed endpoint, or `nil` when this config leaves it alone.
    # Shared by the single-app and per-app paths so the two cannot drift.
    private def prefix_endpoint(endpoint : Endpoint, config : GlobalPrefixConfig) : Endpoint?
      normalized = normalized_global_prefix(config)
      return if normalized.nil?
      return if global_prefix_excluded?(endpoint, config.excludes)
      # Controllers that hard-coded `/api/...` are already where the prefix
      # would put them; prefixing again would double it.
      return if (endpoint.url.starts_with?(normalized + "/") || endpoint.url == normalized) && !@router_prefixed.includes?(router_prefixed_key(endpoint))

      # A root `@Get()` is served at the bare prefix: `/api`, not `/api/`.
      endpoint.url = if endpoint.url == "/"
                       normalized
                     elsif endpoint.url.starts_with?("/")
                       "#{normalized}#{endpoint.url}"
                     else
                       "#{normalized}/#{endpoint.url}"
                     end
      endpoint
    end

    private def normalized_global_prefix(config : GlobalPrefixConfig) : String?
      prefix = config.prefix
      return if prefix.empty?

      normalized = prefix.starts_with?("/") ? prefix : "/#{prefix}"
      normalized = normalized.chomp("/")
      normalized.empty? ? nil : normalized
    end

    # Nest matches an exclude against the text of the route's own path,
    # since Nest 10 without its URI version: `health` keeps `/v1/health` out,
    # and `invites/:token` keeps `/invites/:code` out. An exclude limited to
    # one verb never applies to an `@All` route.
    private def global_prefix_excluded?(endpoint : Endpoint, excludes : Array(GlobalPrefixExclude)) : Bool
      return false if excludes.empty?
      url = endpoint.url
      shape = route_shape(endpoint)
      if version = shape.try(&.version)
        url = url.lchop('/')[version.size..].presence || "/"
      end
      plain_url = Noir::URLPath.normalize(url.strip, collapse: true, trim: true)
      full_url = version ? Noir::URLPath.normalize(endpoint.url.strip, collapse: true, trim: true) : plain_url

      excludes.any? do |exclude|
        if (method = exclude.method) && method != "ALL"
          next false if method != endpoint.method || (shape && shape.all)
        end
        url = exclude.versioned ? full_url : plain_url
        # A pattern says nothing certain about a path that is only partly
        # read, or about an endpoint no route decorator declared.
        if (matcher = exclude.matcher) && shape && !url.includes?("${")
          exclude_pattern_matches?(matcher, shape.trailing_slash && url != "/" ? "#{url}/" : url)
        else
          exclude_path_matches?(url, exclude)
        end
      end
    end

    private def exclude_pattern_matches?(matcher : Regex, route_path : String) : Bool
      matcher.matches?(route_path)
    rescue Regex::Error
      false
    end

    private def exclude_path_matches?(normalized_url : String, exclude : GlobalPrefixExclude) : Bool
      normalized_exclude = Noir::URLPath.normalize(exclude.path.strip, collapse: true, trim: true)

      if normalized_exclude.ends_with?("*") && !exclude.plain_star
        normalized_url.starts_with?(normalized_exclude.rstrip('*'))
      else
        normalized_url == normalized_exclude
      end
    end

    private def route_shape_key(endpoint : Endpoint) : String
      "#{endpoint.handler.try(&.name)}:#{router_prefixed_key(endpoint)}"
    end

    private def route_shape(endpoint : Endpoint) : RouteShape?
      key = route_shape_key(endpoint)
      @nest_version_mutex.synchronize { @nest_route_shapes[key]? }
    end

    private def store_route_shape(endpoint : Endpoint, shape : RouteShape)
      key = route_shape_key(endpoint)
      @nest_version_mutex.synchronize { @nest_route_shapes[key] = shape }
    end

    # Bounds on one pattern: each wildcard can backtrack over the whole path.
    MAX_EXCLUDE_WILDCARDS =   4
    MAX_EXCLUDE_TOKENS    =   8
    MAX_EXCLUDE_SIZE      = 512

    EXCLUDE_NAME_RE     = /\G(?:[$_\p{L}\p{Nl}][$\p{L}\p{N}\p{M}\p{Pc}]*|"(?:[^"\\]|\\.)+")/
    LEGACY_WILDCARD_RE  = /\G(?:\(\.\*\)|\*)(?=\/|\z)/
    EXCLUDE_RESERVED_RE = /[()\[\]+?!]/
    # A segment every path-to-regexp version reads alike, and syntax only the
    # one in Nest 11 gives a meaning.
    SHARED_EXCLUDE_SEGMENT_RE = /\A(?::[A-Za-z0-9_]+|\(\.\*\)|[^:*{}()\[\]+?\\"]+)\z/
    CURRENT_EXCLUDE_SYNTAX_RE = /\{|\*[$_\p{L}"]|:"/
    # Up to Nest 10 a `*` is an operator only right after a parameter or group.
    MODIFIER_STAR_RE = /(?::\w+|\))\*\z/

    # Compiles an exclude the way Nest does: path-to-regexp syntax (`:name`,
    # `*name`, `{optional}`, `\\x`) plus the legacy whole-segment wildcards
    # Nest 11 converts first (`(.*)`, `*`, a trailing `+`). Nil for anything
    # path-to-regexp rejects. An unknown version compiles only what its
    # dialect shares with the one before Nest 11.
    private def compile_exclude_pattern(text : String, version : NestVersion?) : Regex?
      text = text.strip
      return if text.size > MAX_EXCLUDE_SIZE
      return compile_legacy_exclude_pattern(text) if version && version.major < 11
      if text.size > 1 && text.ends_with?('/')
        drops_slash = version.try(&.drops_trailing_slash)
        return if drops_slash.nil?
        text = text.rstrip('/') if drops_slash
      end
      unless version || text.matches?(CURRENT_EXCLUDE_SYNTAX_RE)
        return unless text.lchop('/').chomp('/').split('/').all?(&.matches?(SHARED_EXCLUDE_SEGMENT_RE))
      end
      path = text.gsub(/\\(.)/, "\\1")
      path = "/#{path}" unless path.starts_with?('/')
      captures = groups = wildcards = pos = 0
      after_capture = false       # a capture needs text before the next one
      outer_captures = [] of Bool # per open group: `after_capture` before it
      source = String.build do |io|
        while pos < path.size
          char = path[pos]
          if path[pos - 1] == '/' && pos > 0 && (legacy = path.match(LEGACY_WILDCARD_RE, pos))
            pos += legacy[0].size
            wildcards += 1
            # Only a last segment may be empty: `old/*` is `old/{*path}`.
            io << (pos == path.size ? "(?:.+)?" : ".+")
            after_capture = true
            next
          elsif char == '+' && pos == path.size - 1 && path[pos - 1] == '/'
            wildcards += 1
            io << ".+"
          elsif char == ':' || char == '*'
            name = path.match(EXCLUDE_NAME_RE, pos + 1)
            return if name.nil? || after_capture
            captures += 1
            wildcards += 1 if char == '*'
            io << (char == '*' ? ".+" : "[^/]+")
            after_capture = true
            pos += name[0].size
          elsif char == '{'
            groups += 1
            outer_captures << after_capture
            io << "(?:"
          elsif char == '}'
            return if outer_captures.empty?
            before = outer_captures.pop
            after_capture ||= before
            io << ")?"
          elsif char.to_s.matches?(EXCLUDE_RESERVED_RE)
            return
          else
            char = path[pos += 1]? || return if char == '\\'
            io << Regex.escape(char.to_s)
            after_capture = false
          end
          pos += 1
        end
      end
      return if !outer_captures.empty? || wildcards > MAX_EXCLUDE_WILDCARDS || captures + groups + wildcards > MAX_EXCLUDE_TOKENS
      Regex.new("\\A#{source}/?\\z", Regex::CompileOptions::IGNORE_CASE | Regex::CompileOptions::DOTALL)
    rescue ArgumentError | Regex::Error
      nil
    end

    LEGACY_EXCLUDE_TOKEN_RE = /(?::\w+|\(\.\*\))\??/
    # An escape, a custom group, a repeated token or a token with no text
    # before it: not compiled.
    LEGACY_EXCLUDE_UNREAD_RE = /\\|:\w+[(*+]|\(\.\*\)[(:*+]|\((?!\.\*\))|\)\?(?=[:(])/

    # The dialect up to Nest 10 (path-to-regexp 3): `:name` and `(.*)` stand
    # anywhere in a segment, a `?` makes the token optional together with the
    # character before it, and everything else, a bare `*` included, is plain.
    private def compile_legacy_exclude_pattern(text : String) : Regex?
      path = text.starts_with?('/') ? text : "/#{text}"
      return if path.matches?(LEGACY_EXCLUDE_UNREAD_RE)
      tokens = path.scan(LEGACY_EXCLUDE_TOKEN_RE)
      return if tokens.size > MAX_EXCLUDE_TOKENS || tokens.count(&.[0].starts_with?('(')) > MAX_EXCLUDE_WILDCARDS
      pos = 0
      source = String.build do |io|
        tokens.each do |token|
          literal = path[pos...token.begin(0)]
          return if literal.empty?
          before = literal[-1]
          io << Regex.escape(literal.rchop)
          stops = before == '/' ? "/" : "#{Regex.escape(before.to_s)}/"
          capture = token[0].starts_with?('(') ? ".*" : "[^#{stops}]+"
          piece = "#{Regex.escape(before.to_s)}#{capture}"
          io << (token[0].ends_with?('?') ? "(?:#{piece})?" : piece)
          pos = token.end(0)
        end
        io << Regex.escape(path[pos..])
      end
      Regex.new("\\A#{source}/?\\z", Regex::CompileOptions::IGNORE_CASE)
    rescue ArgumentError | Regex::Error
      nil
    end

    # First release that drops the trailing slash of a global prefix exclude.
    TRAILING_SLASH_DROPPED_SINCE = {12, 6, 1}

    # The Nest installed by the closest package.json above `path` that names
    # it; nil when none does or its range spans versions that read excludes
    # differently.
    private def nest_version_for(path : String) : NestVersion?
      expanded = Noir::PathScope.expand(path)
      closest = ""
      declared = ""
      get_files_by_basename("package.json").each do |file|
        root = File.dirname(Noir::PathScope.expand(file))
        next unless root.size > closest.size && Noir::PathScope.under_normalized_root?(expanded, root)
        manifest = JSON.parse(read_file_content(file)).as_h? || next
        installed = ["dependencies", "devDependencies"].compact_map { |key| manifest[key]?.try(&.as_h?) }
        version = NEST_PACKAGE_MARKERS.each do |name|
          found = installed.compact_map(&.[name]?).first?
          break found.to_s if found
        end
        next unless version
        closest = root
        declared = version
      rescue JSON::ParseException | IO::Error
        next
      end
      parse_nest_version(declared)
    end

    # `^9 || ^10` is as good as one version when every alternative reads
    # excludes the same way.
    private def parse_nest_version(declared : String) : NestVersion?
      alternatives = declared.split("||").map { |range| parse_nest_range(range.strip) || return }
      latest = alternatives.max_by(&.major)
      return if alternatives.any? { |version| (version.major < 11) != (latest.major < 11) }
      same = alternatives.all? { |version| version.drops_trailing_slash == latest.drops_trailing_slash }
      same ? latest : NestVersion.new(latest.major, nil)
    end

    private def parse_nest_range(declared : String) : NestVersion?
      match = declared.match(/\A([\^~=v]*)(\d+)(?:\.(\d+|[x*]))?(?:\.(\d+|[x*]))?(?:-[\w.]+)?\z/) || return
      major = match[2].to_i? || return
      # The oldest release the range allows, and whether it allows only that.
      minor, patch = match[3]?.try(&.to_i?), match[4]?.try(&.to_i?)
      exact = minor && patch && !match[1].matches?(/[\^~]/)
      drops = if ({major, minor || 0, patch || 0} <=> TRAILING_SLASH_DROPPED_SINCE) >= 0
                true
              elsif exact || major < TRAILING_SLASH_DROPPED_SINCE[0]
                false
              end
      NestVersion.new(major, drops)
    end

    # Midway imports the same `@Controller`/`@Get` vocabulary from
    # `@midwayjs/*`. `Analyzer::Typescript::Midway` claims those `.ts` files
    # and `Analyzer::Typescript::Nestjs` leaves them to it; JavaScript stays
    # with this analyzer, as there is no JS Midway analyzer.
    MIDWAY_IMPORT = "@midwayjs/"

    protected def owns_source?(content : String) : Bool
      true
    end

    # Whether a file this analyzer does not own may still set the prefix
    # (`extract_global_prefix_config`); a framework whose prefix is fixed
    # skips every unowned file before stripping its comments.
    protected def prefix_outside_owned_sources? : Bool
      true
    end

    # Source marker for the framework-specific global prefix reader. Most
    # Nest apps use setGlobalPrefix; sibling decorator analyzers and Midway
    # override this when their prefix lives in another config shape.
    protected def global_prefix_source?(content : String, _path : String) : Bool
      content.includes?("setGlobalPrefix")
    end

    # Class decorators that open a controller and carry its path prefix.
    # The other decorator-controller frameworks
    # (`Analyzer::Typescript::DecoratorController`) name their own.
    CONTROLLER_DECORATORS = ["Controller"]

    protected def controller_decorators : Array(String)
      CONTROLLER_DECORATORS
    end

    ROUTE_DECORATOR_METHODS = {
      "Get"         => ["GET"],
      "Post"        => ["POST"],
      "Put"         => ["PUT"],
      "Delete"      => ["DELETE"],
      "Del"         => ["DELETE"], # Midway's spelling
      "Patch"       => ["PATCH"],
      "Options"     => ["OPTIONS"],
      "Head"        => ["HEAD"],
      "QueryMethod" => ["QUERY"],
      # `@Sse` opens a Server-Sent Events stream — HTTP GET under
      # the hood, so it counts as a real route.
      "Sse" => ["GET"],
      "All" => ["GET", "POST", "PUT", "DELETE", "PATCH", "HEAD", "OPTIONS"],
    }

    # Method decorator name => verbs.
    protected def route_decorator_methods : Hash(String, Array(String))
      ROUTE_DECORATOR_METHODS
    end

    private def analyze_nestjs_file(path : String, result : Array(Endpoint), static_dirs : Array(Hash(String, String)), include_callee : Bool, global_prefix_holder : Array(Tuple(String, GlobalPrefixConfig)), global_prefix_mutex : Mutex)
      content = read_file_content(path)
      owned = owns_source?(content)
      has_prefix_source = global_prefix_source?(content, path)
      return unless owned || (prefix_outside_owned_sources? && has_prefix_source)

      # Comment stripping is needed for prefix parsing, but most source files
      # never mention a global prefix. Defer the full scan for those files.
      sanitized = has_prefix_source ? Noir::JSRouteExtractor.strip_js_comments(content) : content

      # `app.setGlobalPrefix('api')` in a bootstrap file scopes
      # every controller below it. Record it now; apply once after
      # all files have been parsed. Read before the ownership gate: a
      # Midway config file need not import `@midwayjs/*`.
      if has_prefix_source && (prefix = extract_global_prefix_config(sanitized, path))
        global_prefix_mutex.synchronize do
          global_prefix_holder << {path, prefix}
          nil # Crystal 1.20 can't infer the `<<` result type here
        end
      end

      return unless owned

      # Providers and DTOs make up most Nest workspaces. Avoid comment
      # stripping and AST extraction when a file has no route, static mount,
      # or bootstrap marker.
      has_bootstrap = nestjs_bootstrap_source?(content)
      has_static_mount = content.matches?(NESTJS_STATIC_SOURCE_RE)
      has_controller = controller_source?(content)
      return unless has_bootstrap || has_static_mount || has_controller
      sanitized = Noir::JSRouteExtractor.strip_js_comments(content) unless has_prefix_source

      collect_static_paths(path, content, static_dirs, :nestjs) if has_static_mount
      collect_static_paths(path, content, static_dirs, :express) if has_bootstrap

      analyze_nestjs_controllers(sanitized, path, result, include_callee) if has_controller
    rescue e : Exception
      logger.debug "Error analyzing NestJS file #{path}: #{e.message}"
    end

    # Precompiled once — a single PCRE2-JIT scan replaces five naive
    # String#includes? substring scans over the whole file content.
    # Regex.union auto-escapes each literal, so this is provably
    # equivalent to the OR-of-includes? it replaces.
    NESTJS_BOOTSTRAP_RE = Regex.union(
      "NestFactory.create",
      "from '@nestjs/core'", "from \"@nestjs/core\"",
      "require('@nestjs/core')", "require(\"@nestjs/core\")"
    )

    NESTJS_STATIC_SOURCE_RE = Regex.union(
      ".use(", ".use (", ".register(", ".register (",
      "ServeStaticModule.forRoot", "serveStatic",
    )

    private def nestjs_bootstrap_source?(content : String) : Bool
      content.matches?(NESTJS_BOOTSTRAP_RE)
    end

    private def dto_literal_keys : Hash(String, String)
      result = {} of String => String
      literals = @nest_global_literals || return result
      literals.each do |key, values|
        next if literals.unread.includes?(key)
        result[key] = values.first unless values.empty?
      end
      result
    end

    # Detect `app.setGlobalPrefix('api', { exclude: [...] })`.
    # Dynamic expressions are ignored conservatively — false-positive
    # prefixing would mis-route every controller. An `exclude` array may be
    # a named const (see `exclude_array_source`).
    private def extract_global_prefix_config(content : String, path : String) : GlobalPrefixConfig?
      literal_values = file_literal_values(content, path)
      code = Noir::JSLiteralScanner.blank_literals(content, preserve_template_expressions: true)

      unread = nil
      code.scan(/\.setGlobalPrefix\s*\(/) do |match|
        open_paren = (match.end(0) || 0) - 1
        next if open_paren < 0

        close_paren = Noir::JSRouteExtractor.find_matching_paren(content, open_paren)
        next unless close_paren

        args = split_top_level(content[(open_paren + 1)...close_paren], ',')
        next if args.empty?

        partial = Set(String).new
        prefixes = literal_paths_from_expression(args[0], literal_values, partial)
        excludes = args.size > 1 ? extract_global_prefix_excludes(args[1], literal_values, content, path) : [] of GlobalPrefixExclude
        unless prefixes && prefixes.size == 1
          unread = GlobalPrefixConfig.new("", excludes, true)
          next
        end
        next if prefixes[0].empty?
        return GlobalPrefixConfig.new(prefixes[0], excludes, partial.includes?(prefixes[0]))
      end
      unread
    end

    private def extract_global_prefix_excludes(options : String, literal_values : LiteralValues, content : String, path : String) : Array(GlobalPrefixExclude)
      excludes = [] of GlobalPrefixExclude
      match = options.match(/\bexclude\s*:\s*/)
      return excludes unless match

      # `exclude: [...]` inline, or `exclude: excludePaths` naming an array
      # const in this file or imported from another one (immich).
      array = options[match.end(0)..]
      unless array.starts_with?('[')
        name = array.match(/\A[A-Za-z_$][\w$]*/).try(&.[0])
        array = name && exclude_array_source(name, content, path)
        return excludes unless array
      end

      close = find_matching_bracket(array, 0)
      return excludes unless close

      version = nest_version_for(path)
      split_top_level(array[1...close], ',').each do |entry|
        spread_exclude_entries(entry, content, path).each do |item|
          excludes.concat(parse_global_prefix_exclude_entry(item, literal_values, version))
        end
      end
      excludes
    end

    # The entries of the array a `...LIST` element names, else the element.
    private def spread_exclude_entries(entry : String, content : String, path : String) : Array(String)
      name = entry.strip.match(/\A\.\.\.\s*([A-Za-z_$][\w$]*)\z/).try(&.[1]) || return [entry]
      array = exclude_array_source(name, content, path) || return [entry]
      close = find_matching_bracket(array, 0) || return [entry]
      split_top_level(array[1...close], ',')
    end

    # The `[...]` bound to `const name = [...]` in `content`, else in the
    # file `content` imports `name` from. Relative specifiers resolve through
    # `ImportGraph`; a path-alias one (`src/constants.js` under a tsconfig
    # `baseUrl`) names the file by its tail, and the scanned file sharing
    # the longest directory prefix with `path` wins.
    private def exclude_array_source(name : String, content : String, path : String) : String?
      esc = Regex.escape(name)
      if source = array_const_source(content, esc)
        return source
      end

      spec = content.match(/\bimport\s*(?:type\s+)?\{[^}]*\b#{esc}\b[^}]*\}\s*from\s*['"]([^'"]+)['"]/).try(&.[1])
      return unless spec

      target = if spec.starts_with?(".")
                 Noir::ImportGraph.resolve_relative_import(path, spec, boundary: import_boundary_for(path))
               else
                 stem = "/" + spec.sub(JS_SOURCE_EXT_RE, "")
                 all_files.select { |file| file.sub(JS_SOURCE_EXT_RE, "").ends_with?(stem) }
                   .max_by? { |file| common_prefix_size(file, path) }
               end
      return unless target

      array_const_source(Noir::JSRouteExtractor.strip_js_comments(read_file_content(target)), esc)
    end

    JS_SOURCE_EXT_RE = /\.[cm]?[jt]sx?$/

    private def array_const_source(content : String, escaped_name : String) : String?
      match = content.match(/\b(?:const|let|var)\s+#{escaped_name}\s*(?::[^=]+)?=\s*\[/)
      return unless match
      open = match.end(0) - 1
      close = find_matching_bracket(content, open)
      content[open..close] if close
    end

    private def common_prefix_size(a : String, b : String) : Int32
      size = 0
      while size < a.bytesize && size < b.bytesize && a.byte_at(size) == b.byte_at(size)
        size += 1
      end
      size
    end

    # A quoted parameter (`'x/:"my-id"'`) puts one kind of quote inside another.
    NESTED_QUOTE_STRING_RE = /\A(?:'([^'\\\n]*)'|"([^"\\\n]*)")\z/

    private def exclude_paths(expression : String, literal_values : LiteralValues, unread : Set(String)) : Array(String)
      if paths = literal_paths_from_expression(expression, literal_values, unread)
        return paths
      end
      nested = expression.match(NESTED_QUOTE_STRING_RE)
      nested ? [nested[1]? || nested[2]] : [] of String
    end

    private def parse_global_prefix_exclude_entry(entry : String, literal_values : LiteralValues, version : NestVersion?) : Array(GlobalPrefixExclude)
      stripped = entry.strip
      return [] of GlobalPrefixExclude if stripped.empty?

      paths = [] of String
      method : String? = nil
      unread = Set(String).new
      method_known = true

      if stripped.starts_with?("{")
        if path_match = stripped.match(/(?:^|[,{]\s*)path\s*:\s*([\s\S]*?)(?:,\s*\w+\s*:|\}\s*$)/m)
          paths = exclude_paths(path_match[1].strip, literal_values, unread)
        end

        if method_match = stripped.match(/\bmethod\s*:\s*(?:RequestMethod\.)?([A-Za-z]+)/)
          method = method_match[1].upcase
        end
        method_known = stripped.matches?(/\bmethod\s*:\s*RequestMethod\.[A-Z]+\b/)
      else
        paths = exclude_paths(stripped, literal_values, unread)
      end

      paths.map do |path|
        matcher = compile_exclude_pattern(path, version) if method_known && !unread.includes?(path)
        plain_star = !version.nil? && version.major < 11 && !path.strip.matches?(MODIFIER_STAR_RE)
        GlobalPrefixExclude.new(path, method, matcher, plain_star, !version.nil? && version.versioned_excludes?)
      end
    end

    private def find_matching_bracket(text : String, open_idx : Int32) : Int32?
      depth = 0
      quote : Char? = nil
      escaped = false

      text.each_char_with_index do |char, idx|
        next if idx < open_idx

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
        when '['
          depth += 1
        when ']'
          depth -= 1
          return idx if depth == 0
        end
      end

      nil
    end

    # Any of the framework's class decorators in the file: the cheap gate
    # before it is parsed.
    private def controller_source?(content : String) : Bool
      controller_decorators.any? { |name| content.includes?("@#{name}") }
    end

    private def analyze_nestjs_controllers(content : String, path : String, result : Array(Endpoint), include_callee : Bool)
      return unless controller_source?(content)
      literal_values = file_literal_values(content, path)
      # URI versioning (Nest's default, and the reading when no
      # `enableVersioning` is in the scan) prepends `v<n>`:
      # `@Controller({ path: 'cats', version: '1' })` serves `/v1/cats`.
      # HEADER, MEDIA_TYPE and CUSTOM versioning leave the URL untouched.
      versioning = versioning_for(path)
      uri_versioning = versioning.try(&.uri) != false

      classes = Noir::TsDecoratorExtractor.extract(content, path)
      classes.each do |klass|
        controller = klass.decorators.find { |decorator| decorator.called && controller_decorators.includes?(decorator.name) } || next
        base_paths = controller_base_paths(controller.args.first? || "", literal_values, controller.name)
        versions = controller.name == "Controller" ? controller_versions(controller.args.first?) : [] of String
        controller_version_expr = controller.args.first?.try(&.match(/(?:^|[,{])\s*version\s*:\s*(\[[^\]]*\]|[^,}]+)/)).try(&.[1]) if controller.name == "Controller"
        known_versions = controller_version_expr.try { |expr| established_versions(expr, literal_values) }
        process_http_methods(content, klass, base_paths, versions, uri_versioning, versioning, path, result, include_callee, literal_values, controller.name, known_versions)
        # Route metadata is read through the prototype chain: a base class's
        # decorated methods serve under the subclass's paths, and are
        # reported at the subclass so its module, app and versioning apply.
        owner = {klass.name, path, klass.row + 1}
        inherited_classes(klass, classes, content, path).each do |base, base_content, base_path|
          base_literals = base_path == path ? literal_values : file_literal_values(base_content, base_path)
          process_http_methods(base_content, base, base_paths, versions, uri_versioning, versioning, base_path, result, include_callee, base_literals, controller.name, known_versions, owner)
        end
      end
    end

    INHERITANCE_DEPTH_LIMIT = 4

    # `klass`'s base classes, nearest first, each with the decorated methods
    # no nearer class redefines, and the content and path declaring it: the
    # same file, else the module a named import of the base resolves to.
    private def inherited_classes(klass : Noir::TsDecoratorExtractor::ClassDecl, classes : Array(Noir::TsDecoratorExtractor::ClassDecl), content : String, path : String) : Array(Tuple(Noir::TsDecoratorExtractor::ClassDecl, String, String))
      found = [] of Tuple(Noir::TsDecoratorExtractor::ClassDecl, String, String)
      seen = klass.methods.map(&.name).to_set
      current = klass
      INHERITANCE_DEPTH_LIMIT.times do
        name = current.superclass || break
        if local = classes.find { |c| c.name == name && c != current }
          base = local
        else
          specifier, exported = Noir::JSHandlerResolver.imports_of(content, path)[name]? || break
          path = Noir::JSHandlerResolver.resolve_specifier(path, specifier) || break
          content = Noir::JSRouteExtractor.strip_js_comments(read_file_content(path))
          classes = Noir::TsDecoratorExtractor.extract(content, path)
          base = classes.find { |c| c.name == (exported || name) } || break
        end
        methods = base.methods.reject { |m| seen.includes?(m.name) }
        base.methods.each { |m| seen << m.name }
        found << {base.copy_with(methods: methods), content, path} unless methods.empty?
        current = base
      end
      found
    end

    # Combine the controller's base paths with each version into a
    # set of `v<version>/<base>` paths. `'VERSION_NEUTRAL'` (Nest's
    # sentinel) is rendered as no prefix.
    private def expand_versions(base_paths : Array(Tuple(String, Bool)), versions : Array(String), literal_values : LiteralValues, version_prefix : String, known : Set(String)?, dynamic_prefix : Bool) : Array(Tuple(String, Bool))
      expanded = [] of Tuple(String, Bool)
      versions.each do |v|
        prefix = v == "VERSION_NEUTRAL" ? "" : "#{version_prefix}#{literal_values[v]?.try(&.first?) || v}"
        base_paths.each do |bp, unread|
          path = if prefix.empty?
                   bp
                 elsif bp.empty?
                   prefix
                 else
                   normalized = bp.starts_with?("/") ? bp[1..] : bp
                   "#{prefix}/#{normalized}"
                 end
          expanded << {path, unread || !!(known && !known.includes?(v)) || (dynamic_prefix && v != "VERSION_NEUTRAL")}
        end
      end
      expanded.uniq
    end

    # Nil when every version was established. For a mixed array, retain
    # the exact alternatives so an unread sibling cannot mark them.
    private def established_versions(expression : String, literals : LiteralValues) : Set(String)?
      value = expression.strip
      parts = value.starts_with?('[') && value.ends_with?(']') ? split_top_level(value[1...-1], ',') : [value]
      known = Set(String).new
      missing = false
      parts.each do |part|
        part = part.strip
        next if part.empty?
        if part == "VERSION_NEUTRAL" || part.matches?(/\A\d+\z/)
          known << part
          next
        end
        partial = Set(String).new
        values = literal_paths_from_expression(part, literals, partial)
        if values && partial.empty?
          known << part
          known.concat(values)
        else
          missing = true
        end
      end
      known if missing
    end

    # The versions in `@Controller({ ..., version: ... })`'s options:
    #   version: '1'                 -> ["1"]
    #   version: 1                   -> ["1"]
    #   version: ['1', '2']          -> ["1", "2"]
    #   version: VERSION_NEUTRAL     -> ["VERSION_NEUTRAL"]
    # None (no `version:` key) leaves the route URL untouched.
    private def controller_versions(arg : String?) : Array(String)
      inner = arg.try(&.strip) || return [] of String
      return [] of String unless inner.starts_with?("{")

      versions = [] of String

      # version: ['1', '2'] or [VERSION_A, VERSION_NEUTRAL]
      if am = inner.match(/\bversion\s*:\s*\[([^\]]+)\]/)
        am[1].scan(/['"]([^'"]+)['"]|([A-Za-z_][\w.]*|\d+)/) do |m|
          version = m[1]? || m[2]
          versions << version unless versions.includes?(version)
        end
        return versions unless versions.empty?
      end

      # version: '1' or version: "1"
      if sm = inner.match(/\bversion\s*:\s*['"]([^'"]+)['"]/)
        versions << sm[1]
        return versions
      end

      # version: 1 (numeric literal) or version: VERSION_NEUTRAL (identifier)
      if im = inner.match(/\bversion\s*:\s*([A-Za-z_][\w.]*|\d+)/)
        versions << im[1]
      end

      versions
    end

    # The base paths a class decorator's first argument scopes its routes
    # under. Recognized shapes:
    #
    #   @Controller()                              -> [""]
    #   @Controller('users')                       -> ["users"]
    #   @Controller(['users', 'admins'])           -> ["users", "admins"]
    #   @Controller({ path: 'users' })             -> ["users"]
    #   @Controller({ path: API.USERS })           -> ["users"]
    #   @Controller(SOME_CONST)                    -> [""]  (best-effort
    #     fallback: register the controller without a prefix rather
    #     than miss every route inside it.)
    #
    # Midway takes an options object after the path —
    # `@Controller('/api', { middleware })` — so only the first argument is
    # the path.
    private def controller_base_paths(arg : String, literal_values : LiteralValues, name : String) : Array(Tuple(String, Bool))
      unread = Set(String).new
      paths = literal_paths_from_expression(arg, literal_values, unread)
      return paths.map { |path| {path, unread.includes?(path)} } if paths
      options_without_path = arg.strip.starts_with?('{') && !arg.matches?(/\bpath\b|\.\.\./)
      [{"", !options_without_path}]
    end

    SCALAR_CONST       = /\b(?:export\s+)?(?:const|let|var)\s+(\w+)\s*=\s*(['"`])([^'"`]*?)\2(\s*\+)?/
    TYPED_SCALAR_CONST = /\b(?:export\s+)?(?:const|let|var)\s+(\w+)\s*(?::\s*[\w$.]+\s*)?=\s*(['"`])([^'"`]*?)\2(\s*\+)?/
    PLAIN_LITERAL_END  = /\G[ \t]*(?:as[ \t]+const\b[ \t]*)?(?:[;,)\]}\r\n]|\z)/
    # An unescaped `${NAME}` / `${NAME.key}`.
    TEMPLATE_PLACEHOLDER = Regex.new("(?<!\\\\)" + Noir::JSRouteExtractor::TEMPLATE_PLACEHOLDER_RE.source)

    # `strict` (a module read by an importer) also takes a typed
    # declaration, and marks one whose literal does not end the statement
    # (`'a'.trim()`, `'a' || b`).
    private def extract_literal_values(content : String, strict : Bool = false) : LiteralValues
      literal_values = LiteralValues.new

      content.scan(strict ? TYPED_SCALAR_CONST : SCALAR_CONST) do |match|
        next unless match.size >= 4
        continued = !!match[4]? || (strict && !content.match(PLAIN_LITERAL_END, match.end(0)))
        literal_values.store_literal(match[1], match[2], match[3], continued)
      end

      content.scan(/\benum\s+(\w+)\s*\{([\s\S]*?)\}/m) do |match|
        next unless match.size >= 3
        enum_name = match[1]
        body = match[2]
        body.scan(/(\w+)\s*=\s*(['"`])([^'"`]*?)\2(\s*\+)?/) do |member|
          next unless member.size >= 4
          literal_values.store_literal("#{enum_name}.#{member[1]}", member[2], member[3], !!member[4]?)
        end
      end

      content.scan(/\b(?:export\s+)?const\s+(\w+)\s*=\s*\{([\s\S]*?)\}\s*(?:as\s+const)?/m) do |match|
        next unless match.size >= 3
        object_name = match[1]
        body = match[2]
        body.scan(/(?:['"`]?(\w+)['"`]?)\s*:\s*(['"`])([^'"`]*?)\2(\s*\+)?/) do |property|
          next unless property.size >= 4
          literal_values.store_literal("#{object_name}.#{property[1]}", property[2], property[3], !!property[4]?)
        end
      end

      # Nested objects (`routes.user.root`) and members whose value is another
      # const (`version: v1`, `` remove: `/${usersRoot}/:id` ``).
      Noir::JSRouteExtractor.string_constants(content).each do |key, value|
        literal_values.store_literal(key, "'", value, false) if key.includes?('.')
      end

      literal_values
    end

    private def literal_paths_from_expression(expression : String, literal_values : LiteralValues, unread : Set(String)? = nil) : Array(String)?
      # A last object key keeps its trailing comma: `{ path: "/v2/x", }`.
      expr = expression.strip.chomp(',').strip
      return [""] if expr.empty?

      expr = expr.sub(/\s+as\s+const\s*$/, "").strip

      if str = expr.match(/^(['"`])([^'"`]*)\1$/)
        text = str[2]
        if str[1] == "`" && text.matches?(/(?<!\\)\$\{/)
          # `${NAME}` placeholders the table resolves are filled in.
          text = text.gsub(TEMPLATE_PLACEHOLDER) do |whole, m|
            (literal_values[m[1]]?.try(&.first?) unless literal_values.unread.includes?(m[1])) || whole
          end
          unread.try &.add(text) if text.matches?(/(?<!\\)\$\{/)
        end
        return [text]
      end

      if expr.starts_with?("[") && expr.ends_with?("]")
        paths = [] of String
        split_top_level(expr[1...-1], ',').each do |part|
          resolved = literal_paths_from_expression(part, literal_values, unread)
          resolved.try { |values| paths.concat(values) }
        end
        return paths unless paths.empty?
        return
      end

      if expr.starts_with?("{")
        if path_match = expr.match(/(?:^|[,{]\s*)path\s*:\s*([\s\S]*?)(?:,\s*\w+\s*:|\}\s*$)/m)
          path_expr = path_match[1].strip
          path_expr = path_expr[0...-1].strip if path_expr.ends_with?("}")
          return literal_paths_from_expression(path_expr, literal_values, unread)
        end
        return
      end

      plus_parts = split_top_level(expr, '+')
      if plus_parts.size > 1
        pieces = [] of String
        unread_parts = Set(String).new if unread
        plus_parts.each do |part|
          values = literal_paths_from_expression(part, literal_values, unread_parts)
          return unless values && values.size == 1
          pieces << values[0]
        end
        joined = pieces.join
        unread.try &.add(joined) if unread_parts.try(&.present?)
        return [joined]
      end

      values = literal_values[expr]?
      unread.concat(values) if unread && values && literal_values.unread.includes?(expr)
      values
    end

    private def split_top_level(text : String, delimiter : Char) : Array(String)
      Noir::TopLevelSplit.split(text, delimiter, Noir::TopLevelSplit::Rules::JS)
    end

    # `owner` (class name, file, line) is the controller an inherited
    # `klass` serves under; its routes are reported there.
    private def process_http_methods(content : String, klass : Noir::TsDecoratorExtractor::ClassDecl, base_paths : Array(Tuple(String, Bool)), controller_versions : Array(String), uri_versioning : Bool, versioning : VersioningConfig?, file_path : String, result : Array(Endpoint), include_callee : Bool, literal_values : LiteralValues, controller_decorator : String, controller_known_versions : Set(String)?, owner : Tuple(String, String, Int32)? = nil)
      method_map = route_decorator_methods
      custom_decorator_cache = {} of String => CustomDecoratorDefinition?

      klass.methods.each do |method|
        routes = method.decorators.select { |decorator| decorator.called && method_map.has_key?(decorator.name) }
        next if routes.empty?

        decorator_block = method.decorators.join("\n", &.text)
        # A member's `@Version` overrides, rather than stacks on, the
        # controller's.
        versions = method_versions(method.decorators)
        versions = controller_versions if versions.empty?
        # Under URI versioning a route with no version of its own serves
        # `defaultVersion` (`/v1/auth/login` for `@Controller('auth')`).
        effective_versions = versions.empty? && uri_versioning && versioning ? versioning.defaults : versions
        version_prefix = versioning.try(&.prefix) || "v"
        known = controller_known_versions
        if explicit = method.decorators.find { |dec| dec.called && dec.name == "Version" }.try(&.args.first?)
          known = established_versions(explicit, literal_values)
        end
        # An omitted declaration can use the bootstrap's exact defaults.
        # A declaration we failed to read instead makes that fallback uncertain.
        missing_declaration = versions.empty? && !known.nil?
        known ||= versioning.try(&.known_defaults) if versions.empty?
        dynamic_prefix = versioning && (versioning.options_unread || versioning.type_unread || versioning.prefix_unread)
        effective_base_paths = if uri_versioning && !effective_versions.empty?
                                 expand_versions(base_paths, effective_versions, literal_values, version_prefix, known, !!dynamic_prefix)
                               else
                                 base_paths
                               end
        unread = uri_versioning && (missing_declaration || (effective_versions.empty? && (!known.nil? || !!versioning.try(&.options_unread))))

        body = method_body(content, method)
        # Blank literals once per handler. A string containing `req.query.x`
        # is documentation or data, not a request field access.
        code_body = body.try do |source|
          Noir::JSLiteralScanner.blank_literals(source, preserve_template_expressions: true) if source.matches?(REQUEST_OBJECT_SOURCE_RE)
        end
        # Once per method: every version × path × verb endpoint shares them.
        callees = nil
        dto_fields = dto_params(method.params, file_path)
        # `export default class { ... }` has no name to qualify the method with.
        handler_name = klass.name.empty? ? method.name : "#{klass.name}.#{method.name}"
        handler = owner ? Handler.new("#{owner[0]}.#{method.name}", owner[1], owner[2]) : Handler.new(handler_name, file_path, method.row + 1)
        report_path = owner.try(&.[1]) || file_path

        routes.each do |route|
          partial_routes = Set(String).new
          route_paths = literal_paths_from_expression(route.args.first? || "", literal_values, partial_routes) || next
          record_version_segments(report_path, effective_versions, literal_values, version_prefix) if uri_versioning
          if include_callee && body && callees.nil?
            callees = Noir::JSCalleeExtractor.callees_for_function_body(body, file_path, method.body_row + 1)
          end
          decorator_line = owner.try(&.[2]) || route.row + 1
          segments = uri_versioning ? version_segments(effective_versions, literal_values, version_prefix) : [] of String
          # Nest reads a missing or empty path as `/`, but an empty array
          # element as no path at all.
          empty_is_root = !route.args.first?.try(&.lstrip.starts_with?('['))
          methods = method_map[route.name]

          effective_base_paths.each do |base_path, template_unread|
            route_paths.each do |route_path|
              full_path = combine_paths(base_path, route_path)
              relative = full_path.lchop('/')
              version = segments.find { |segment| relative == segment || relative.starts_with?("#{segment}/") }
              version = nil if effective_versions.includes?("VERSION_NEUTRAL") && base_paths.any? { |path, _| path == base_path }
              shape = RouteShape.new(version, route_path.empty? ? empty_is_root : route_path.ends_with?('/'), route.name == "All")
              methods.each do |verb|
                endpoint = Endpoint.new(full_path, verb)
                endpoint.mark_resolution("prefix") if unread || template_unread || partial_routes.includes?(route_path)
                endpoint.details = Details.new(PathInfo.new(report_path, decorator_line))
                endpoint.handler = handler
                store_route_shape(endpoint, shape)
                endpoint.route_conditions = [Param.new(VERSION_CONDITION, versions.join(","), "header")] unless uri_versioning || versions.empty?

                Noir::URLPath.add_params(endpoint, full_path, route_placeholder_pattern)
                uploaded_fields = extract_interceptor_parameters(decorator_block, endpoint, literal_values, content, file_path)
                extract_decorator_parameters(method.params, endpoint, dto_fields, uploaded_fields)
                extract_api_parameters(method.decorators, content, file_path, endpoint, literal_values, custom_decorator_cache)
                route_decorated(endpoint, method, route, controller_decorator)
                extract_request_object_params(body, code_body, method.params, endpoint)
                callees.try &.each do |name, callee_path, line|
                  endpoint.push_callee(Callee.new(name, path: callee_path, line: line))
                end

                result << endpoint
              end
            end
          end
        end
      end
    end

    private def version_segments(versions : Array(String), literal_values : LiteralValues, version_prefix : String) : Array(String)
      versions.compact_map do |version|
        "#{version_prefix}#{literal_values[version]?.try(&.first?) || version}" unless version == "VERSION_NEUTRAL"
      end
    end

    private def record_version_segments(file_path : String, versions : Array(String), literal_values : LiteralValues, version_prefix : String)
      segments = version_segments(versions, literal_values, version_prefix)
      return if segments.empty?
      @nest_version_mutex.synchronize do
        set = @nest_version_segments[file_path] ||= Set(String).new
        segments.each { |segment| set << segment }
      end
    end

    # `@Version('2')`, `@Version(['1', '2'])`, `@Version(V2)`.
    private def method_versions(decorators : Array(Noir::TsDecoratorExtractor::Decorator)) : Array(String)
      versions = [] of String
      decorators.each do |decorator|
        next unless decorator.called && decorator.name == "Version"
        expr = decorator.args.first?.try(&.strip) || next
        if expr.starts_with?("[") && expr.ends_with?("]")
          expr.scan(/['"]([^'"]+)['"]|([A-Za-z_][\w.]*|\d+)/) do |m|
            version = m[1]? || m[2]
            versions << version unless versions.includes?(version)
          end
        elsif sm = expr.match(/^['"]([^'"]+)['"]$/)
          versions << sm[1] unless versions.includes?(sm[1])
        elsif im = expr.match(/^([A-Za-z_][\w.]*|\d+)$/)
          versions << im[1] unless versions.includes?(im[1])
        end
      end
      versions
    end

    # The text inside a method's braces.
    private def method_body(content : String, method : Noir::TsDecoratorExtractor::Method) : String?
      start = method.body_start || return
      stop = method.body_end || return
      content.byte_slice(start, stop - start) if stop >= start
    end

    STRING_ARG = /\A(['"`])([^'"`]+)\1\z/

    # The value of a decorator argument that is one plain string literal.
    private def string_arg(arg : String?) : String?
      arg.try(&.strip.match(STRING_ARG)).try(&.[2])
    end

    # Whether an argument decorator counts: NestJS's are factories, so only
    # a called one (`@Body()`, never a bare `@Body`).
    private def param_decorator?(decorator : Noir::TsDecoratorExtractor::Decorator) : Bool
      decorator.called
    end

    # NestJS's argument decorators in the order their params are added: the
    # decorator, the param type, and the param one without a string argument
    # stands for (nil: none). `@Query('q')` is the query param `q`;
    # `@Query()` / `@Query(pipe)` the whole query.
    NEST_PARAM_DECORATORS = [
      {"Query", "query", "query"},
      {"Param", "path", nil},
      {"Body", "body", "body"},
      {"Headers", "header", "headers"},
      # `@HostParam('account')` — subdomain capture when the controller
      # uses `@Controller({ host: ':account.example.com' })`.
      {"HostParam", "path", nil},
      # `@UploadedFile('field')` / `@UploadedFiles()` — multer integration.
      {"UploadedFile", "body", "file"},
      {"UploadedFiles", "body", "files"},
    ] of Tuple(String, String, String?)

    # Each argument can have its own fallback even when two arguments read
    # the same part of the request. Key by decorator too, since decorators
    # can be stacked on one argument.
    alias DtoFields = Hash(Tuple(Int32, String), Array(Param))

    private def extract_decorator_parameters(params : Array(Noir::TsDecoratorExtractor::Parameter), endpoint : Endpoint,
                                             dto_fields : DtoFields, uploaded_fields : Set(String))
      NEST_PARAM_DECORATORS.each do |decorator_name, param_type, whole_name|
        params.each_with_index do |param, index|
          param.decorators.each do |decorator|
            next unless decorator.called && decorator.name == decorator_name
            if name = string_arg(decorator.args.first?)
              endpoint.push_param(Param.new(name, "", param_type))
            elsif {"UploadedFile", "UploadedFiles"}.includes?(decorator_name) && !uploaded_fields.empty?
              next
            elsif fields = dto_fields[{index, decorator_name}]?
              fields.each do |field|
                typed = field
                typed.param_type = param_type
                endpoint.push_param(typed)
              end
            elsif whole_name
              type = param.type_text
              # Preserve the whole-query placeholder for unstructured query
              # bags. An unresolved DTO gives us no concrete query keys.
              next if decorator_name == "Query" && decorator.args.empty? && type && !type.matches?(/\A(?:any|unknown|object|Object|Record\s*<[\s\S]*>)\z/)
              fallback = Param.new(whole_name, "", param_type)
              if type && decorator_name == "Body" && decorator.args.empty?
                fallback.add_tag(Tag.new("unresolved", "Could not determine body fields from #{type}", "analyzer"))
              end
              endpoint.push_param(fallback)
            end
          end
        end
      end
    end

    private def extract_api_parameters(decorators : Array(Noir::TsDecoratorExtractor::Decorator), content : String,
                                       file_path : String, endpoint : Endpoint, literal_values : LiteralValues,
                                       custom_decorator_cache : Hash(String, CustomDecoratorDefinition?))
      decorators.each do |decorator|
        case decorator.name
        when "ApiQuery", "ApiHeader"
          add_api_parameter(decorator.name, decorator.args.first?, endpoint, literal_values)
        else
          definition = if custom_decorator_cache.has_key?(decorator.name)
                         custom_decorator_cache[decorator.name]?
                       else
                         custom_decorator_cache[decorator.name] = custom_decorator_definition(decorator, content, file_path)
                       end || next
          api_calls = definition.body
          api_calls.scan(/\bApi(Query|Header)\s*\(/) do |match|
            open_paren = match.end(0) - 1
            close_paren = Noir::JSRouteExtractor.find_matching_paren(api_calls, open_paren) || next
            args = split_top_level(api_calls[(open_paren + 1)...close_paren], ',')
            next if args.empty?
            call_offset = match.begin(0)
            next unless custom_decorator_api_call_applied?(api_calls, call_offset, close_paren)
            next unless custom_decorator_guards_allow?(api_calls, call_offset, definition.parameter, decorator.args.first?)
            add_api_parameter("Api#{match[1]}", args.first?, endpoint, literal_values)
          end
        end
      end
    end

    private record CustomDecoratorDefinition, parameter : String, body : String

    private def custom_decorator_definition(decorator : Noir::TsDecoratorExtractor::Decorator, content : String,
                                            file_path : String) : CustomDecoratorDefinition?
      name = decorator.name
      source = content
      symbol = name
      if imported = Noir::JSHandlerResolver.imports_of(content, file_path)[name]?
        target = Noir::JSHandlerResolver.resolve_specifier(file_path, imported[0]) || return
        source = read_file_content(target)
        symbol = imported[1] || "default"
      end
      definition = Noir::JSRouteExtractor.strip_js_comments(source)
      escaped = Regex.escape(symbol)
      declaration = if symbol == "default"
                      definition.match(/\bexport\s+default\s+(?:(?:async\s+)?function(?:\s+[\w$]+)?\s*\(|(?:async\s*)?\()/) || return
                    else
                      definition.match(/\b(?:const|let|var)\s+#{escaped}\b/) ||
                        definition.match(/\bfunction\s+#{escaped}\s*\(/) || return
                    end
      open_paren = definition.index('(', declaration.begin(0)) || return
      close_paren = Noir::JSRouteExtractor.find_matching_paren(definition, open_paren) || return
      params = definition[(open_paren + 1)...close_paren]
      parameter = params.match(/\A\s*([A-Za-z_$][\w$]*)/).try(&.[1]) || ""
      function_expression = declaration[0].includes?("function") ||
                            definition[declaration.end(0)...open_paren].includes?("function")
      arrow = definition.index("=>", close_paren + 1) unless function_expression
      body = if arrow
               rest = definition[(arrow + 2)..].lstrip
               body_start = definition.size - rest.size
               if rest.starts_with?('{')
                 body_open = body_start
                 body_close = Noir::JSRouteExtractor.find_matching_brace(definition, body_open) || return
                 definition[(body_open + 1)...body_close]
               else
                 expression = Noir::TopLevelSplit.split(rest, ';', Noir::TopLevelSplit::Rules::JS).first? || return
                 Noir::TopLevelSplit.split(expression, '\n', Noir::TopLevelSplit::Rules::JS).first? || return
               end
             else
               body_open = definition.index('{', close_paren + 1) || return
               body_close = Noir::JSRouteExtractor.find_matching_brace(definition, body_open) || return
               definition[(body_open + 1)...body_close]
             end
      CustomDecoratorDefinition.new(parameter, body)
    rescue
      nil
    end

    private def custom_decorator_api_call_applied?(body : String, call_offset : Int32, call_end : Int32) : Bool
      body.scan(/\bapplyDecorators\s*\(/) do |match|
        open_paren = match.end(0) - 1
        close_paren = Noir::JSRouteExtractor.find_matching_paren(body, open_paren) || next
        return true if call_offset > open_paren && call_end < close_paren
      end

      # A helper may build multiple decorator arrays. Only a push into an
      # array spread into applyDecorators contributes metadata to this route.
      body.scan(/\b([A-Za-z_$][\w$]*)\.push\s*\(/) do |match|
        open_paren = match.end(0) - 1
        close_paren = Noir::JSRouteExtractor.find_matching_paren(body, open_paren) || next
        next unless call_offset > open_paren && call_end < close_paren
        receiver = Regex.escape(match[1])
        body.scan(/\bapplyDecorators\s*\(/) do |apply|
          apply_open = apply.end(0) - 1
          apply_close = Noir::JSRouteExtractor.find_matching_paren(body, apply_open) || next
          args = split_top_level(body[(apply_open + 1)...apply_close], ',')
          return true if args.any? { |arg| arg.strip.matches?(/\A\.\.\.\s*#{receiver}\s*\z/) }
        end
      end

      start = statement_start(body, call_offset)
      body[(start + 1)...call_offset].strip.ends_with?("return")
    end

    private def custom_decorator_guards_allow?(body : String, call_offset : Int32, parameter : String, options : String?) : Bool
      prefix = body[(statement_start(body, call_offset) + 1)...call_offset].gsub(/\?\./, "")
      return false if prefix.includes?("&&") || prefix.includes?("||") || prefix.includes?("??") || prefix.includes?('?')

      body.scan(/\bif\s*\(/) do |match|
        open_paren = match.end(0) - 1
        close_paren = Noir::JSRouteExtractor.find_matching_paren(body, open_paren) || next
        cursor = close_paren + 1
        while cursor < body.size && body.byte_at(cursor).unsafe_chr.whitespace?
          cursor += 1
        end
        unless cursor < body.size && body.byte_at(cursor).unsafe_chr == '{'
          return false if call_offset >= cursor && statement_before(body, cursor, call_offset)
          next
        end
        close_brace = Noir::JSRouteExtractor.find_matching_brace(body, cursor) || next
        next unless call_offset > cursor && call_offset < close_brace
        condition = body[(open_paren + 1)...close_paren].gsub(/\s+as\s+[\w.$<>|]+/, "").strip
        return false unless options && decorator_option_matches?(condition, parameter, options, true)
      end

      body.scan(/\belse\s*\{/) do |match|
        open_brace = match.end(0) - 1
        close_brace = Noir::JSRouteExtractor.find_matching_brace(body, open_brace) || next
        next unless call_offset > open_brace && call_offset < close_brace
        condition = preceding_if_condition(body, match.begin(0)) || return false
        return false unless options && decorator_option_matches?(condition, parameter, options, false)
      end

      body.scan(/\belse\b(?!\s*if)\s*/) do |match|
        cursor = match.end(0)
        while cursor < body.size && body.byte_at(cursor).unsafe_chr.whitespace?
          cursor += 1
        end
        next if cursor < body.size && body.byte_at(cursor).unsafe_chr == '{'
        return false if call_offset >= cursor && statement_before(body, cursor, call_offset)
      end

      # An else-if adds another condition whose truth cannot be established
      # from the outer decorator option alone.
      body.scan(/\belse\s+if\s*\(/) do |match|
        open_paren = match.end(0) - 1
        close_paren = Noir::JSRouteExtractor.find_matching_paren(body, open_paren) || next
        cursor = close_paren + 1
        while cursor < body.size && body.byte_at(cursor).unsafe_chr.whitespace?
          cursor += 1
        end
        next unless cursor < body.size && body.byte_at(cursor).unsafe_chr == '{'
        close_brace = Noir::JSRouteExtractor.find_matching_brace(body, cursor) || next
        return false if call_offset > cursor && call_offset < close_brace
      end
      true
    end

    private def preceding_if_condition(body : String, else_start : Int32) : String?
      found = nil.as(String?)
      body.scan(/\bif\s*\(/) do |match|
        open_paren = match.end(0) - 1
        close_paren = Noir::JSRouteExtractor.find_matching_paren(body, open_paren) || next
        cursor = close_paren + 1
        while cursor < body.size && body.byte_at(cursor).unsafe_chr.whitespace?
          cursor += 1
        end
        next unless cursor < body.size && body.byte_at(cursor).unsafe_chr == '{'
        close_brace = Noir::JSRouteExtractor.find_matching_brace(body, cursor) || next
        cursor = close_brace + 1
        while cursor < body.size && body.byte_at(cursor).unsafe_chr.whitespace?
          cursor += 1
        end
        found = body[(open_paren + 1)...close_paren].gsub(/\s+as\s+[\w.$<>|]+/, "").strip if cursor == else_start
      end
      found
    end

    private def statement_start(body : String, offset : Int32) : Int32
      start = -1
      [';', '{', '}', '\n'].each do |delimiter|
        if index = body.rindex(delimiter, offset)
          start = index if index > start
        end
      end
      start
    end

    private def statement_before(body : String, start : Int32, offset : Int32) : Bool
      semicolon = body.index(';', start)
      newline = body.index('\n', start)
      ending = [semicolon, newline].compact.min? || body.size
      offset < ending
    end

    private def decorator_option_matches?(condition : String, parameter : String, options : String, branch_true : Bool) : Bool
      return false if condition.includes?('!') || condition.includes?("&&") || condition.includes?("||")
      escaped = Regex.escape(parameter)
      match = condition.match(/\A\(*\s*#{escaped}\s*\)?\s*\??\.\s*([A-Za-z_$][\w$]*)\s*(?:===?\s*(true|false))?\s*\)*\z/) || return false
      property = match[1]
      condition_value = match[2]? != "false"
      expected_option = branch_true ? condition_value : !condition_value
      option = Regex.new("(?:\\A|[,{])\\s*#{Regex.escape(property)}\\s*:\\s*(true|false)\\s*(?:[,}]|\\z)").match(options) || return false
      option[1] == expected_option.to_s
    end

    private def add_api_parameter(decorator_name : String, options : String?, endpoint : Endpoint, literal_values : LiteralValues)
      return unless options
      object = options.strip
      return unless object.starts_with?('{') && object.ends_with?('}')
      name_expr = split_top_level(object[1...-1], ',').compact_map do |property|
        key, delimiter, value = property.partition(':')
        value.strip if !delimiter.empty? && key.strip == "name"
      end.first? || return
      param_type = decorator_name == "ApiQuery" ? "query" : "header"
      literal_paths_from_expression(name_expr, literal_values).try do |names|
        names.each do |name|
          unless endpoint.params.any? { |param| param.name == name && param.param_type == param_type }
            endpoint.push_param(Param.new(name, "", param_type))
          end
        end
      end
    end

    protected def reads_dto? : Bool
      true
    end

    private def dto_params(params : Array(Noir::TsDecoratorExtractor::Parameter), file_path : String) : DtoFields
      result = DtoFields.new
      resolver = @nest_dtos || return result
      params.each_with_index do |param, index|
        type = param.type_text || next
        param.decorators.each do |decorator|
          next unless {"Body", "Query", "Param", "Headers", "UploadedFiles"}.includes?(decorator.name) && param_decorator?(decorator)
          # Nest also accepts pipes on whole-object decorators. Only a
          # string key selects an individual field.
          next if string_arg(decorator.args.first?)
          if fields = resolver.fields(type, file_path)
            metadata = resolver.field_metadata(type, file_path)
            result[{index, decorator.name}] = fields.map do |name|
              field = Param.new(name, "", "body")
              if entry = metadata[name]?
                field.schema, field.required = entry
              end
              field
            end
          end
        end
      end
      result
    end

    NAMED_IMPORT   = /\bimport\s+(?:type\s+)?\{([^}]*)\}\s*from\s*['"]([^'"]+)['"]/
    STAR_REEXPORT  = /\bexport\s+\*\s+from\s*['"](\.[^'"]+)['"]/
    NAMED_REEXPORT = /\bexport\s+(?:type\s+)?\{([^}]*)\}\s*from\s*['"](\.[^'"]+)['"]/

    # The exported name behind local `name` in an `{ A, B as name }` list.
    private def imported_name(list : String, name : String) : String?
      list.split(',').each do |spec|
        declared, _, local = spec.strip.lchop("type ").partition(/\s+as\s+/)
        return declared.strip if (local.presence || declared).strip == name
      end
      nil
    end

    # Per-endpoint hook for a decorator-controller framework that reads
    # more off the method's decorators, the route decorator this endpoint
    # came from, and the class decorator that opened its controller.
    # `Endpoint` is a struct: only its arrays (params, tags) are shared.
    protected def route_decorated(endpoint : Endpoint, method : Noir::TsDecoratorExtractor::Method,
                                  route : Noir::TsDecoratorExtractor::Decorator, controller_decorator : String) : Nil
    end

    private def extract_interceptor_parameters(decorator_block : String, endpoint : Endpoint, literal_values : LiteralValues,
                                               content : String, file_path : String) : Set(String)
      fields = Set(String).new
      decorator_block.scan(/\b(?:FileInterceptor|FilesInterceptor)\s*\(/) do |match|
        open_paren = match.end(0) - 1
        close_paren = Noir::JSRouteExtractor.find_matching_paren(decorator_block, open_paren) || next
        expression = split_top_level(decorator_block[(open_paren + 1)...close_paren], ',').first? || next
        interceptor_literal_paths(expression, literal_values, content, file_path).try do |names|
          names.each { |name| fields << name }
        end
      end

      decorator_block.scan(/FileFieldsInterceptor\s*\(\s*\[([\s\S]*?)\]/m) do |match|
        match[1].scan(/\bname\s*:\s*(['"`])([^'"`]+)\1/) do |field|
          fields << field[2]
        end
      end

      fields.each do |name|
        unless endpoint.params.any? { |param| param.name == name && param.param_type == "body" }
          endpoint.push_param(Param.new(name, "", "body"))
        end
      end
      fields
    end

    private def interceptor_literal_paths(expression : String, literal_values : LiteralValues, content : String,
                                          file_path : String) : Array(String)?
      partial = Set(String).new
      names = literal_paths_from_expression(expression, literal_values, partial)
      return names if names && partial.empty?

      local = expression.strip.match(/\A([A-Za-z_$][\w$]*)\z/).try(&.[1]) || return
      imported_literal_values(content, file_path)[local]?
    end

    REQUEST_DECORATORS = {"Req", "Request"}

    private def extract_request_object_params(body : String?, code_body : String?, params : Array(Noir::TsDecoratorExtractor::Parameter), endpoint : Endpoint)
      return unless body && code_body
      request_names = [] of String
      params.each do |param|
        name = param.name || next
        next unless param.decorators.any? { |d| d.called && d.args.empty? && REQUEST_DECORATORS.includes?(d.name) }
        request_names << name unless request_names.includes?(name)
      end
      request_names << "req" if request_names.empty?

      # The dot/bracket field regexes are memoized per request-object name
      # ("req" dominates), so each pattern compiles once per scan instead
      # of once per handler.
      request_names.each do |name|
        REQUEST_OBJECT_FIELDS.each do |field, param_type|
          dot_re = cached_regex("nestjs:req_dot:#{name}:#{field}") { /\b#{Regex.escape(name)}\.#{field}\.(\w+)/ }
          bracket_re = cached_regex("nestjs:req_bracket:#{name}:#{field}") { /\b#{Regex.escape(name)}\.#{field}\s*\[\s*['"`]([^'"`]+)['"`]\s*\]/ }
          code_body.scan(dot_re) { |m| endpoint.push_param(Param.new(m[1], "", param_type)) }
          # The quoted key is blanked in `code_body`, so match the original
          # text and check its request-object start against the code mask.
          body.scan(bracket_re) do |m|
            next if code_body.to_slice[m.byte_begin(0)] == 0x20_u8
            endpoint.push_param(Param.new(m[1], "", param_type))
          end
        end
      end
    end

    # Nest strips the trailing slash when it registers a route, so
    # `@Controller('/v2/me')` + `@Get('/')` serves `/v2/me`.
    private def combine_paths(base : String, route : String) : String
      # `@Controller()` + `@Get()` is the app root; an empty URL would be
      # dropped by the optimizer.
      return "/" if base.empty? && route.empty?
      path = if base.empty?
               route
             elsif route.empty?
               base
             else
               "#{base.chomp("/")}#{route.starts_with?("/") ? route : "/#{route}"}"
             end
      path.size > 1 && path.ends_with?('/') ? (path.rstrip('/').presence || "/") : path
    end
  end
end
