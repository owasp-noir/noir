require "../../engines/javascript_engine"
require "../../../miniparsers/js_callee_extractor"
require "../../../miniparsers/js_handler_table"
require "../../../miniparsers/js_route_extractor"
require "../../../miniparsers/js_request_method_scope"
require "../../../miniparsers/import_graph"
require "../../../miniparsers/js_handler_resolver"
require "../../../miniparsers/js_serverless_function_extractor"
require "../../../miniparsers/next_config_routes"
require "../../../utils/route_matcher"
require "../../../utils/top_level_split"

module Analyzer::Javascript
  class Nextjs < JavascriptEngine
    analyzer_for "js_nextjs"

    HTTP_METHODS = ["GET", "POST", "PUT", "DELETE", "PATCH", "HEAD", "OPTIONS"]
    EXTENSIONS   = [".js", ".jsx", ".ts", ".tsx", ".mjs"]

    # Compiled once per verb — interpolated regex literals would otherwise
    # be rebuilt (full PCRE2 compile) for every method on every file.
    EXPORT_VERB_FUNCTION_RES = HTTP_METHODS.map { |m| {m, /export\s+(?:async\s+)?function\s+#{m}\b/} }.to_h
    EXPORT_VERB_CONST_RES    = HTTP_METHODS.map { |m| {m, /export\s+const\s+#{m}\s*=/} }.to_h
    EXPORT_VERB_BRACE_RES    = HTTP_METHODS.map { |m| {m, /export\s+\{[^}]*\b#{m}\b[^}]*\}/} }.to_h
    # `export const { POST } = serve<Input>(...)` — handler(s) destructured
    # from a factory call (e.g. @upstash/workflow/nextjs). The plain brace
    # regex misses it because `const` sits between `export` and `{`.
    EXPORT_VERB_CONST_BRACE_RES = HTTP_METHODS.map { |m| {m, /export\s+const\s+\{[^}]*\b#{m}\b[^}]*\}\s*=/} }.to_h
    EXPORT_VERB_CONST_ARROW_RES = HTTP_METHODS.map { |m| {m, /export\s+const\s+#{m}\s*=\s*(?:async\s*)?(?:\([^)]*\)|\w+)(?:\s*:\s*[^=]+?)?\s*=>/} }.to_h

    # Pages Router method checks. The receiver is `req.method` /
    # `request.method`, or a bare `method` once the file binds it from the
    # request (`const { method } = req`, `const method = req.method`).
    METHOD_FROM_REQUEST      = /(?<![\w$.])method\s*=\s*(?:req|request)\.method\b/
    DESTRUCTURE_FROM_REQUEST = /\{((?:[^{}]++|\{[^{}]*+\})*+)\}\s*=\s*(?:req|request)\b(?!\s*[.\[])/
    BARE_METHOD_KEY          = /(?<![\w$.:])method\b(?!\s*:)/
    METHOD_EQ                = /\b(?:req|request)\.method\s*===?\s*['"]([A-Z]+)['"]/
    METHOD_EQ_BARE           = /(?:\b(?:req|request)\.|(?<![\w$.]))method\s*===?\s*['"]([A-Z]+)['"]/
    METHOD_NE                = /\b(?:req|request)\.method\s*!==?\s*['"]([A-Z]+)['"]/
    METHOD_NE_BARE           = /(?:\b(?:req|request)\.|(?<![\w$.]))method\s*!==?\s*['"]([A-Z]+)['"]/
    METHOD_SWITCH            = /switch\s*\(\s*(?:req|request)\.method\s*\)/
    METHOD_SWITCH_BARE       = /switch\s*\(\s*(?:(?:req|request)\.)?method\s*\)/
    METHOD_INCLUDES          = /\[\s*([^\]]+)\]\s*\.includes\s*\(\s*(?:req|request)\.method/
    METHOD_INCLUDES_BARE     = /\[\s*([^\]]+)\]\s*\.includes\s*\(\s*(?:(?:req|request)\.)?method\b/
    # `helper<T>(HttpMethod.GET, req, res, ...)`: a method-pinned helper that
    # answers 405 for any other verb (hedgedoc's mock API).
    METHOD_PINNED_CALL = /\b\w+(?:<[^()]*>)?\(\s*(?:\w+\.)?['"]?(GET|POST|PUT|PATCH|DELETE|HEAD|OPTIONS)['"]?\s*,\s*(?:req|request)\s*,\s*(?:res|response)\b/
    # `if (<cond>)` followed by its consequent: an immediate `throw`, the
    # block up to its first brace (captured in a lookahead, so a guard
    # nested in that block is still scanned), or a `return` statement.
    # Every repetition is possessive or a single char class: grouped
    # repetition overflowed the PCRE2 JIT stack on long hostile input.
    METHOD_GUARD = /\bif\s*\(((?:[^(){};]++|\([^()]*+\))*+)\)\s*(?:(throw)\b|(?=\{([^{}]*))|return\b([^{};\n]*))/
    # What makes a consequent a rejection, and what makes it conditional
    # (a nested `if`, ternary or `&&`/`||` ahead of the rejection).
    GUARD_REJECTS     = /\bthrow\b|\b4\d\d\b|\bMETHOD_NOT_ALLOWED\b|(?i:not allowed)/
    GUARD_CONDITIONAL = /\bif\b|\?|&&|\|\|/

    # `export default withMiddlewares({ GET: ..., POST: ... })`: a wrapper
    # handed a verb-keyed object serves exactly those methods.
    DEFAULT_EXPORT_CALL_OBJECT = /export\s+default\s+(?!(?:async|function|class)\b)[\w$.]+\s*\(\s*\{/
    VERB_MAP_KEY               = /\A(?:async\s+)?["']?(GET|POST|PUT|DELETE|PATCH|HEAD|OPTIONS)["']?\s*(?::|\(|\z)/

    # `export default function handler(` / `export default async (req, res) =>`.
    DEFAULT_EXPORT_FUNCTION  = /export\s+default\s+(?:async\s+)?(?:function\b\s*\*?\s*([\w$]+)?|(?:\([^)]*\)|[\w$]+)(?:\s*:\s*[^=]+?)?\s*=>)/
    REEXPORT_DEFAULT         = /export\s*\{\s*(?:([\w$]+)\s+as\s+)?default\s*\}\s*from\s*['"`]([^'"`]+)['"`]/
    DEFAULT_EXPORT           = /export\s+default\s+(?!(?:async|function|class)\b)/
    WRAPPER_CALL             = /\A\s*(?!(?:async|function|new)\b)[\w$.]+\s*(?:<[^>()]*>)?\s*\(/
    DEFAULT_KEY_OBJECT       = /\A\{\s*default\s*:\s*(.+?)\s*,?\s*\}\z/m
    FUNCTION_DEFINITION_LINE = /\bfunction\b|=>|=\s*(?:async\s*)?\(/
    DYNAMIC_IMPORT           = /\A(?:await\s+)?import\s*\(\s*['"`]([^'"`]+)['"`]\s*\)\z/

    CONFIG_BASENAMES = ["next.config.js", "next.config.ts", "next.config.mjs", "next.config.cjs"]
    BASE_PATH_RE     = /\bbasePath\s*:\s*(['"`])(\/[^'"`$]*)\1/
    # `{ basePath }` / `basePath: IDENT`, as a property key (not `assetPrefix: basePath`).
    BASE_PATH_IDENT_RE = /[{,]\s*basePath\b(?:\s*:\s*([A-Za-z_$][\w$]*))?\s*(?=[,}])/

    # Next.js's default `pageExtensions`; `.mjs` serves route handlers only.
    PAGE_EXTENSIONS = [".tsx", ".ts", ".jsx", ".js"]
    # A page module must default-export its component.
    PAGE_DEFAULT_EXPORT = /^[ \t]*export\s+default\b|\bexport\s*\{[^}]*\bdefault\b[^}]*\}/m
    # Top-level Pages Router files that render error pages, not routes.
    PAGES_ERROR_PAGES = Set{"404", "500"}

    # Config directory => its `basePath`, which prefixes every route below it.
    @next_base_paths = {} of String => String
    @project_roots = [] of String
    @project_root_index = Set(String).new
    # Config directories that set `pageExtensions`: which files are pages
    # there is not the default, so no page is reported below them.
    @custom_page_extension_dirs = Set(String).new

    def analyze
      result = [] of Endpoint
      mutex = Mutex.new
      include_callee = callees_needed?
      project_roots = @project_roots = discover_js_project_roots(["\"next\""], CONFIG_BASENAMES)
      @project_root_index = project_roots.to_set
      @next_base_paths = collect_base_paths
      config_routes = collect_config_routes

      parallel_file_scan(EXTENSIONS) do |path|
        next unless path_under_project_roots?(path, project_roots)
        next if ignored_next_path?(path)

        if app_router_file?(path)
          analyze_app_router_file(path, result, mutex, include_callee)
        elsif pages_router_file?(path)
          analyze_pages_router_file(path, result, mutex, include_callee)
        else
          analyze_server_actions_file(path, result, mutex, include_callee)
          analyze_page_file(path, result, mutex)
        end
      end

      emit_config_routes(config_routes, result)
      result
    end

    # Config directory => its file and the rewrites and redirects it
    # declares. Also records the directories with custom `pageExtensions`.
    private def collect_config_routes : Hash(String, {String, Array(Noir::NextConfigRoutes::Rule)})
      configs = {} of String => {String, Array(Noir::NextConfigRoutes::Rule)}
      CONFIG_BASENAMES.each do |basename|
        get_files_by_basename(basename).each do |file|
          content = read_file_content(file)
          dir = File.dirname(Noir::PathScope.expand(file))
          @custom_page_extension_dirs << dir if Noir::JSRouteExtractor.strip_js_comments(content).includes?("pageExtensions")
          # A test or e2e harness config: its routes are dropped like its pages.
          next if ignored_next_path?(file) || Noir::JSRouteExtractor.test_file?(file, content)
          rules = Noir::NextConfigRoutes.extract(content, file)
          configs[dir] = {file, rules} unless rules.empty? || configs.has_key?(dir)
        rescue IO::Error
          next
        end
      end
      configs
    end

    # The closest `next.config.*` directory above `path`.
    private def config_dir_for(path : String) : String?
      dir = File.dirname(Noir::PathScope.expand(path))
      loop do
        return dir if @next_base_paths.has_key?(dir)
        parent = File.dirname(dir)
        return if parent == dir
        dir = parent
      end
    end

    # An App Router `page.*`, or a Pages Router page outside `pages/api`:
    # served as GET at the URL its place in the router tree gives. Parallel
    # `@slot` and intercepting `(.)x` folders only render inside another
    # route, so they are left out.
    private def analyze_page_file(path : String, result : Array(Endpoint), mutex : Mutex)
      ext = PAGE_EXTENSIONS.find { |e| path.ends_with?(e) } || return
      return if path.ends_with?(".d.ts") || config_dir_for(path).try { |dir| @custom_page_extension_dirs.includes?(dir) }
      if File.basename(path) == "page#{ext}" && (relative = project_router_relative(path, "app"))
        dir = (parent = File.dirname(relative)) == "." ? "" : parent
        return if dir.split("/").any? { |seg| seg.starts_with?('@') || seg.starts_with?("(.") }
        url = app_route_url(path, dir) || return
        urls = catch_all_urls(url.size > 1 ? url.rstrip('/') : url, dir)
      elsif (relative = project_router_relative(path, "pages")) && !relative.starts_with?("api/")
        stem = relative[0, relative.size - ext.size]
        return if PAGES_ERROR_PAGES.includes?(stem) || stem.split("/").any?(&.starts_with?("_"))
        urls = catch_all_urls(normalize_url("#{base_path_for(path)}/" + convert_segments(stem)), stem)
      else
        return
      end

      content = (read_file_content(path) rescue nil) || return
      return if Noir::JSRouteExtractor.test_file?(path, content)
      sanitized = Noir::JSRouteExtractor.strip_js_comments(content)
      export = sanitized.match(PAGE_DEFAULT_EXPORT) || return
      line = line_number_for_index(sanitized, export.begin(0))
      urls.each do |served|
        endpoint = Endpoint.new(served, "GET")
        endpoint.kind = "page"
        endpoint.details = Details.new(PathInfo.new(path, line))
        Noir::URLPath.add_params(endpoint, served, Noir::URLPath::BRACE_CATCH_ALL)
        mutex.synchronize { result << endpoint }
      end
    end

    # A config rule's source, served at the methods of the one route its
    # destination reaches in the same project (a redirect answers GET). An
    # afterFiles or fallback source a file route answers is left out, as is
    # one an earlier rule matches (redirects first): that rule applies instead.
    private def emit_config_routes(configs : Hash(String, {String, Array(Noir::NextConfigRoutes::Rule)}), result : Array(Endpoint))
      return if configs.empty?
      served = result.map { |endpoint| {endpoint.method, endpoint.url} }.to_set
      configs.each do |dir, (file, rules)|
        routes = result.select do |endpoint|
          endpoint.kind.in?("", "page") && endpoint.details.code_paths.first?.try { |info| config_dir_for(info.path) == dir }
        end
        earlier = [] of Endpoint
        rules.each_with_index.to_a.sort_by! { |(rule, index)| {rule.table == "redirects" ? 0 : 1, index} }.each do |(rule, _)|
          base = rule.base_path ? base_path_for(file) : ""
          # An unconditional source it cannot write as a route may match any later one.
          alternatives = Noir::NextConfigRoutes.alternatives(rule.source) || (rule.conditional ? next : break)
          alternatives.each do |url, present|
            source = base + (Noir::NextConfigRoutes.sample_path(rule.source, present) || next)
            next unless matching_routes(source, earlier).empty?
            next if rule.phase.in?("afterFiles", "fallback") && !matching_routes(source, routes).empty?
            methods = rule.table == "redirects" ? ["GET"] : destination_methods(base, Noir::NextConfigRoutes.sample_path(rule.destination, present), routes)
            full = base.empty? || url != "/" ? base + url : base
            (methods || next).each do |method|
              next unless served.add?({method, full})
              endpoint = Endpoint.new(full, method)
              endpoint.kind = rule.table.rchop('s')
              endpoint.details = Details.new(PathInfo.new(file, rule.line))
              Noir::URLPath.add_params(endpoint, full, Noir::URLPath::BRACE_CATCH_ALL)
              endpoint.add_tag(Tag.new("conditional", "Applies only when the rule's has/missing conditions match", "analyzer")) if rule.conditional
              result << endpoint
            end
          end
          alternatives.each { |url, _| earlier << Endpoint.new(base.empty? || url != "/" ? base + url : base, "GET") } unless rule.conditional
        end
      end
    end

    # The methods of the one most specific route serving `sample`.
    private def destination_methods(base : String, sample : String?, routes : Array(Endpoint)) : Array(String)?
      matched = matching_routes(base + (sample || return), routes)
      return if matched.empty?
      best = matched.min_of { |endpoint| Noir::RouteMatcher.specificity(endpoint.url) }
      top = matched.select { |endpoint| Noir::RouteMatcher.specificity(endpoint.url) == best }
      return unless top.map(&.url).uniq!.size == 1
      HTTP_METHODS.select { |method| top.any? { |endpoint| endpoint.method == method } }
    end

    # Matched as Next.js routes: `{*x}` (`[...x]`) takes one or more segments.
    private def matching_routes(sample : String, routes : Array(Endpoint)) : Array(Endpoint)
      routes.select do |endpoint|
        details = endpoint.details
        details.technology = "js_nextjs"
        endpoint.details = details
        Noir::RouteMatcher.route_regex(endpoint).try(&.matches?(sample))
      end
    end

    # Every config is recorded, a missing `basePath` as "": a nested app
    # without one must not inherit its parent's.
    private def collect_base_paths : Hash(String, String)
      base_paths = {} of String => String
      CONFIG_BASENAMES.each do |basename|
        get_files_by_basename(basename).each do |file|
          content = Noir::JSRouteExtractor.strip_js_comments(read_file_content(file))
          dir = File.dirname(Noir::PathScope.expand(file))
          base_paths[dir] = config_base_path(content) || base_paths[dir]? || ""
        rescue IO::Error
          next
        end
      end
      base_paths
    end

    # A string literal, or an identifier bound to one in the same file; anything
    # else (env lookup, call, template) stays unresolved.
    private def config_base_path(content : String) : String?
      if literal = content.match(BASE_PATH_RE)
        return literal[2].rstrip('/')
      end
      name = content.match(BASE_PATH_IDENT_RE).try { |m| m[1]? || "basePath" } || return
      decl = /\b(?:const|let|var)\s+#{Regex.escape(name)}\s*(?::\s*string)?\s*=\s*(['"`])(\/[^'"`$\n]*)\1\s*(?:;|\n|\z)/
      content.match(decl).try(&.[2].rstrip('/'))
    end

    # `basePath` of the closest `next.config.*` above `path`.
    private def base_path_for(path : String) : String
      return "" if @next_base_paths.empty?
      config_dir_for(path).try { |dir| @next_base_paths[dir] } || ""
    end

    private def ignored_next_path?(path : String) : Bool
      # Scan-base-relative, never absolute: a `__tests__/` or `test/`
      # directory ABOVE the scan base is not this project's test tree.
      relative = base_relative_path(path)
      relative.includes?(".test.") || relative.includes?(".spec.") ||
        relative.includes?("/__tests__/") || relative.includes?("/__mocks__/") ||
        relative.includes?("/test/fixtures/") || relative.includes?("/tests/fixtures/") ||
        e2e_project?(relative)
    end

    # An e2e harness app, judged on the project location above the router
    # directory only: `app/api/e2e/...` below it is a real URL (dub).
    private def e2e_project?(relative : String) : Bool
      idx = [relative.index("/pages/api/"), relative.index("/app/")].compact.min? || return false
      relative[0..idx].matches?(Noir::JSRouteExtractor::STRICT_TEST_PATH_MARKER)
    end

    # The router-directory markers below name directories *inside* the
    # Next.js project, so they are matched on the scan-base-relative
    # path. On the absolute path a checkout that merely lived under an
    # `app/` directory turned every `route.ts` in the tree into an
    # app-router handler, and `String#index` (first occurrence) then
    # derived the URL from that outside directory.
    private def app_router_file?(path : String) : Bool
      return false unless base_relative_path(path).includes?("/app/")
      EXTENSIONS.any? { |ext| path.ends_with?("/route#{ext}") }
    end

    private def pages_router_file?(path : String) : Bool
      base_relative_path(path).includes?("/pages/api/")
    end

    # `path` below `router_dir` (`app`, `pages/api`), which sits at the top
    # of the closest Next.js project or in its `src/`: a project directory
    # itself named `app` is not the router. Nil when no project root is that
    # shape, and the caller falls back to the first marker in the path.
    private def project_router_relative(path : String, router_dir : String) : String?
      expanded = Noir::PathScope.expand(path)
      dir = File.dirname(expanded)
      loop do
        if @project_root_index.includes?(dir)
          relative = Noir::PathScope.base_relative(expanded, dir)
          return relative.lchop?("/#{router_dir}/") || relative.lchop?("/src/#{router_dir}/")
        end
        parent = File.dirname(dir)
        return if parent == dir
        dir = parent
      end
    end

    private def analyze_pages_router_file(path : String, result : Array(Endpoint), mutex : Mutex, include_callee : Bool)
      relative = project_router_relative(path, "pages/api") || begin
        scoped = base_relative_path(path)
        idx = scoped.index("/pages/api/") || return
        scoped[(idx + "/pages/api/".size)..-1]
      end
      relative = strip_extension(relative, EXTENSIONS)

      # Skip private folders/files (leading underscore)
      return if relative.split("/").any?(&.starts_with?("_"))

      url = "#{base_path_for(path)}/api/" + convert_segments(relative)
      url = normalize_url(url)

      begin
        content = read_file_content(path)
      rescue e
        logger.debug "Error reading file #{path}: #{e.message}"
        return
      end
      return if Noir::JSRouteExtractor.trpc_next_mount?(path, content)
      sanitized = Noir::JSRouteExtractor.strip_js_comments(content)

      methods = detect_pages_router_methods(sanitized)
      # Comments are blanked in place, so lines and callee positions still
      # match the file.
      table = Noir::JSHandlerTable.for(sanitized, path, include_callee)
      default_body_info = table.default.try { |fn| fn if fn.direct }

      scoped = Noir::JSRequestMethodScope.new(sanitized, methods).sources(path)

      catch_all_urls(url, relative).each do |served|
        emit_pages_router_endpoints(path, served, methods, sanitized, scoped, table, default_body_info, result, mutex, include_callee)
      end
    end

    private def emit_pages_router_endpoints(path : String, url : String, methods : Array(String), sanitized : String,
                                            scoped : Hash(String, String), table : Noir::JSHandlerTable::Table,
                                            default_body_info : Noir::JSHandlerTable::Fn?, result : Array(Endpoint),
                                            mutex : Mutex, include_callee : Bool)
      default_source_line = default_body_info.try(&.body_line) || 1
      methods.each do |method|
        endpoint = Endpoint.new(url, method)
        handler = verb_export_handler(sanitized, path, method) || default_export_handler(sanitized, path, method)
        body_info = exported_method_fn(table, method) || default_body_info || same_file_fn(table, path, handler)
        endpoint.details = Details.new(PathInfo.new(path, body_info.try(&.body_line) || default_source_line))
        endpoint.handler = handler

        Noir::URLPath.add_params(endpoint, url, Noir::URLPath::BRACE_CATCH_ALL)
        extract_pages_router_params(scoped[method], body_info.try(&.params) || "", endpoint)
        if include_callee
          attach_js_callees(endpoint, body_info.callees) if body_info
        end

        mutex.synchronize { result << endpoint }
      end
    end

    private def analyze_app_router_file(path : String, result : Array(Endpoint), mutex : Mutex, include_callee : Bool)
      relative = project_router_relative(path, "app") || begin
        scoped = base_relative_path(path)
        idx = scoped.index("/app/") || return
        scoped[(idx + "/app/".size)..-1]
      end
      # Drop /route.ext
      EXTENSIONS.each do |ext|
        if relative.ends_with?("/route#{ext}")
          relative = relative[0..(relative.size - "/route#{ext}".size - 1)]
          break
        elsif relative == "route#{ext}"
          relative = ""
          break
        end
      end

      url = app_route_url(path, relative) || return
      # App Router's `index` is an ordinary segment; only Pages Router
      # treats an `index` file as the parent URL.
      catch_all_urls(normalize_url(url, keep_index: true), relative).each do |served|
        analyze_route_handler_file(path, served, result, mutex, include_callee)
      end
    end

    # The URL an `app/` directory serves below its config's basePath: route
    # groups dropped, `[x]` as `{x}`. Nil inside a private `_folder`.
    private def app_route_url(path : String, relative : String) : String?
      return if relative.split("/").any?(&.starts_with?("_"))
      segments = relative.split("/").reject { |seg| seg.empty? || (seg.starts_with?("(") && seg.ends_with?(")")) }
      converted = segments.map { |seg| Noir::URLPath.bracket_segment(seg, catch_all: true) }
      "#{base_path_for(path)}/" + converted.join("/")
    end

    # Verb-exported Web `Request` handlers in one module, served at `url`.
    # Shared with Expo Router's `+api` files, which use the same shape.
    private def analyze_route_handler_file(path : String, url : String, result : Array(Endpoint), mutex : Mutex, include_callee : Bool)
      begin
        content = read_file_content(path)
      rescue e
        logger.debug "Error reading file #{path}: #{e.message}"
        return
      end
      sanitized = Noir::JSRouteExtractor.strip_js_comments(content)

      methods = extract_app_router_methods(sanitized, path, include_callee)
      methods = methods_from_reexport(path, sanitized) if methods.empty?
      return if methods.empty?

      table = Noir::JSHandlerTable.for(sanitized, path, include_callee)
      methods.each do |method|
        endpoint = Endpoint.new(url, method)
        # Read from the blanked text: `export {\n  list as GET, // x\n}` hid
        # the alias, and the line fell back to 1.
        handler = verb_export_handler(sanitized, path, method)
        method_body_info = exported_method_fn(table, method)
        param_source = method_body_info.try(&.body)
        method_body_info ||= same_file_fn(table, path, handler)
        # A wrapped handler (`export const PUT = withErrors(async (req) =>
        # …)`, or `withAuth(getHandler)` declared here) reads its own closure
        # plus the same-file helpers it calls (`validateRequest(req)` reading
        # `apiKey`); not the whole file, which holds the sibling verbs too.
        param_source ||= wrapped_param_source(sanitized, table, method, method_body_info.try(&.body)) || verb_export_slice(sanitized, method)
        same_file_line = handler.try { |h| h.line if h.path == path }
        endpoint.details = Details.new(PathInfo.new(path, method_body_info.try(&.body_line) || same_file_line || 1))
        endpoint.handler = handler

        Noir::URLPath.add_params(endpoint, url, Noir::URLPath::BRACE_CATCH_ALL)
        extract_app_router_params(param_source, endpoint)
        if include_callee
          attach_js_callees(endpoint, method_body_info.callees) if method_body_info
        end

        mutex.synchronize { result << endpoint }
      end
    end

    private def analyze_server_actions_file(path : String, result : Array(Endpoint), mutex : Mutex, include_callee : Bool)
      begin
        content = read_file_content(path)
      rescue e
        logger.debug "Error reading file #{path}: #{e.message}"
        return
      end

      # File must declare "use server" directive at the top
      return unless has_use_server_directive?(content)
      sanitized = Noir::JSRouteExtractor.strip_js_comments(content)

      seen = Set(String).new
      table = Noir::JSHandlerTable.for(sanitized, path, include_callee)

      # export async function NAME(args) { ... }
      sanitized.scan(/export\s+async\s+function\s+(\w+)\s*\(([^)]*)\)/) do |match|
        action_name = match[1]
        next unless seen.add?(action_name)
        register_server_action(path, action_name, match[2], sanitized, table, match, result, mutex, include_callee)
      end

      # export const NAME = async (args) => { ... }
      sanitized.scan(/export\s+const\s+(\w+)\s*=\s*async\s*\(([^)]*)\)/) do |match|
        action_name = match[1]
        next unless seen.add?(action_name)
        register_server_action(path, action_name, match[2], sanitized, table, match, result, mutex, include_callee)
      end

      # Note: `export default` actions are unaddressable by name, and
      # `export { foo, bar }` re-exports are out of scope (too complex to parse safely).
    end

    private def register_server_action(path : String, action_name : String, args : String,
                                       sanitized : String, table : Noir::JSHandlerTable::Table,
                                       match : Regex::MatchData, result : Array(Endpoint), mutex : Mutex, include_callee : Bool)
      param_body_info = table.exports[action_name]?.try { |fn| fn if fn.direct && fn.block }
      body = param_body_info.try(&.body) || ""

      url = "/" + action_name
      endpoint = Endpoint.new(url, "POST")
      endpoint.kind = "server-action"
      endpoint.details = Details.new(PathInfo.new(path, param_body_info.try(&.body_line) || line_number_for_index(sanitized, match.begin(0) || 0)))
      endpoint.handler = Handler.new(action_name, path, line_number_for_index(sanitized, match.begin(0) || 0))

      extract_server_action_params(args, body, endpoint)
      # The blanked body: a commented-out declaration of the same name no
      # longer lends its callees.
      attach_js_callees(endpoint, param_body_info.callees) if include_callee && param_body_info

      mutex.synchronize { result << endpoint }
    end

    # The function serving `method` when the module exports the verb: the
    # export itself (`export async function GET`), the local it aliases
    # (`export { list as GET }`), or what the wrapper it is bound to wraps
    # (`export const GET = withAuth(getHandler)`). Nil when no verb export.
    private def verb_export_handler(content : String, path : String, method : String) : Handler?
      if m = content.match(EXPORT_VERB_FUNCTION_RES[method]) || content.match(EXPORT_VERB_CONST_ARROW_RES[method])
        return Handler.new(method, path, line_number_for_index(content, m.begin(0)))
      end
      if local = exported_alias_for_method(content, method)
        line = line_number_for_index(content, content.index(EXPORT_VERB_BRACE_RES[method]) || 0)
        return function_handler(local, content, path) || Handler.new(local, path, line)
      end
      if m = content.match(EXPORT_VERB_CONST_RES[method])
        return wrapped_handler(content, m.end(0), path, method, line_number_for_index(content, m.begin(0)))
      end
      # `export const { GET, POST } = handlers` (Auth.js v5)
      if m = content.match(EXPORT_VERB_CONST_BRACE_RES[method])
        Handler.new(method, path, line_number_for_index(content, m.begin(0)))
      end
    end

    LOCAL_CALL_RE = /(?<![\w$.])([A-Za-z_$][\w$]*)\s*\(/

    # The wrapped function's body, else the wrapper call holding the inline
    # closure, plus the bodies of the same-file functions it hands the
    # request to (`validateRequest(req)`; one hop, never a sibling verb).
    # Nil when the export is not a wrapper call.
    private def wrapped_param_source(content : String, table : Noir::JSHandlerTable::Table, method : String, wrapped_body : String?) : String?
      source = wrapped_body || begin
        m = content.match(EXPORT_VERB_CONST_RES[method]) || return
        rest = content[m.end(0)..]
        call = rest.match(WRAPPER_CALL) || return
        close = Noir::JSRouteExtractor.find_matching_paren(rest, call.end(0) - 1) || return
        rest[0..close]
      end
      parts = [source]
      seen = Set(String).new
      source.scan(LOCAL_CALL_RE) do |local_call|
        name = local_call[1]
        next if HTTP_METHODS.includes?(name) || seen.includes?(name)
        close = Noir::JSRouteExtractor.find_matching_paren(source, local_call.end(0) - 1) || next
        args = split_top_level_commas(source[local_call.end(0)...close]).map(&.strip)
        next unless args.any?(&.matches?(Noir::JSRouteExtractor::REQUEST_RECEIVER_NAME))
        seen << name
        local_block_fn(table, name).try { |fn| parts << fn.body }
      end
      parts.join("\n")
    end

    # `export const GET = withAuth(getHandler)`: the wrapped function's body
    # when it is declared in this file, for the line, params and callees.
    private def same_file_fn(table : Noir::JSHandlerTable::Table, path : String, handler : Handler?) : Noir::JSHandlerTable::Fn?
      local_block_fn(table, handler.name) if handler && handler.path == path
    end

    # The function the module exports as `method`, written in place or
    # aliased to a local (`export { list as GET }`); not one reached through
    # a wrapper call.
    private def exported_method_fn(table : Noir::JSHandlerTable::Table, method : String) : Noir::JSHandlerTable::Fn?
      table.exports[method]?.try { |fn| fn if fn.direct }
    end

    # A top-level function with a braced body: `const norm = (s) => s.trim()`
    # has none to read.
    private def local_block_fn(table : Noir::JSHandlerTable::Table, name : String) : Noir::JSHandlerTable::Fn?
      table.locals[name]?.try { |fn| fn if fn.direct && fn.block }
    end

    # The pages-router default export: a function declared in place, or the
    # function it names through a wrapper call or, for a verb-keyed
    # `export default wrapper({ GET: ... })`, through `method`'s value.
    private def default_export_handler(content : String, path : String, method : String) : Handler?
      if m = content.match(DEFAULT_EXPORT_FUNCTION)
        return Handler.new(m[1]? || "default", path, line_number_for_index(content, m.begin(0)))
      end
      if m = content.match(REEXPORT_DEFAULT)
        name = m[1]? || "default"
        return Noir::JSHandlerResolver.resolve_module_export(m[2], name, path) ||
          Handler.new(name, path, line_number_for_index(content, m.begin(0)))
      end
      m = content.match(DEFAULT_EXPORT) || return
      line = line_number_for_index(content, m.begin(0))
      if content.match(DEFAULT_EXPORT_CALL_OBJECT).try(&.begin(0)) == m.begin(0)
        open = content.index('{', m.end(0)) || return
        close = Noir::JSRouteExtractor.find_matching_brace(content, open) || return
        Noir::TopLevelSplit.split(content[(open + 1)...close], ',', Noir::TopLevelSplit::Rules::JS_POSITIONAL_ARGS).each do |part|
          key = part.match(VERB_MAP_KEY)
          next unless key && key[1] == method
          # `GET: wrap(h)`, shorthand `GET`; a method body `GET() {` is inline.
          value = key[0].ends_with?(':') ? part[key.end(0)..] : (key[0].ends_with?('(') ? "" : key[1])
          return resolved_or_export(unwrap_handler(value, content, path), "default", path, line)
        end
        return Handler.new("default", path, line)
      end
      wrapped_handler(content, m.end(0), path, "default", line)
    end

    # `export_name`'s value from `start`: a reference, or a call whose first
    # argument (unwrapped a few levels) is one. Points at the export line
    # when what it wraps is not a definition the scan can open.
    private def wrapped_handler(content : String, start : Int32, path : String, export_name : String, line : Int32) : Handler
      rest = content[start..]
      value = if call = rest.match(WRAPPER_CALL)
                close = Noir::JSRouteExtractor.find_matching_paren(rest, call.end(0) - 1)
                # `withX(opts)(handler)`: the first call's argument is not the handler.
                close && !rest[(close + 1)..].lstrip.starts_with?('(') ? rest[0..close] : ""
              else
                rest[/\A\s*[\w$.]+/]? || ""
              end
      resolved_or_export(unwrap_handler(value, content, path), export_name, path, line)
    end

    private def resolved_or_export(handler : Handler?, export_name : String, path : String, line : Int32) : Handler
      handler || Handler.new(export_name, path, line)
    end

    # `reference` resolved to a definition that is a function: `NextAuth(
    # authOptions)` wraps a config object, which serves nothing.
    private def function_handler(reference : String, content : String, path : String) : Handler?
      handler = Noir::JSHandlerResolver.resolve(reference, content, path) || return
      def_path, def_line = handler.path, handler.line
      return unless def_path && def_line
      source = def_path == path ? content : (read_file_content(def_path) rescue return)
      handler if source.lines[def_line - 1]?.try(&.matches?(FUNCTION_DEFINITION_LINE))
    end

    # `defaultResponder(handler)`, `Promise.resolve({ default: wrap(h) })`,
    # `import("./_get")`: peel wrapper calls (first argument) and
    # `{ default: x }` objects down to a reference or a dynamic import.
    private def unwrap_handler(value : String, content : String, path : String) : Handler?
      text = value.strip.chomp(';').strip
      4.times do
        if m = text.match(DYNAMIC_IMPORT)
          return Noir::JSHandlerResolver.resolve_module_export(m[1], nil, path)
        end
        return function_handler(text, content, path) if text.matches?(Noir::JSHandlerResolver::REFERENCE_RE)
        if m = text.match(DEFAULT_KEY_OBJECT)
          text = m[1].strip
          next
        end
        call = text.match(WRAPPER_CALL) || return
        close = Noir::JSRouteExtractor.find_matching_paren(text, call.end(0) - 1) || return
        text = Noir::TopLevelSplit.split(text[call.end(0)...close], ',', Noir::TopLevelSplit::Rules::JS_POSITIONAL_ARGS).first?.try(&.strip) || return
      end
      nil
    end

    private def exported_alias_for_method(content : String, method : String) : String?
      content.scan(/export\s+\{([^}]+)\}/) do |match|
        split_top_level_commas(match[1]).each do |part|
          pieces = part.strip.split(/\s+as\s+/)
          next if pieces.empty?

          if pieces.size == 1
            name = pieces[0].strip
            return name if name == method
          elsif pieces.size == 2
            local_name = pieces[0].strip
            exported_name = pieces[1].strip
            return local_name if exported_name == method
          end
        end
      end
      nil
    end

    private def detect_pages_router_methods(content : String) : Array(String)
      # If named HTTP method exports exist, use them; otherwise default handler covers all.
      explicit = [] of String
      HTTP_METHODS.each do |m|
        if content.match(EXPORT_VERB_FUNCTION_RES[m]) ||
           content.match(EXPORT_VERB_CONST_RES[m])
          explicit << m
        end
      end

      return explicit unless explicit.empty?

      if mapped = default_export_verb_map(content)
        return mapped
      end

      # Heuristic: look for req.method checks to infer declared methods.
      bare = binds_bare_method?(content)
      inferred = [] of String
      content.scan(bare ? METHOD_EQ_BARE : METHOD_EQ) do |m|
        method = m[1]
        inferred << method if HTTP_METHODS.includes?(method) && !inferred.includes?(method)
      end

      # `if (req.method !== 'POST') return res.status(405)...` — an early
      # exit guard names the methods that get past it. A negation that only
      # gates some branch says nothing, so it must lead to a rejection, and
      # only an `||` arm made purely of `&&`-joined method negations bounds
      # the method (`!== 'GET' && !token` still lets an authed POST in).
      if content.includes?("!=")
        ne = bare ? METHOD_NE_BARE : METHOD_NE
        content.scan(METHOD_GUARD) do |guard|
          next unless guard[2]? || rejecting_consequent?(guard[3]? || guard[4]? || "")
          guard[1].split("||").each do |arm|
            next unless arm.gsub(ne, "").gsub(/[\s()&]/, "").empty?
            arm.scan(ne) do |m|
              method = m[1]
              inferred << method if HTTP_METHODS.includes?(method) && !inferred.includes?(method)
            end
          end
        end
      end

      Noir::JSRouteExtractor.strip_js_comments(content).scan(METHOD_PINNED_CALL) do |m|
        inferred << m[1] unless inferred.includes?(m[1])
      end

      infer_switch_method_cases(content, bare).each do |method|
        inferred << method if HTTP_METHODS.includes?(method) && !inferred.includes?(method)
      end

      content.scan(bare ? METHOD_INCLUDES_BARE : METHOD_INCLUDES) do |m|
        m[1].scan(/['"]([A-Z]+)['"]/) do |mm|
          method = mm[1]
          inferred << method if HTTP_METHODS.includes?(method) && !inferred.includes?(method)
        end
      end

      return inferred unless inferred.empty?

      # Default-export handler — applies to ALL methods.
      ["GET", "POST", "PUT", "DELETE", "PATCH"]
    end

    # Verb keys of the object literal passed to the default-export call, or
    # nil when there is none or it cannot be read completely (spread or
    # computed key). Uppercase keys only.
    private def default_export_verb_map(content : String) : Array(String)?
      start = content.match(DEFAULT_EXPORT_CALL_OBJECT) || return
      open = start.end(0) - 1
      close = Noir::JSRouteExtractor.find_matching_brace(content, open) || return
      verbs = [] of String
      Noir::TopLevelSplit.split(content[(open + 1)...close], ',', Noir::TopLevelSplit::Rules::JS_POSITIONAL_ARGS).each do |part|
        return if part.starts_with?("...") || part.starts_with?('[')
        if key = part.match(VERB_MAP_KEY)
          verbs << key[1]
        end
      end
      HTTP_METHODS.select { |m| verbs.includes?(m) } unless verbs.empty?
    end

    # A block or `return` statement that rejects the request outright, with
    # no nested condition ahead of the rejection: the write branch of
    # `if (req.method !== 'GET') { if (!id) return res.status(400) ... }`
    # validates, it does not reject non-GET methods.
    private def rejecting_consequent?(text : String) : Bool
      return false unless reject = text =~ GUARD_REJECTS
      conditional = text =~ GUARD_CONDITIONAL
      conditional.nil? || reject < conditional
    end

    # `const method = req.method`, or `method` among the top-level keys of
    # an object pattern destructured from the request — nested patterns
    # (`{ query: { id }, method }`) are dropped before looking.
    private def binds_bare_method?(content : String) : Bool
      return true if content.matches?(METHOD_FROM_REQUEST)
      content.scan(DESTRUCTURE_FROM_REQUEST) do |m|
        return true if m[1].gsub(/\{[^{}]*\}/, "").matches?(BARE_METHOD_KEY)
      end
      false
    end

    private def infer_switch_method_cases(content : String, bare : Bool) : Array(String)
      methods = [] of String
      content.scan(bare ? METHOD_SWITCH_BARE : METHOD_SWITCH) do |match|
        match_end = match.end(0)
        next unless match_end

        open_brace = content.index("{", match_end)
        next unless open_brace

        close_brace = Noir::JSRouteExtractor.find_matching_brace(content, open_brace)
        next unless close_brace

        content[(open_brace + 1)...close_brace].scan(/case\s+['"]([A-Z]+)['"]\s*:/) do |case_match|
          method = case_match[1]
          methods << method if HTTP_METHODS.includes?(method) && !methods.includes?(method)
        end
      end
      methods
    end

    # The verbs the module exports, in any form the table sees (a verb named
    # only inside a string or template is not one). A file that does not
    # parse cleanly falls back to the export-shaped text.
    private def extract_app_router_methods(content : String, path : String, include_callee : Bool = false) : Array(String)
      table = Noir::JSHandlerTable.for(content, path, include_callee)
      return HTTP_METHODS.select { |m| table.export_names.includes?(m) } unless table.parse_error?

      HTTP_METHODS.select do |m|
        content.matches?(EXPORT_VERB_FUNCTION_RES[m]) ||
          content.matches?(EXPORT_VERB_CONST_RES[m]) ||
          content.matches?(EXPORT_VERB_BRACE_RES[m]) ||
          content.matches?(EXPORT_VERB_CONST_BRACE_RES[m])
      end
    end

    # Param source for a verb whose function the table could not open: its
    # own export up to the next one, never the whole file (which holds the
    # sibling verbs too). A file with no verb token at all (wholesale
    # `export * from`) is its own source.
    private def verb_export_slice(content : String, method : String) : String
      start = [EXPORT_VERB_FUNCTION_RES, EXPORT_VERB_CONST_RES, EXPORT_VERB_BRACE_RES, EXPORT_VERB_CONST_BRACE_RES]
        .compact_map { |patterns| content.index(patterns[method]) }.min? || return content
      content[start...(content.index(/\bexport\s/, start + 6) || content.size)]
    end

    # An app-router `route.ts` may re-export its verb handlers wholesale
    # from another route via `export * from "<spec>"` (dub uses this for
    # ~18 alias routes). The file itself carries no verb token, so resolve
    # the target relative to this file, read it, and report ITS methods —
    # emitted at the current file's URL by the caller. Bounded recursion
    # follows a chain of re-exports.
    private def methods_from_reexport(path : String, content : String, depth : Int32 = 0) : Array(String)
      return [] of String if depth > 3
      specs = [] of String
      content.scan(/export\s+\*\s+from\s+['"]([^'"]+)['"]/) { |m| specs << m[1] }
      return [] of String if specs.empty?

      methods = [] of String
      specs.each do |spec|
        target = Noir::ImportGraph.resolve_relative_import(path, spec, boundary: import_boundary_for(path))
        next unless target
        begin
          target_content = Noir::JSRouteExtractor.strip_js_comments(read_file_content(target))
        rescue
          next
        end
        found = extract_app_router_methods(target_content, target)
        found = methods_from_reexport(target, target_content, depth + 1) if found.empty?
        methods.concat(found)
      end
      methods.uniq
    end

    # The handler's reads through the request reader the serverless
    # adapters share, which renames its first parameter to `req`. The Pages
    # Router parses the body per its content type, so a field stays `body`.
    private def extract_pages_router_params(content : String, params : String, endpoint : Endpoint)
      handler = Noir::JSServerlessFunctionExtractor::Handler.new("default", params, content, 1, 1, [] of Noir::JSCalleeExtractor::Entry, [] of String)
      Noir::JSServerlessFunctionExtractor.extract_request_params(handler, endpoint, :request)
      # A dynamic segment's value is what `req.query.id` reads under `[id]`:
      # it is the path parameter, not a query string key.
      path_names = endpoint.params.select(&.param_type.==("path")).map(&.name)
      endpoint.params.reject! { |param| param.param_type == "query" && path_names.includes?(param.name) }
      endpoint.params.map! do |param|
        param.param_type = "body" if param.param_type == "json"
        param
      end
    end

    private def extract_app_router_params(content : String, endpoint : Endpoint)
      # request.nextUrl.searchParams.get("X") or searchParams.get("X")
      content.scan(/(?:searchParams|nextUrl\.searchParams)\.(?:get|getAll|has)\s*\(\s*['"]([^'"]+)['"]\s*\)/) do |m|
        add_param(endpoint, m[1], "query")
      end
      # `const sp = request.nextUrl.searchParams; sp.get("X")`
      content.scan(/(?:const|let|var)\s+([A-Za-z_$][\w$]*)\s*=\s*(?:[\w$.]+|new\s+URL\s*\([^()]*\))\.searchParams\s*(?:[;\n]|\z)/) do |m|
        content.scan(cached_regex("nextjs:var_query:#{m[1]}") { /(?<![\w$.])#{Regex.escape(m[1])}\.(?:get|getAll|has)\s*\(\s*['"]([^'"]+)['"]\s*\)/ }) do |mm|
          add_param(endpoint, mm[1], "query")
        end
      end

      # await request.json() — body present; try to extract field access patterns
      if content.includes?("request.json()") || content.includes?(".json()")
        # Destructured: const { foo, bar } = await request.json()
        content.scan(/(?:const|let|var)\s*\{\s*([^}]+?)\s*\}\s*=\s*(?:await\s+)?(?:request|req)\.json\s*\(\s*\)/) do |m|
          extract_simple_destructure_params(m[1]).each do |name|
            add_param(endpoint, name, "json")
          end
        end

        # Aliased: const body = await request.json(); then body.X or body["X"]
        content.scan(/(?:const|let|var)\s+(\w+)\s*=\s*(?:await\s+)?(?:request|req)\.json\s*\(\s*\)/) do |m|
          varname = m[1]
          content.scan(cached_regex("nextjs:var_dot:#{varname}") { /\b#{Regex.escape(varname)}\.(\w+)/ }) do |mm|
            add_param(endpoint, mm[1], "json")
          end
          content.scan(cached_regex("nextjs:var_bracket:#{varname}") { /\b#{Regex.escape(varname)}\[['"]([^'"]+)['"]\]/ }) do |mm|
            add_param(endpoint, mm[1], "json")
          end
        end
      end

      # formData: const formData = await request.formData(); formData.get("name")
      if content.includes?("formData()")
        form_vars = ["formData"]
        content.scan(/(?:const|let|var)\s+(\w+)\s*=\s*(?:await\s+)?(?:request|req)\.formData\s*\(\s*\)/) do |m|
          form_vars << m[1] unless form_vars.includes?(m[1])
        end
        form_vars.each do |varname|
          content.scan(cached_regex("nextjs:var_form:#{varname}") { /\b#{Regex.escape(varname)}\.(?:get|getAll|has)\s*\(\s*['"]([^'"]+)['"]\s*\)/ }) do |m|
            add_param(endpoint, m[1], "form")
          end
        end
      end

      # Headers — Web Request API (request/req object)
      content.scan(/(?:request|req)\.headers\.get\s*\(\s*['"]([^'"]+)['"]\s*\)/) do |m| # .get("literal")
        add_param(endpoint, m[1], "header")
      end
      content.scan(/(?:request|req)\.headers\.get\s*\(\s*([A-Za-z_$]\w*)\s*\)/) do |m| # .get(CONST) — unresolved
        add_unresolved_param(endpoint, m[1], "header")
      end

      # Request cookies — NextRequest: request.cookies.get("session")
      content.scan(/(?:request|req)\.cookies\.(?:get|has)\s*\(\s*['"]([^'"]+)['"]\s*\)/) do |m|
        add_param(endpoint, m[1], "cookie")
      end

      # headers() / cookies() from "next/headers", read in place
      # (`headers().get`, Next 15's `(await headers()).get`) or through a
      # variable (`const store = await cookies(); store.get`).
      {"headers" => "header", "cookies" => "cookie"}.each do |fn, type|
        content.scan(cached_regex("nextjs:call_get:#{fn}") { /#{fn}\(\)\)?\.get\s*\(\s*['"]([^'"]+)['"]\s*\)/ }) do |m| # .get("literal")
          add_param(endpoint, m[1], type)
        end
        content.scan(cached_regex("nextjs:call_get_ident:#{fn}") { /#{fn}\(\)\)?\.get\s*\(\s*([A-Za-z_$]\w*)\s*\)/ }) do |m| # .get(CONST) — unresolved
          add_unresolved_param(endpoint, m[1], type)
        end
        content.scan(cached_regex("nextjs:call_var:#{fn}") { /(?:const|let|var)\s+(\w+)\s*=\s*(?:await\s+)?#{fn}\s*\(\s*\)/ }) do |m|
          varname = m[1]
          content.scan(cached_regex("nextjs:var_get:#{varname}") { /\b#{Regex.escape(varname)}\.get\s*\(\s*['"]([^'"]+)['"]\s*\)/ }) do |mm| # store.get("literal")
            add_param(endpoint, mm[1], type)
          end
          content.scan(cached_regex("nextjs:var_get_ident:#{varname}") { /\b#{Regex.escape(varname)}\.get\s*\(\s*([A-Za-z_$]\w*)\s*\)/ }) do |mm| # store.get(CONST) — unresolved
            add_unresolved_param(endpoint, mm[1], type)
          end
        end
      end
    end

    private def extract_server_action_params(args : String, body : String, endpoint : Endpoint)
      # Scan the action body for .get("X") calls (formData.get / data.get, etc.) → form param
      body.scan(/\.get\s*\(\s*['"]([^'"]+)['"]\s*\)/) do |m|
        add_param(endpoint, m[1], "form")
      end

      # Extract only simple top-level identifier args (skip anything with {, <, =, ()
      split_top_level_commas(args).each do |arg|
        arg = arg.strip
        next if arg.empty?
        # `({ id, name: title = "" }: Input)`: the object's keys are the fields.
        if arg.starts_with?('{') && (close = Noir::JSRouteExtractor.find_matching_brace(arg, 0))
          split_top_level_commas(arg[1...close]).each do |prop|
            key = prop.strip.split(/[:=]/, 2).first.strip
            add_param(endpoint, key, "body") if key.matches?(/\A\w+\z/)
          end
          next
        end
        # Strip type annotation (everything after `:`)
        name_part = arg.split(":").first.strip
        # Skip destructures, generics, default values, nested calls
        next if name_part.includes?("{") || name_part.includes?("(") ||
                name_part.includes?("<") || name_part.includes?("=")
        next unless name_part.match(/^\w+$/)
        next if name_part == "formData"
        add_param(endpoint, name_part, "body")
      end
    end

    # Unlike every other JS/TS splitter this one has NO quote handling at all,
    # counts `<` `>` as nesting, and neither strips nor drops empty parts —
    # reproduced verbatim from the body it replaces.
    #
    # The two callers explain the shape: `exported_alias_for_method` passes the
    # inside of an `export { a, b as c }` clause and
    # `extract_server_action_params` passes a TypeScript parameter list, so
    # generics have to nest (`{ params }: { params: Promise<{ id: string }> }`)
    # but neither input can contain a string literal. Both strip each part and
    # skip the empties themselves.
    SPLIT_TOP_LEVEL_COMMAS_RULES = Noir::TopLevelSplit::Rules.new(
      nest: Noir::TopLevelSplit::Nest::Paren | Noir::TopLevelSplit::Nest::Bracket |
            Noir::TopLevelSplit::Nest::Brace | Noir::TopLevelSplit::Nest::Angle,
      quotes: "",
      escape: Noir::TopLevelSplit::Escape::None,
      strip: false,
      empties: Noir::TopLevelSplit::Empties::Keep,
      per_kind: false,
      clamp: true,
    )

    # Split a comma-separated string at top-level commas only (ignoring those inside
    # braces, brackets, parens, or angle brackets).
    private def split_top_level_commas(s : String) : Array(String)
      Noir::TopLevelSplit.split(s, ',', SPLIT_TOP_LEVEL_COMMAS_RULES)
    end

    # Extract only simple top-level identifiers from a flat destructure body.
    # Returns [] if the destructure contains nested structures, type annotations,
    # or default values (too complex to parse safely).
    private def extract_simple_destructure_params(destructure : String) : Array(String)
      return [] of String if destructure.includes?("{") || destructure.includes?("(") ||
                             destructure.includes?("<") || destructure.includes?("=") ||
                             destructure.includes?(":")
      destructure.split(",").map(&.strip).select(&.match(/^\w+$/))
    end

    # `[[...seed]]` also serves the URL without the segment (`/api/og`).
    private def catch_all_urls(url : String, relative : String) : Array(String)
      m = url.match(/\/\{\*(\w+)\}\z/) || return [url]
      return [url] unless relative.includes?("[[...#{m[1]}]]")
      bare = url[0, url.size - m[0].size]
      [bare.empty? ? "/" : bare, url]
    end

    private def add_param(endpoint : Endpoint, name : String, type : String)
      return if name.empty?
      endpoint.push_param(Param.new(name, "", type))
    end

    private def add_unresolved_param(endpoint : Endpoint, name : String, type : String)
      return if name.empty?
      param = Param.new(name, "", type)
      param.add_tag(Tag.new("unresolved", "Key is a variable/constant identifier, not a string literal", "analyzer"))
      endpoint.push_param(param)
    end

    private def convert_segments(relative : String) : String
      segments = relative.split("/").reject(&.empty?)
      segments.map { |seg| Noir::URLPath.bracket_segment(seg, catch_all: true) }.join("/")
    end

    private def has_use_server_directive?(content : String) : Bool
      stripped = content.lstrip
      # Skip leading comments
      while stripped.starts_with?("//") || stripped.starts_with?("/*")
        if stripped.starts_with?("//")
          newline = stripped.index('\n')
          return false if newline.nil?
          stripped = stripped[(newline + 1)..].lstrip
        else
          close = stripped.index("*/")
          return false if close.nil?
          stripped = stripped[(close + 2)..].lstrip
        end
      end

      directive_size = if stripped.starts_with?(%("use server")) || stripped.starts_with?(%('use server'))
                         12
                       else
                         return false
                       end
      tail = stripped[directive_size..]
      line_break_seen = false
      loop do
        while !tail.empty? && tail[0].whitespace?
          line_break_seen ||= tail[0] == '\n' || tail[0] == '\r'
          tail = tail[1..]
        end
        if tail.starts_with?("//")
          newline = tail.index('\n')
          if newline
            line_break_seen = true
            tail = tail[(newline + 1)..]
          else
            tail = ""
          end
        elsif tail.starts_with?("/*")
          close = tail.index("*/") || return false
          line_break_seen ||= tail[0...(close + 2)].includes?('\n')
          tail = tail[(close + 2)..]
        else
          break
        end
      end
      return true if tail.empty? || tail.starts_with?(";")
      return false unless line_break_seen
      return true if tail.starts_with?("++") || tail.starts_with?("--")
      return false if tail[0].in?('.', '?', '(', '[', '`', '+', '-', '*', '/', '%', '&', '|', '^', '=', '!', '<', '>')
      return false if tail.matches?(/\A(?:in|instanceof|as|satisfies)\b/)

      true
    end

    private def normalize_url(url : String, keep_index : Bool = false) : String
      url = url.gsub(/\/+/, "/")
      url = url.sub(/\/index$/, "") unless keep_index
      url = url.sub(/\/+$/, "") unless url == "/"
      url = "/" if url.empty?
      url
    end
  end
end
