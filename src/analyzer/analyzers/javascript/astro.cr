require "../../engines/javascript_engine"

module Analyzer::Javascript
  # Astro is a filesystem-routed framework. Routes live under
  # `src/pages/` and the URL is derived from the file path:
  #
  #   src/pages/index.astro                → GET /
  #   src/pages/about.astro                → GET /about
  #   src/pages/users/index.astro          → GET /users
  #   src/pages/users/[id].astro           → GET /users/{id}
  #   src/pages/[...slug].astro            → GET /{slug}     (catch-all)
  #   src/pages/api/users.ts               → exports drive verbs
  #   src/pages/rss.xml.js                 → GET /rss.xml (endpoint)
  #   src/pages/posts/[id].json.ts         → /posts/{id}.json
  #
  # Page files (`.astro`, `.md`, `.mdx`, `.html`) are HTML pages —
  # always GET. Every script file under `src/pages/` (`.ts`, `.js`,
  # `.mjs`, `.tsx`, `.jsx`) is an endpoint, `api/` or not, exporting
  # named verb handlers
  # (`export async function GET(...)`, `export const POST = ...`).
  # When no explicit verb export is found we fall back to the
  # standard handler set (GET / POST / PUT / DELETE / PATCH) — same
  # heuristic the Next.js analyzer uses for catch-all handlers.
  #
  # Out of scope for this first cut:
  #   * Astro endpoints under non-conventional `src/pages/` roots
  #     (the path detection is hard-coded to `/src/pages/`).
  #   * Per-handler request-helper scanning — Astro endpoints use
  #     standard `Request` (`request.headers.get(...)`,
  #     `request.json()`, `await request.formData()`) but resolving
  #     reads accurately needs cross-call value tracking. Path
  #     placeholders still surface via the optimizer.
  class Astro < JavascriptEngine
    analyzer_for "js_astro"

    PAGE_EXTENSIONS = [".astro", ".md", ".mdx", ".html"]
    API_EXTENSIONS  = [".ts", ".js", ".mjs", ".tsx", ".jsx"]
    EXTENSIONS      = PAGE_EXTENSIONS + API_EXTENSIONS

    CONFIG_BASENAMES = ["astro.config.mjs", "astro.config.js", "astro.config.ts", "astro.config.mts", "astro.config.cjs"]

    # `base: '/docs'` in the Astro config, literal strings only.
    BASE_RE = /\bbase\s*:\s*(['"`])(\/[^'"`$]*)\1/

    @config_bases = {} of String => String

    def analyze
      result = [] of Endpoint
      mutex = Mutex.new
      @config_bases = config_base_paths(CONFIG_BASENAMES, BASE_RE)
      owners = js_package_owners(["\"astro\""])
      # `src/pages/` is also Next.js's pages router. Config files and Astro
      # packages establish project roots; source-only scans have no roots.
      project_roots = (@config_bases.keys + owners.select { |_, astro| astro }.keys).uniq

      parallel_file_scan(EXTENSIONS) do |path|
        next unless path_under_project_roots?(path, project_roots)
        # Scan-base-relative, never absolute: `String#index` takes the
        # FIRST occurrence, so a same-named directory above the scan base
        # won outright and the derived URL changed with the checkout path.
        scoped = base_relative_path(path)
        idx = scoped.index("/src/pages/")
        next if idx.nil? || in_test_tree?(scoped[0...idx])
        if owner = js_package_dir(path, owners)
          unless owners[owner]
            # A nested non-Astro package does not inherit its parent's
            # routes. A config root inside that package is direct evidence
            # of Astro even when its package.json has no Astro dependency.
            expanded = Noir::PathScope.expand(path)
            astro_root_inside_package = project_roots.any? do |root|
              Noir::PathScope.under_normalized_root?(expanded, root) &&
                Noir::PathScope.under_normalized_root?(root, owner)
            end
            next unless astro_root_inside_package
          end
        end

        relative = scoped[(idx + "/src/pages/".size)..-1]
        # Skip private files / dirs (`_` prefix) and Astro components
        # nested under non-pages directories like `src/pages/_partials`.
        next if relative.split("/").any?(&.starts_with?("_"))

        if api_route_file?(relative)
          analyze_api_route(path, relative, result, mutex)
        elsif page_file?(relative)
          analyze_page(path, relative, result, mutex)
        end
      end

      result
    end

    private def page_file?(relative : String) : Bool
      PAGE_EXTENSIONS.any? { |ext| relative.ends_with?(ext) }
    end

    private def api_route_file?(relative : String) : Bool
      API_EXTENSIONS.any? { |ext| relative.ends_with?(ext) }
    end

    private def analyze_page(path : String, relative : String, result : Array(Endpoint), mutex : Mutex)
      url = with_config_base(url_for(relative), path, @config_bases)
      endpoint = file_route_endpoint(url, "GET", path)
      mutex.synchronize { result << endpoint }
    end

    private def analyze_api_route(path : String, relative : String, result : Array(Endpoint), mutex : Mutex)
      url = with_config_base(url_for(relative), path, @config_bases)

      # Comments blanked in place (line numbers kept), so a commented-out
      # export is not a route.
      content = begin
        Noir::JSRouteExtractor.strip_js_comments(read_file_content(path))
      rescue e
        logger.debug "Error reading #{path}: #{e.message}"
        return
      end

      methods = detect_api_methods(content, "ALL")
      mutex.synchronize do
        methods.each do |verb|
          line = api_method_line(content, path, verb) || api_method_line(content, path, "ALL") || 1
          endpoint = file_route_endpoint(url, verb, path, line)
          attach_exported_callees(endpoint, content, path, verb) if callees_needed?
          result << endpoint
        end
      end
    end

    private def attach_exported_callees(endpoint : Endpoint, content : String, path : String, verb : String)
      Noir::JSCalleeExtractor.callees_for_exported_function(content, path, verb).each do |name, callee_path, line|
        endpoint.push_callee(Callee.new(name, path: callee_path, line: line))
      end
    end

    # Filesystem path → URL pattern. Strips the file extension,
    # collapses `/index` into the parent, and converts `[id]` /
    # `[...slug]` into `{id}` / `{slug}` in place, so `[id].json`
    # keeps its suffix.
    private def url_for(relative : String) : String
      stripped = strip_extension(relative, EXTENSIONS)
      segments = stripped.split("/").reject(&.empty?).map { |seg| seg.gsub(FILE_ROUTE_PARAM_RE) { "{#{$1}}" } }
      url = "/" + segments.join("/")
      url = url.sub(/\/index$/, "")
      url = "/" if url.empty?
      url
    end
  end
end
