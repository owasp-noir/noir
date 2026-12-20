require "../../utils/char_offsets"
require "../../models/analyzer"
require "../../miniparsers/js_callee_extractor"

module Analyzer::Javascript
  abstract class JavascriptEngine < Analyzer
    # Default extension set for JavaScript/TypeScript source files.
    # Analyzers with a different filter (e.g. Nitro adds `.mts`, NestJS JS
    # only uses `.js`/`.jsx`) pass their own list to `parallel_file_scan`.
    #
    # This list mirrors what the JS detectors declare in `extensions:`
    # (`.js .mjs .cjs .jsx .ts .mts .cts .tsx`). It has to: detection and analysis
    # read the same tree, so any extension a detector accepts but this
    # list omits produces a project that detects fine and then yields
    # zero endpoints, with nothing logged and nothing for `--strict` to
    # report. `.mjs`/`.cjs` were exactly that hole — an ESM Express app
    # (`app.mjs`) detected as `js_express` and returned no routes.
    # Analyzers that pass their own list (koa, hapi, sails, adonisjs,
    # elysia, feathers, ...) already spelled `.mjs`/`.cjs` out by hand;
    # the six that relied on this default (express, fastify, hono,
    # restify, apollo, graphql_yoga, plus socketio) silently did not.
    DEFAULT_EXTENSIONS      = [".js", ".mjs", ".cjs", ".jsx", ".ts", ".mts", ".cts", ".tsx"]
    JS_PROJECT_ROOT_MARKERS = [
      "package.json",
      "next.config.js", "next.config.ts", "next.config.mjs", "next.config.cjs",
      "svelte.config.js", "svelte.config.ts", "svelte.config.mjs", "svelte.config.cjs",
    ]

    # Walk matching source files concurrently. Candidates come from the
    # CodeLocator extension index so monorepo `file_map` entries in other
    # languages never enter the channel. Paths are detector-registered
    # regular files — skip the redundant `File.exists?` / `File.directory?`
    # syscalls (missing files surface as read errors and are logged).
    #
    # Name-consistent with the other engines' `parallel_file_scan` helpers.
    protected def parallel_file_scan(extensions : Array(String) = DEFAULT_EXTENSIONS, &block : String -> Nil) : Nil
      scan_files(get_files_by_extensions(extensions), &block)
    end

    # Crystal recompiles an interpolated regex literal (/...#{x}.../) on
    # every evaluation — a full PCRE2 JIT compile. Patterns keyed by a
    # discovered name ("req", "query", "body", router vars, ...) are
    # low-cardinality across a scan, so memoize them per analyzer
    # instance. The plain Hash is safe under parallel_file_scan: its
    # workers run on the default execution context, which Crystal 1.21
    # starts with parallelism 1, so they can change OS threads (SYSMON
    # hands the scheduler off a thread blocked in a syscall) but never run
    # at the same time. Fibers on `Noir::WorkerThreads` do run in parallel
    # and must not reach this cache.
    @dynamic_regex_cache = Hash(String, Regex).new

    # `route_recorded_for_file?` is used by framework-specific fallbacks
    # while they append to one scan-wide result. Keep an incremental index
    # so every route does not rescan all earlier endpoints.
    @route_recorded_result_id : UInt64? = nil
    @route_recorded_indexed_count = 0
    @route_recorded_keys = Set({String, String, String}).new

    def initialize(options : Hash(String, YAML::Any))
      super(options)
    end

    protected def reset_route_recording_index : Nil
      @route_recorded_result_id = nil
      @route_recorded_indexed_count = 0
      @route_recorded_keys.clear
    end

    protected def cached_regex(key : String, & : -> Regex) : Regex
      @dynamic_regex_cache.fetch(key) do
        @dynamic_regex_cache[key] = yield
      end
    end

    protected def attach_js_callees(endpoint : Endpoint, callees : Array(Noir::JSCalleeExtractor::Entry))
      callees.each do |name, callee_path, line|
        endpoint.push_callee(Callee.new(name, path: callee_path, line: line))
      end
    end

    # Endpoint for a file-routed framework (Astro, Fresh, Remix, SvelteKit):
    # every `{name}` placeholder in the URL becomes a path param.
    protected def file_route_endpoint(url : String, verb : String, path : String, line : Int32 = 1) : Endpoint
      endpoint = Endpoint.new(url, verb)
      endpoint.details = Details.new(PathInfo.new(path, line))
      if url.includes?('{') && url.includes?('}')
        url.scan(/\{(\w+)\}/) do |match|
          endpoint.push_param(Param.new(match[1], "", "path"))
        end
      end
      endpoint
    end

    # `path` minus the first of `extensions` it ends with (file-routed
    # frameworks: Astro, Next.js, Nuxt).
    protected def strip_extension(path : String, extensions : Array(String)) : String
      extensions.each do |ext|
        return path[0..(path.size - ext.size - 1)] if path.ends_with?(ext)
      end
      path
    end

    # ---- tree-sitter object-literal helpers (Fastify, Feathers, tRPC) ----

    # The key of a `pair` / `method_definition` as plain text. tRPC
    # overrides it to also read `[computed]` keys.
    protected def property_key_name(node : LibTreeSitter::TSNode?, source : String) : String
      return "" unless node
      unwrapped = Noir::TreeSitter.unwrap_expression(node)
      case Noir::TreeSitter.node_type(unwrapped)
      when "identifier", "property_identifier"
        Noir::TreeSitter.node_text(unwrapped, source)
      when "string", "template_string"
        decode_string(unwrapped, source) || ""
      else
        ""
      end
    end

    # The value node of property `name` in an object literal, or the
    # shorthand identifier itself for `{ name }`.
    protected def extract_prop_value(obj_node : LibTreeSitter::TSNode, name : String, source : String) : LibTreeSitter::TSNode?
      obj_node = Noir::TreeSitter.unwrap_expression(obj_node)
      return unless Noir::TreeSitter.node_type(obj_node) == "object"
      Noir::TreeSitter.each_named_child(obj_node) do |child|
        case Noir::TreeSitter.node_type(child)
        when "pair"
          if key_node = Noir::TreeSitter.field(child, "key")
            return Noir::TreeSitter.field(child, "value") if property_key_name(key_node, source) == name
          end
        when "shorthand_property_identifier"
          return child if Noir::TreeSitter.node_text(child, source) == name
        end
      end
      nil
    end

    # A quoted string or substitution-free template literal, unquoted;
    # nil for anything else.
    protected def decode_string(node : LibTreeSitter::TSNode, source : String) : String?
      node = Noir::TreeSitter.unwrap_expression(node)
      case Noir::TreeSitter.node_type(node)
      when "string"
        raw = Noir::TreeSitter.node_text(node, source).strip
        return if raw.size < 2
        raw[1..-2]
      when "template_string"
        raw = Noir::TreeSitter.node_text(node, source).strip
        return if raw.size < 2
        return if raw.includes?("${")
        raw[1..-2]
      end
    end

    # `MatchData#begin` is a CHAR index; the inherited helper is the one
    # that converts it to a byte offset before counting newlines. This used
    # to slice `content.to_slice[0, start]` with the char index directly,
    # which undercounts on any source with non-ASCII before the match.
    protected def line_for_match(content : String, match : Regex::MatchData) : Int32
      line_number_for_index(content, match.begin(0) || 0)
    end

    # Verb-named exports of a file-routed API module (Astro, SvelteKit).
    FILE_ROUTE_METHODS = ["GET", "POST", "PUT", "DELETE", "PATCH", "HEAD", "OPTIONS"]

    # Lowest-cost defaults for endpoints whose handler doesn't
    # advertise its verbs explicitly. Mirrors the Next.js fallback.
    FALLBACK_API_METHODS = ["GET", "POST", "PUT", "DELETE", "PATCH"]

    # Compiled once per verb — interpolated regex literals would otherwise
    # be rebuilt (full PCRE2 compile) for every method on every file.
    # Exports that answer every method without its own export: Astro's
    # `ALL`, SvelteKit's `fallback`.
    CATCH_ALL_EXPORTS = ["ALL", "fallback"]

    EXPORT_FUNCTION_RES = (FILE_ROUTE_METHODS + CATCH_ALL_EXPORTS).map { |m| {m, /export\s+(?:async\s+)?function\s+#{m}\b/} }.to_h
    EXPORT_CONST_RES    = (FILE_ROUTE_METHODS + CATCH_ALL_EXPORTS).map { |m| {m, /export\s+(?:const|let|var)\s+#{m}\b\s*(?::[^=]+)?=/} }.to_h
    EXPORT_BRACE_RES    = (FILE_ROUTE_METHODS + CATCH_ALL_EXPORTS).map { |m| {m, /export\s+\{\s*[^}]*\b#{m}\b[^}]*\}/} }.to_h

    # Look for explicit verb exports first
    # (`export const GET = ...` / `export async function POST() {}`),
    # then fall back to the cross-method catch-all set. An exported
    # `catch_all` adds the fallback verbs that have no export of their own.
    protected def detect_api_methods(content : String, catch_all : String? = nil) : Array(String)
      explicit = explicit_api_methods(content)
      catch_all_exported = if catch_all
                             exports_handler?(content, catch_all) ||
                               (catch_all == "fallback" && exports_handler?(content, "ALL"))
                           else
                             false
                           end
      return [] of String if explicit.empty? && !catch_all_exported
      return explicit unless catch_all_exported
      explicit + (FALLBACK_API_METHODS - explicit)
    end

    # `export async function GET(...)`, `export function GET(...)`,
    # `export const GET = ...`, `export const GET: APIRoute = ...`
    # (the trailing TypeScript type annotation is optional), and
    # the `export { GET }` re-export form.
    protected def explicit_api_methods(content : String) : Array(String)
      FILE_ROUTE_METHODS.select { |m| exports_handler?(content, m) }
    end

    private def exports_handler?(content : String, name : String) : Bool
      content.matches?(EXPORT_FUNCTION_RES[name]) ||
        content.matches?(EXPORT_CONST_RES[name]) ||
        content.matches?(EXPORT_BRACE_RES[name])
    end

    # A route module's page component (SolidStart, Qwik City). Line-anchored
    # without consuming earlier lines, so `line_for_match` lands on it.
    DEFAULT_EXPORT_RE = /^[ \t]*export\s+default\b/m

    # Nitro's environment suffix on a route file (`debug.get.dev.ts`): the
    # route is only registered in that environment and the suffix is no URL.
    NITRO_ENV_SUFFIX_RE = /\.(?:dev|prod|prerender)\z/

    # Expanded directory of every config file named in `basenames` → the
    # literal base path `re` captures as group 2 ("" without one, so a nested
    # app does not inherit its parent's).
    protected def config_base_paths(basenames : Array(String), re : Regex) : Hash(String, String)
      bases = {} of String => String
      basenames.each do |basename|
        get_files_by_basename(basename).each do |file|
          content = Noir::JSRouteExtractor.strip_js_comments(read_file_content(file))
          dir = File.dirname(Noir::PathScope.expand(file))
          bases[dir] = content.match(re).try(&.[2].rstrip('/')) || bases[dir]? || ""
        rescue IO::Error
          next
        end
      end
      bases
    end

    # The base of the closest config directory above `path`, prepended to
    # `url`; the root route of a based app is the bare base.
    protected def with_config_base(url : String, path : String, bases : Hash(String, String)) : String
      return url if bases.empty?
      dir = File.dirname(Noir::PathScope.expand(path))
      loop do
        if base = bases[dir]?
          return url if base.empty?
          return url == "/" ? base : base + url
        end
        parent = File.dirname(dir)
        return url if parent == dir
        dir = parent
      end
    end

    # Line of the module's `export default`, or 1 without one.
    protected def default_export_line(content : String) : Int32
      content.match(DEFAULT_EXPORT_RE).try { |m| line_for_match(content, m) } || 1
    end

    # Route-directory segments → URL for the `src/routes/` conventions
    # (SvelteKit, SolidStart, Qwik City): `(group)` segments are hidden and
    # every param group normalizes to `{name}`, in place, so static text
    # around it survives (`foo-[id]`, `@[user]`):
    #   [id]  [id=int]  [...rest]  [[opt]]  [[opt=int]]  [[...rest]]
    FILE_ROUTE_PARAM_RE = /\[+(?:\.{3})?(\w+)(?:=\w+)?\]+/

    # Path below `src/routes/`, or nil outside it. Scan-base-relative, never
    # absolute: `String#index` takes the FIRST occurrence, so a same-named
    # directory above the scan base won outright and the derived URL changed
    # with the checkout path.
    protected def src_routes_relative(path : String) : String?
      scoped = base_relative_path(path)
      idx = scoped.index("/src/routes/") || return
      return if in_test_tree?(scoped[0...idx])
      scoped[(idx + "/src/routes/".size)..]
    end

    TEST_PROJECT = Noir::FileRole::Convention.new(:test, path: /\/(?:tests?|__tests__|e2e|e2e-tests|fixtures?)(?:\/|\z)/)

    # Whether a project location (the scan-base-relative path ABOVE a
    # framework's route root) sits in a test, e2e or fixture tree. A
    # framework's own repo keeps hundreds of sample apps there, each with
    # its own manifest, none of which serves traffic. Never test the route
    # part itself: `src/routes/test/` and `api/e2e/` are real URLs.
    protected def in_test_tree?(prefix : String) : Bool
      Noir::FileRole.classify(prefix, TEST_PROJECT).test?
    end

    protected def file_route_url(segments : Array(String)) : String
      mapped = segments.compact_map do |seg|
        next if seg.empty? || (seg.starts_with?('(') && seg.ends_with?(')'))
        seg.gsub(FILE_ROUTE_PARAM_RE) { "{#{$1}}" }
      end
      "/" + mapped.join('/')
    end

    protected def api_method_line(content : String, path : String, verb : String) : Int32?
      if match = content.match(EXPORT_FUNCTION_RES[verb])
        return line_for_match(content, match)
      end

      if match = content.match(EXPORT_CONST_RES[verb])
        return line_for_match(content, match)
      end

      if content.includes?("export {") && content.includes?(verb)
        Noir::JSCalleeExtractor.exported_function_line(content, path, verb)
      end
    end

    protected def collect_static_paths(source_path : String, content : String, static_dirs : Array(Hash(String, String)), framework : Symbol? = nil, *, include_site : Bool = false) : Nil
      Noir::JSRouteExtractor.extract_static_paths(content, framework, include_site: include_site).each do |static_path|
        normalized = static_path.dup
        normalized["source"] = source_path if include_site
        normalized["file_path"] = resolve_static_file_path(source_path, normalized["file_path"])
        static_dirs << normalized
      end
    end

    protected def process_js_static_dirs(static_dirs : Array(Hash(String, String)), result : Array(Endpoint)) : Nil
      process_js_static_dirs(static_dirs, result) { |_dir, _url, file| PathInfo.new(file) }
    end

    protected def process_js_static_dirs(static_dirs : Array(Hash(String, String)), result : Array(Endpoint), & : Hash(String, String), String, String -> PathInfo) : Nil
      # Reuse CodeLocator's once-built expanded file map instead of
      # re-running File.expand_path + File.directory? across every
      # static dir (and across every concurrent JS analyzer).
      files = all_files_expanded
      # GET urls already emitted (routes and earlier static files). A Set
      # instead of `result.any?` per file, which went quadratic on large
      # asset trees.
      seen_get = result.compact_map { |e| e.url if e.method == "GET" }.to_set
      seen_dirs = Set(Tuple(String, String)).new

      static_dirs.each do |dir|
        next unless seen_dirs.add?({dir["static_path"], dir["file_path"]})

        root = Noir::PathScope.normalize_root(dir["file_path"])
        static_path = dir["static_path"]
        static_path = static_path[0..-2] if static_path.ends_with?("/") && static_path != "/"

        files.each do |file_path, expanded_file_path|
          next unless Noir::PathScope.under_normalized_root?(expanded_file_path, root)

          relative_path = expanded_file_path[root.size..]?.try(&.lchop('/')) || ""
          next if relative_path.empty?

          url = if static_path == "/" || static_path.empty?
                  "/#{relative_path}"
                else
                  "#{static_path}/#{relative_path}"
                end
          url = url.squeeze('/')

          next unless seen_get.add?(url)
          result << Endpoint.new(url, "GET", Details.new(yield dir, url, file_path))
        end
      end
    end

    # True when this file has already contributed `method url` to `result`.
    #
    # The auxiliary passes each analyzer runs after the shared extractor
    # (Fastify's `route({…})` config objects, Hono's `app.on(…)`, the
    # regex fallbacks) re-read routes the extractor may have emitted for the
    # same file, so they need a "did I already record this?" guard. Written
    # as a bare `result.any? { |e| e.url == url && e.method == method }` that
    # guard reaches across the *whole run*: `result` accumulates every file's
    # endpoints, so a route was dropped because a different file happened to
    # declare the same address first. Two services in one repo both serving
    # `GET /items/:id` reported a single endpoint carrying one of the two
    # source locations, and which one survived depended on the order the
    # worker pool handed the files over — the same scan named a different
    # file between runs.
    #
    # Matching the file as well keeps the intra-file de-duplication the
    # guard exists for and lets a genuine second declaration through, where
    # the optimizer merges the two into one endpoint with both code paths.
    # Index only endpoints appended since the previous lookup; rescanning
    # the growing result for every fallback route made large files quadratic.
    protected def route_recorded_for_file?(result : Array(Endpoint), path : String, url : String, method : String) : Bool
      result_id = result.object_id
      if @route_recorded_result_id != result_id || result.size < @route_recorded_indexed_count
        @route_recorded_result_id = result_id
        @route_recorded_indexed_count = 0
        @route_recorded_keys.clear
      end

      while @route_recorded_indexed_count < result.size
        endpoint = result[@route_recorded_indexed_count]
        endpoint.details.code_paths.each do |code_path|
          @route_recorded_keys << {code_path.path, endpoint.url, endpoint.method}
        end
        @route_recorded_indexed_count += 1
      end

      @route_recorded_keys.includes?({path, url, method})
    end

    # Request inputs an h3 event handler (Nuxt server routes, Nitro) reads
    # off `event`: `getQuery`, `readBody`, `readFormData`, `getHeader(s)`,
    # `event.headers`, `getCookie`, `parseCookies`, `getRequestURL` and
    # `getRouterParam`. Pass comment-stripped source.
    protected def h3_event_params(sanitized : String) : Array(Param)
      params = [] of Param
      # Extract query parameters from getQuery or useQuery
      # Pattern 1: Direct access - getQuery(event).param. The arguments are
      # matched paren-balanced, so a validator argument's own `.min(1)` is
      # not read as a field of the result.
      sanitized.scan(/(?:getQuery|useQuery|getValidatedQuery)\s*(?:<[^()]*?>\s*)?\(\s*event(?=\s*[,)])(?<args>(?:[^()]++|\((?&args)\))*)\)\.(?<name>\w+)/) do |m|
        params << Param.new(m["name"], "", "query")
      end
      sanitized.scan(/(?:getQuery|useQuery|getValidatedQuery)\s*(?:<[^()]*?>\s*)?\(\s*event(?=\s*[,)])(?<args>(?:[^()]++|\((?&args)\))*)\)\s*\[\s*['"](?<name>[^'"]+)['"]\s*\]/) do |m|
        params << Param.new(m["name"], "", "query")
      end
      sanitized.scan(/(?:const|let|var)\s*\{\s*([^}]+?)\s*\}\s*=\s*(?:await\s+)?(?:getQuery|useQuery|getValidatedQuery)\s*(?:<[^()]*?>\s*)?\(\s*event(?:\s*,[\s\S]*?)?\s*\)/) do |m|
        extract_destructure_params(m[1]).each do |param_name|
          params << Param.new(param_name, "", "query")
        end
      end

      # Pattern 2: Variable assignment - const query = getQuery(event); query.param
      sanitized.scan(/(?:const|let|var)\s+(\w+)\s*=\s*(?:await\s+)?(?:getQuery|useQuery|getValidatedQuery)\s*(?:<[^()]*?>\s*)?\(\s*event(?:\s*,[\s\S]*?)?\s*\)/) do |var_match|
        query_var = var_match[1]
        # Not after a dot: `db.query.users` is no read of a `query` local.
        sanitized.scan(cached_regex("h3:query_dot:#{query_var}") { /(?<![\w$.])#{Regex.escape(query_var)}\.(\w+)/ }) do |m|
          param_name = m[1]
          # Skip common non-parameter properties like 'toString', 'valueOf', etc.
          next if ["toString", "valueOf", "constructor"].includes?(param_name)
          params << Param.new(param_name, "", "query")
        end
        sanitized.scan(cached_regex("h3:query_bracket:#{query_var}") { /(?<![\w$.])#{Regex.escape(query_var)}\s*\[\s*['"]([^'"]+)['"]\s*\]/ }) do |m|
          params << Param.new(m[1], "", "query")
        end
      end
      sanitized.scan(/getRequestURL\s*\(\s*event\s*\)\s*\.\s*searchParams\s*\.\s*(?:get|getAll|has)\s*\(\s*['"]([^'"]+)['"]/) do |m|
        params << Param.new(m[1], "", "query")
      end

      # Extract body parameters from readBody
      if sanitized.includes?("readBody") || sanitized.includes?("readValidatedBody")
        # Try to extract body field access patterns
        sanitized.scan(/(?:const|let|var)\s*\{\s*([^}]+?)\s*\}\s*=\s*(?:await\s+)?(?:readBody|readValidatedBody)\s*(?:<[^()]*?>\s*)?\(\s*event(?:\s*,[\s\S]*?)?\s*\)/) do |m|
          extract_destructure_params(m[1]).each do |param_name|
            params << Param.new(param_name, "", "body")
          end
        end
        # Only locals bound to the body: a `data` from a database call is not one.
        body_vars = [] of String
        sanitized.scan(/(?:const|let|var)\s+(\w+)\s*=\s*(?:await\s+)?(?:readBody|readValidatedBody)\s*(?:<[^()]*?>\s*)?\(\s*event(?:\s*,[\s\S]*?)?\s*\)/) do |m|
          body_vars << m[1] unless body_vars.includes?(m[1])
        end
        body_vars.each do |body_var|
          sanitized.scan(cached_regex("h3:var_dot:#{body_var}") { /(?<![\w$.])#{Regex.escape(body_var)}\.(\w+)/ }) do |m|
            params << Param.new(m[1], "", "body")
          end
          sanitized.scan(cached_regex("h3:var_bracket:#{body_var}") { /(?<![\w$.])#{Regex.escape(body_var)}\s*\[\s*['"]([^'"]+)['"]\s*\]/ }) do |m|
            params << Param.new(m[1], "", "body")
          end
        end
      end

      # `const form = await readFormData(event); form.get("title")`
      sanitized.scan(/(?:const|let|var)\s+(\w+)\s*=\s*(?:await\s+)?readFormData\s*\(\s*event\s*\)/) do |m|
        sanitized.scan(cached_regex("h3:form_get:#{m[1]}") { /(?<![\w$.])#{Regex.escape(m[1])}\.(?:get|getAll|has)\s*\(\s*['"]([^'"]+)['"]/ }) do |mm|
          params << Param.new(mm[1], "", "form")
        end
      end

      # Extract header parameters from getHeader or getHeaders
      sanitized.scan(/(?:getHeader|getRequestHeader)\s*\(\s*event\s*,\s*['"]([^'"]+)['"]/) do |m|
        params << Param.new(m[1], "", "header")
      end
      sanitized.scan(/\bevent\.headers\.(?:get|has)\s*\(\s*['"]([^'"]+)['"]/) do |m|
        params << Param.new(m[1], "", "header")
      end
      sanitized.scan(/\bevent\.node\.req\.headers(?:\s*\[\s*['"]([^'"]+)['"]\s*\]|\.(\w+))/) do |m|
        params << Param.new(m[1]? || m[2], "", "header")
      end
      sanitized.scan(/(?:getHeaders|getRequestHeaders)\s*\(\s*event\s*\)\.(\w+)/) do |m|
        params << Param.new(m[1], "", "header")
      end
      sanitized.scan(/(?:const|let|var)\s+(\w+)\s*=\s*(?:getHeaders|getRequestHeaders)\s*\(\s*event\s*\)/) do |m|
        headers_var = m[1]
        sanitized.scan(cached_regex("h3:var_dot:#{headers_var}") { /(?<![\w$.])#{Regex.escape(headers_var)}\.(\w+)/ }) do |mm|
          params << Param.new(mm[1], "", "header")
        end
        sanitized.scan(cached_regex("h3:var_bracket:#{headers_var}") { /(?<![\w$.])#{Regex.escape(headers_var)}\s*\[\s*['"]([^'"]+)['"]\s*\]/ }) do |mm|
          params << Param.new(mm[1], "", "header")
        end
      end

      # Extract cookie parameters from getCookie
      sanitized.scan(/getCookie\s*\(\s*event\s*,\s*['"]([^'"]+)['"]/) do |m|
        params << Param.new(m[1], "", "cookie")
      end
      sanitized.scan(/parseCookies\s*\(\s*event\s*\)\.(\w+)/) do |m|
        params << Param.new(m[1], "", "cookie")
      end
      sanitized.scan(/(?:const|let|var)\s+(\w+)\s*=\s*parseCookies\s*\(\s*event\s*\)/) do |m|
        cookies_var = m[1]
        sanitized.scan(cached_regex("h3:var_dot:#{cookies_var}") { /(?<![\w$.])#{Regex.escape(cookies_var)}\.(\w+)/ }) do |mm|
          params << Param.new(mm[1], "", "cookie")
        end
        sanitized.scan(cached_regex("h3:var_bracket:#{cookies_var}") { /(?<![\w$.])#{Regex.escape(cookies_var)}\s*\[\s*['"]([^'"]+)['"]\s*\]/ }) do |mm|
          params << Param.new(mm[1], "", "cookie")
        end
      end
      sanitized.scan(/getRouterParam\s*\(\s*event\s*,\s*['"]([^'"]+)['"]/) do |m|
        params << Param.new(m[1], "", "path")
      end
      params
    end

    protected def extract_destructure_params(destructure : String) : Array(String)
      return [] of String if destructure.includes?("{") || destructure.includes?("(") ||
                             destructure.includes?("<")

      destructure.split(",").map do |part|
        clean = part.split("=").first.strip
        clean = clean.lchop("...").strip
        clean = clean.split(":").first.strip if clean.includes?(":")
        clean = clean[1..-2] if clean.size >= 2 &&
                                ((clean.starts_with?("'") && clean.ends_with?("'")) ||
                                (clean.starts_with?("\"") && clean.ends_with?("\"")))
        clean
      end.select(&.match(/^[A-Za-z_$][\w$-]*$/))
    end

    protected def discover_js_project_roots(package_markers : Array(String), config_basenames : Array(String)) : Array(String)
      roots = [] of String

      # Config and package manifests already have a CodeLocator basename
      # index. Walking the whole repository just to compare two basenames
      # made framework ownership checks scale with every unrelated asset and
      # language file in a monorepo.
      config_basenames.each do |basename|
        get_files_by_basename(basename).each do |file|
          add_project_root(roots, File.dirname(file))
        end
      end

      get_files_by_basename("package.json").each do |file|
        begin
          content = read_file_content(file)
        rescue IO::Error
          next
        end
        add_project_root(roots, File.dirname(file)) if package_markers.any? { |marker| content.includes?(marker) }
      end

      roots
    end

    # Expanded directory of every package.json → whether it names one of
    # `package_markers`. Pair with `owned_by_js_package?` where frameworks
    # share one layout (`src/routes/`): unlike `path_under_project_roots?`,
    # a hoisted root package.json does not claim the apps nested below it.
    protected def js_package_owners(package_markers : Array(String)) : Hash(String, Bool)
      owners = {} of String => Bool
      get_files_by_basename("package.json").each do |file|
        content = begin
          read_file_content(file)
        rescue IO::Error
          next
        end
        owners[File.dirname(Noir::PathScope.expand(file))] = package_markers.any? { |marker| content.includes?(marker) }
      end
      owners
    end

    # Whether the closest package.json above `path` names the framework.
    # A test file by name (`*.test.ts`, `*.spec.js`, `*-test.js`) or under a
    # dedicated test tree (`__tests__/`, `e2e/`, ...). Unlike
    # `JSRouteExtractor.test_stub_only?`, imports are not consulted, so a
    # service that calls axios is not taken for a test.
    #
    # Why this is not `JSRouteExtractor.test_file?`: callers (convex,
    # moleculer) gate on the path before they read the file, and `test_file?`
    # needs the content to tell a `foo_test.ts` suite from a production
    # `ab_test.service.js`. They share the content-free half; the hyphen
    # names stay unconditional here, and the underscore forms are not
    # judged at all without content.
    HYPHENATED_TEST = Noir::FileRole::Convention.new(:test, name: Noir::JSRouteExtractor::HYPHEN_TEST_FILENAME_MARKER)

    protected def js_test_file?(path : String) : Bool
      file_role(path, Noir::JSRouteExtractor::NAMED_TEST, HYPHENATED_TEST).test?
    end

    protected def owned_by_js_package?(path : String, owners : Hash(String, Bool)) : Bool
      js_package_dir(path, owners).try { |dir| owners[dir] } || false
    end

    # Directory of the closest package.json above `path` (a key of `owners`).
    protected def js_package_dir(path : String, owners : Hash(String, Bool)) : String?
      dir = File.dirname(Noir::PathScope.expand(path))
      loop do
        return dir if owners.has_key?(dir)
        parent = File.dirname(dir)
        return if parent == dir
        dir = parent
      end
    end

    protected def path_under_project_roots?(path : String, roots : Array(String)) : Bool
      return true if roots.empty?

      expanded = Noir::PathScope.expand(path)
      roots.any? do |root|
        Noir::PathScope.under_normalized_root?(expanded, root)
      end
    end

    protected def handler_callees(handler_source : String, handler_start : Int32, content : String, path : String) : Array(Noir::JSCalleeExtractor::Entry)
      if arrow_idx = handler_source.index("=>")
        body_start = skip_whitespace(content, handler_start + arrow_idx + 2)
        return [] of Noir::JSCalleeExtractor::Entry if body_start >= content.size

        if content[body_start]? == '{'
          return block_handler_callees(content, path, body_start)
        end

        body = content[body_start...(handler_start + handler_source.size)].strip
        return [] of Noir::JSCalleeExtractor::Entry if body.empty?

        return Noir::JSCalleeExtractor.callees_for_function_body(body, path, line_number_for_index(content, body_start))
      end

      function_idx = handler_source.index(/\bfunction\b/)
      return [] of Noir::JSCalleeExtractor::Entry unless function_idx

      open_brace = content.index("{", handler_start + function_idx)
      return [] of Noir::JSCalleeExtractor::Entry unless open_brace

      block_handler_callees(content, path, open_brace)
    end

    protected def block_handler_callees(content : String, path : String, open_brace : Int32) : Array(Noir::JSCalleeExtractor::Entry)
      close_brace = Noir::JSRouteExtractor.find_matching_brace(content, open_brace)
      return [] of Noir::JSCalleeExtractor::Entry unless close_brace

      body = content[(open_brace + 1)...close_brace]
      Noir::JSCalleeExtractor.callees_for_function_body(body, path, line_number_for_index(content, open_brace))
    end

    protected def split_top_level_args(content : String, start_pos : Int32, end_pos : Int32) : Array(Tuple(String, Int32))
      Noir::TopLevelSplit.split_spans(content, ',', Noir::TopLevelSplit::Rules::JS_POSITIONAL_ARGS, start_pos, end_pos)
    end

    protected def skip_whitespace(content : String, pos : Int32) : Int32
      i = pos
      while i < content.size && content[i].whitespace?
        i += 1
      end
      i
    end

    # Same walk without `content[i]`, which is O(i) on a non-ASCII string.
    protected def skip_whitespace(offsets : Noir::CharOffsets, pos : Int32) : Int32
      i = pos
      while (char = offsets.char_at(i)) && char.whitespace?
        i += 1
      end
      i
    end

    # Resolve every router variable's mount prefix(es) from the edge list.
    # A variable that is never mounted into another (a root aggregator like
    # the exported `router`) carries the empty prefix; children inherit the
    # parent's prefix joined with the edge's own prefix. Propagation is
    # cycle-safe (see `JSRouteExtractor.propagate_mount_prefixes`).
    protected def resolve_mount_edge_prefixes(edges : Array(Tuple(String, String, String))) : Hash(String, Array(String))
      children = edges.map { |_, _, child| child }.to_set
      prefixes = Hash(String, Array(String)).new

      # Seed roots (never a mount target) with the empty prefix. Only
      # resolved parents propagate: defaulting an unresolved parent to ""
      # would leak a wrong prefix (`/sub` instead of `/api/sub`).
      edges.each do |parent, _, _|
        prefixes[parent] = [""] unless children.includes?(parent)
      end

      if Noir::JSRouteExtractor.propagate_mount_prefixes(edges, prefixes)
        logger.debug "Mount prefixes capped at #{Noir::JSRouteExtractor::MAX_MOUNT_PREFIXES} per router"
      end
      prefixes
    end

    # Byte-indexed mask of every position inside a '...' / "..." / `...`
    # literal, so regex hits inside strings can be skipped.
    protected def string_literal_mask(content : String) : Array(Bool)
      mask = Array(Bool).new(content.bytesize, false)
      i = 0

      while i < content.bytesize
        byte = content.byte_at(i)
        if byte == '\''.ord || byte == '"'.ord || byte == '`'.ord
          quote = byte
          mask[i] = true
          i += 1

          while i < content.bytesize
            current = content.byte_at(i)
            mask[i] = true

            if current == '\\'.ord && i + 1 < content.bytesize
              i += 1
              mask[i] = true
            elsif current == quote
              i += 1
              break
            end

            i += 1
          end
        else
          i += 1
        end
      end

      mask
    end

    protected def literal_position?(literal_mask : Array(Bool), pos : Int32?) : Bool
      return false unless pos
      pos < literal_mask.size && literal_mask[pos]
    end

    private def resolve_static_file_path(source_path : String, raw_path : String) : String
      normalized = raw_path.strip.gsub("\\", "/")
      return Noir::PathScope.expand(normalized) if normalized.starts_with?("/")

      source_dir = File.dirname(Noir::PathScope.expand(source_path))
      candidates = [] of String
      candidates << File.expand_path(normalized, source_dir)

      if project_root = nearest_js_project_root(source_dir)
        candidates << File.expand_path(normalized, project_root)
      end

      @base_paths.each do |base|
        candidates << File.expand_path(normalized, base)
      end

      candidates.uniq!
      candidates.find { |candidate| Dir.exists?(candidate) || File.exists?(candidate) } || candidates.first
    end

    private def nearest_js_project_root(start_dir : String) : String?
      dir = Noir::PathScope.expand(start_dir)
      bases = @base_paths.map do |base|
        expanded_base = Noir::PathScope.expand(base)
        expanded_base == "/" ? expanded_base : expanded_base.rstrip('/')
      end

      loop do
        return dir if JS_PROJECT_ROOT_MARKERS.any? { |marker| File.exists?(File.join(dir, marker)) }
        break if bases.includes?(dir)

        parent = File.dirname(dir)
        break if parent == dir
        dir = parent
      end

      nil
    end

    private def add_project_root(roots : Array(String), root : String) : Nil
      expanded = Noir::PathScope.expand(root)
      expanded = expanded.rstrip('/') unless expanded == "/"
      roots << expanded unless roots.includes?(expanded)
    end
  end
end
