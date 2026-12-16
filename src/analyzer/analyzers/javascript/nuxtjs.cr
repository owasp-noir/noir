require "../../engines/javascript_engine"
require "../../../miniparsers/js_route_extractor"

module Analyzer::Javascript
  class Nuxtjs < JavascriptEngine
    analyzer_for "js_nuxtjs"

    EXTENSIONS = [".js", ".ts", ".mjs", ".mts"]

    NUXT_CONFIG_RE        = /\Anuxt\.config\.(?:js|ts|mjs|mts)\z/
    NUXT_CONFIG_BASENAMES = ["nuxt.config.js", "nuxt.config.ts", "nuxt.config.mjs", "nuxt.config.mts"]

    private record RouteLocation, app_root : String, relative_path : String, api : Bool

    def analyze
      # Route candidates paired with the Nuxt app root they came from. A
      # monorepo can hold several Nuxt apps under one scan base, and each
      # app's `server/` tree is its own routing table: `apps/admin/…/auth.ts`
      # and `apps/site/…/auth.ts` are two handlers, not one file seen twice.
      # Collecting first and folding afterwards (see `fold_route_candidates`)
      # keeps the outcome independent of which fiber finished first.
      candidates = [] of Tuple(String, Endpoint)
      mutex = Mutex.new
      include_callee = callees_needed?
      project_roots = discover_js_project_roots(["\"nuxt\""], NUXT_CONFIG_BASENAMES)

      parallel_file_scan(EXTENSIONS) do |path|
        # `nuxt.config.*` declares forwards (`routeRules` proxy, the Nuxt 2
        # `@nuxtjs/proxy` module, `serverMiddleware`) that the app serves.
        if File.basename(path).matches?(NUXT_CONFIG_RE)
          analyze_nuxt_config(path, candidates, mutex) unless base_relative_path(path).matches?(%r{/tests?/fixtures/|/__tests__/|/__mocks__/})
          next
        end
        # Focus on server/api and server/routes directories for Nuxt 3
        next unless path.includes?("/server/api/") || path.includes?("/server/routes/")
        # Scan-base-relative, never absolute: a `test/` or `__tests__/`
        # directory ABOVE the scan base is not this project's test tree.
        relative = base_relative_path(path)
        # Skip `*.test.ts` / `*.spec.ts` siblings — they don't
        # define Nuxt event handlers, just exercise neighbors.
        next if relative.includes?(".test.") || relative.includes?(".spec.")
        # Skip mini-Nuxt fixtures used to test the framework itself.
        # nuxt/nuxt parks 18 phantom endpoints under
        # `test/fixtures/<scenario>/server/api/` — each fixture is a
        # full Nuxt project the test suite spins up, but none of the
        # routes serve real traffic.
        next if relative.includes?("/test/fixtures/") || relative.includes?("/tests/fixtures/")
        next if relative.includes?("/__tests__/") || relative.includes?("/__mocks__/")
        location = nuxt_route_location(path, project_roots)
        next if !project_roots.empty? && location.nil? && path_under_project_roots?(path, project_roots)
        analyze_nuxt_file(path, location, candidates, mutex, include_callee)
      end

      fold_route_candidates(candidates)
    end

    # The first server route directory below the closest Nuxt project root.
    # A parent directory named `server/api` is part of the checkout path, not
    # this app's URL. With no project marker, the old scan-relative reader
    # remains available below.
    private def nuxt_route_location(path : String, roots : Array(String)) : RouteLocation?
      return if roots.empty?
      expanded = Noir::PathScope.expand(path)
      root = nil.as(String?)
      roots.each do |candidate|
        next unless Noir::PathScope.under_normalized_root?(expanded, candidate)
        root = candidate if candidate.size > (root.try(&.size) || -1)
      end
      return unless root

      api_idx = expanded.index("/server/api/", root.size)
      routes_idx = expanded.index("/server/routes/", root.size)
      return unless api_idx || routes_idx
      api = !api_idx.nil? && (routes_idx.nil? || api_idx < routes_idx)
      marker = api ? "/server/api/" : "/server/routes/"
      idx = (api ? api_idx : routes_idx) || return
      app_root = Noir::PathScope.base_relative(root, Noir::PathScope.expand(configured_base_for(path)))
      app_root = "" if app_root == "/" || app_root == "."
      RouteLocation.new(app_root, expanded[(idx + marker.size)..], api)
    end

    # Served prefixes a Nuxt config declares: Nitro `routeRules` entries that
    # `proxy`, Nuxt 2 `@nuxtjs/proxy` contexts, and `serverMiddleware` paths.
    # Redirect-only rules and a middleware given as a bare module path (no
    # `path`) name no route of their own, so they are left out.
    private def analyze_nuxt_config(path : String, candidates : Array(Tuple(String, Endpoint)), mutex : Mutex)
      content = Noir::JSRouteExtractor.strip_js_comments(read_file_content(path))
      found = [] of Tuple(String, Int32) # url, character offset

      content.scan(/\brouteRules\s*:\s*\{/) do |m|
        open = m.end(0) - 1
        next unless close = Noir::JSLiteralScanner.find_matching_brace(content, open)
        body = content[(open + 1)...close]
        body.scan(/(['"`])(\/[^'"`]*)\1\s*:\s*\{/) do |entry|
          rule_open = entry.end(0) - 1
          next unless rule_close = Noir::JSLiteralScanner.find_matching_brace(body, rule_open)
          found << {entry[2], open + 1 + rule_open} if body[rule_open..rule_close].matches?(/\bproxy\s*:/)
        end
      end

      if content.includes?("@nuxtjs/proxy")
        config_entries(content, /\bproxy\s*:\s*([\[{])/, top_level: true) do |body, array, offset|
          contexts = [] of String
          if array
            body.scan(/\[\s*(['"`])(\/[^'"`]*)\1/) { |e| contexts << e[2] }
          else
            body.scan(/(['"`])(\/[^'"`]*)\1\s*:/) { |e| contexts << e[2] }
          end
          contexts.each do |context|
            url = context.includes?('*') ? context : "#{context.rstrip('/')}/**"
            found << {url, offset}
          end
        end
      end

      config_entries(content, /\bserverMiddleware\s*:\s*([\[{])/) do |body, array, offset|
        if array
          body.scan(/\bpath\s*:\s*(['"`])(\/[^'"`]*)\1/) { |e| found << {e[2], offset} }
        else
          body.scan(/(['"`])(\/[^'"`]*)\1\s*:/) { |e| found << {e[2], offset} }
        end
      end

      scoped = base_relative_path(path)
      app_root = File.dirname(scoped)
      app_root = "" if app_root == "/" || app_root == "."
      found.uniq!(&.[0])
      found.each do |url, offset|
        endpoint = Endpoint.new(url, "ANY")
        endpoint.details = Details.new(PathInfo.new(path, content[0...offset].count('\n') + 1))
        mutex.synchronize { candidates << {app_root, endpoint} }
      end
    rescue e : Exception
      logger.debug "Error reading file #{path}: #{e.message}"
    end

    # Yields the body of each `[...]` / `{...}` value the pattern opens, whether
    # it is an array, and where it starts.
    # `top_level` keeps only keys of the config object itself, so a dev-server
    # `vite: { server: { proxy: ... } }` map is not read as a served forward.
    private def config_entries(content : String, pattern : Regex, top_level : Bool = false, & : String, Bool, Int32 -> Nil)
      content.scan(pattern) do |m|
        next if top_level && content[0...m.begin(0)].count('{') - content[0...m.begin(0)].count('}') > 1
        open = m.end(0) - 1
        array = m[1] == "["
        close = array ? Noir::JSLiteralScanner.find_matching_bracket(content, open) : Noir::JSLiteralScanner.find_matching_brace(content, open)
        next unless close
        yield content[(open + 1)...close], array, open
      end
    end

    private def analyze_nuxt_file(path : String, location : RouteLocation?, candidates : Array(Tuple(String, Endpoint)), mutex : Mutex, include_callee : Bool)
      # Extract endpoint from file path
      # server/api/hello.ts -> /api/hello
      # server/api/users/[id].ts -> /api/users/:id
      # server/api/users.get.ts -> /api/users (GET only)
      # server/routes/custom.ts -> /custom

      if location
        app_root = location.app_root
        relative_path = location.relative_path
        is_api_route = location.api
      else
        # For a project with no Nuxt marker, retain the scan-base-relative
        # path fallback instead of dropping its server route outright.
        scoped = base_relative_path(path)
        base_path_idx = scoped.index("/server/api/")
        is_api_route = true
        if base_path_idx.nil?
          base_path_idx = scoped.index("/server/routes/")
          is_api_route = false
        end
        return if base_path_idx.nil?
        app_root = scoped[0...base_path_idx]
        marker = is_api_route ? "/server/api/" : "/server/routes/"
        relative_path = scoped[(base_path_idx + marker.size)..]
      end

      # The app root keys deduplication only; it is never a URL prefix.

      # Remove file extension
      relative_path = strip_extension(relative_path, EXTENSIONS).sub(NITRO_ENV_SUFFIX_RE, "")

      # Check for HTTP method-specific files (e.g., users.get.ts)
      http_methods = ["get", "post", "put", "delete", "patch", "head", "options"]
      specific_method = nil

      http_methods.each do |method|
        if relative_path.ends_with?(".#{method}")
          specific_method = method.upcase
          relative_path = relative_path[0..-(method.size + 2)]
          break
        end
      end

      # Convert Nuxt dynamic route segments:
      #   [id] -> :id, [...slug] / [[...slug]] -> :slug
      relative_path = convert_nuxt_segments(relative_path)

      # Build the URL
      url = if is_api_route
              "/api/#{relative_path}"
            else
              "/#{relative_path}"
            end

      # Clean up double slashes
      url = url.gsub("//", "/")

      # Handle index routes
      url = url.gsub(/\/index$/, "")
      url = "/" if url.empty?

      # Determine HTTP methods. With a method-suffixed file name
      # (`users.get.ts`) Nuxt only handles that verb. Without one
      # the file's `defineEventHandler` runs for any incoming
      # method, so emit a single `ANY` endpoint instead of seven
      # near-duplicate rows — matching how Echo/Mux/etc. surface
      # method-agnostic registrations.
      methods = specific_method ? [specific_method] : ["ANY"]

      # Read file content to extract parameters
      begin
        content = read_file_content(path)
        sanitized = Noir::JSRouteExtractor.strip_js_comments(content)
        h3_params = h3_event_params(sanitized)
        callees = include_callee ? Noir::JSCalleeExtractor.callees_for_default_event_handler(content, path) : [] of Noir::JSCalleeExtractor::Entry
        line = default_export_line(sanitized)

        methods.each do |method|
          endpoint = Endpoint.new(url, method)
          details = Details.new(PathInfo.new(path, line))
          endpoint.details = details

          Noir::URLPath.add_params(endpoint, url, Noir::URLPath::COLON_WORD)

          h3_params.each { |param| endpoint.push_param(param) }

          attach_js_callees(endpoint, callees) if include_callee

          mutex.synchronize { candidates << {app_root, endpoint} }
        end
      rescue e : Exception
        logger.debug "Error reading file #{path}: #{e.message}"
      end
    end

    # Merge candidates by app root, URL, and method after sorting them. This keeps
    # parameter and source order independent of worker completion order.
    private def fold_route_candidates(candidates : Array(Tuple(String, Endpoint))) : Array(Endpoint)
      ordered = candidates.sort_by do |candidate|
        app_root, endpoint = candidate
        code_path = endpoint.details.code_paths.first?
        {app_root, endpoint.url, endpoint.method, code_path.try(&.path) || "", code_path.try(&.line) || -1}
      end

      result = [] of Endpoint
      seen = {} of Tuple(String, String, String) => Int32

      ordered.each do |candidate|
        app_root, endpoint = candidate
        key = {app_root, endpoint.url, endpoint.method}

        if existing_idx = seen[key]?
          # `Endpoint` is a struct, so `result[existing_idx]` hands back a copy.
          # `push_param` / `push_callee` / `add_path` mutate arrays, which are
          # references and would survive on their own, but write the copy back
          # so any future scalar merge here lands too.
          merged = result[existing_idx]
          endpoint.params.each { |param| merged.push_param(param) }
          endpoint.callees.each { |callee| merged.push_callee(callee) }
          # `Details#add_path` does not dedup, unlike its neighbours.
          endpoint.details.code_paths.each do |code_path|
            merged.details.add_path(code_path) unless merged.details.code_paths.any? { |existing| existing == code_path }
          end
          result[existing_idx] = merged
        else
          seen[key] = result.size
          result << endpoint
        end
      end

      result
    end

    # An unnamed catch-all (`[...].ts`) is h3's `_` param.
    private def convert_nuxt_segments(path : String) : String
      path.split("/").map do |segment|
        if m = segment.match(/^\[{1,2}\.\.\.(\w*)\]{1,2}$/)
          ":#{m[1].presence || "_"}"
        elsif m = segment.match(/^\[(\w+)\]$/)
          ":#{m[1]}"
        else
          segment
        end
      end.join("/")
    end
  end
end
