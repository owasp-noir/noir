require "../../engines/javascript_engine"
require "../../../miniparsers/js_route_extractor"
require "../../../miniparsers/nuxt_pages"

module Analyzer::Javascript
  class Nuxtjs < JavascriptEngine
    analyzer_for "js_nuxtjs"

    EXTENSIONS = [".js", ".ts", ".mjs", ".mts"]

    NUXT_CONFIG_RE        = /\Anuxt\.config\.(?:js|ts|mjs|mts)\z/
    NUXT_CONFIG_BASENAMES = ["nuxt.config.js", "nuxt.config.ts", "nuxt.config.mjs", "nuxt.config.mts"]

    MODULE_EXTENSIONS = [".ts", ".js", ".mjs"]

    private record RouteLocation, root : String, app_root : String, relative_path : String, api : Bool

    # One project directory with its `nuxt.config` (`path`), or none.
    private record Layer, root : String, path : String?, config : Noir::NuxtPages::Config
    # A Nuxt app: its own layer first, then the layers it is built from, by
    # priority. `major` is the installed Nuxt, when package.json settles it.
    private record App, layers : Array(Layer), major : Int32?, base : String do
      def root : String
        layers[0].root
      end

      # The merged option: the first layer that sets it wins.
      def [](key : String) : Noir::NuxtPages::Setting
        layers.each do |layer|
          value = layer.config[key]
          return value unless value.nil?
        end
        nil
      end
    end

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
      apps = nuxt_apps
      # A layer serves its handlers under the base of each app built from it.
      bases = Hash(String, Array(String)).new
      apps.each { |app| app.layers.each { |layer| (bases[layer.root] ||= [] of String) << app.base } }

      parallel_file_scan(EXTENSIONS) do |path|
        # `nuxt.config.*` declares forwards (`routeRules` proxy, the Nuxt 2
        # `@nuxtjs/proxy` module, `serverMiddleware`) that the app serves.
        if File.basename(path).matches?(NUXT_CONFIG_RE)
          served_under = bases[File.dirname(Noir::PathScope.expand(path))]? || [""]
          analyze_nuxt_config(path, served_under, candidates, mutex) unless base_relative_path(path).matches?(%r{/tests?/fixtures/|/__tests__/|/__mocks__/})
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
        served_under = location.try { |found| bases[found.root]?.try(&.uniq) unless own_package?(path, found) } || [""]
        analyze_nuxt_file(path, location, served_under, candidates, mutex, include_callee)
      end

      apps.each { |app| analyze_pages(app, candidates) }
      fold_route_candidates(candidates)
    end

    # Every Nuxt app of the scan. A root another app is built from (`layers/x`,
    # `extends: ['../base']`) is one of its layers. It is an app as well only
    # when it installs Nuxt itself, outside a `layers/` directory.
    private def nuxt_apps : Array(App)
      found = {} of String => Layer
      NUXT_CONFIG_BASENAMES.each do |basename|
        get_files_by_basename(basename).each do |file|
          root = File.dirname(Noir::PathScope.expand(file))
          found[root] ||= Layer.new(root, file, Noir::NuxtPages.config(read_file_content(file), file))
        end
      end

      majors = nuxt_majors
      roots = found.keys | majors.keys
      majors.each_key do |root|
        # A package.json above other apps is a workspace or a module's own
        # manifest. Only one without them is an app with no config file.
        next if found.has_key?(root) || roots.any? { |other| other != root && Noir::PathScope.under_normalized_root?(other, root) && File.dirname(other) != File.join(root, "layers") }
        found[root] = Layer.new(root, nil, Noir::NuxtPages::Config.new)
      end

      stacks = found.keys.reject { |root| in_test_tree?(app_root_of(root)) }.map { |root| layer_stack(root, found) }
      consumed = stacks.flat_map { |layers| layers[1..].map(&.root) }.to_set
      consumed.reject! { |root| majors.has_key?(root) && File.basename(File.dirname(root)) != "layers" }
      stacks.reject { |layers| consumed.includes?(layers[0].root) }.map do |layers|
        owner = majors.keys.select { |root| Noir::PathScope.under_normalized_root?(layers[0].root, root) }.max_by?(&.size)
        app = App.new(layers, owner.try { |root| majors[root] }, "")
        base = app["app.baseURL"]
        base.is_a?(String) && base.starts_with?('/') ? app.copy_with(base: base.rstrip('/')) : app
      end
    end

    # Directory of each package.json that installs Nuxt → its major version,
    # nil for a range or tag that names none (`latest`, `workspace:*`).
    private def nuxt_majors : Hash(String, Int32?)
      majors = {} of String => Int32?
      get_files_by_basename("package.json").each do |file|
        manifest = JSON.parse(read_file_content(file)).as_h? || next
        version = ["dependencies", "devDependencies"].compact_map { |key| manifest[key]?.try(&.as_h?).try(&.["nuxt"]?).try(&.to_s) }.first? || next
        majors[File.dirname(Noir::PathScope.expand(file))] = version.match(/\A[\^~=v]*(\d+)(?:\.[\dx*]+)*(?:-[\w.]+)?\z/).try(&.[1].to_i?)
      rescue JSON::ParseException
        next
      end
      majors
    end

    # Nuxt's own order: the project, `layers/*` from Z to A, then `extends`,
    # each followed by what it extends itself.
    private def layer_stack(root : String, found : Hash(String, Layer), seen = Set(String).new) : Array(Layer)
      return [] of Layer unless (layer = found[root]?) && seen.add?(root)
      local = seen.size == 1 ? found.keys.select { |other| File.dirname(other) == File.join(root, "layers") }.sort!.reverse! : [] of String
      extended = layer.config.list("extends").select(&.starts_with?('.')).map { |path| Noir::PathScope.expand(File.join(root, path)) }
      [layer] + (local + extended).flat_map { |other| layer_stack(other, found, seen) }
    end

    # The vue-router table of one app: the page files of every layer, then what
    # `pages:extend` callbacks add. Nothing when a setting or a callback leaves
    # open which pages the app keeps, or where.
    private def analyze_pages(app : App, candidates : Array(Tuple(String, Endpoint))) : Nil
      return unless pages_certain?(app)
      hooks = page_hook_files(app).map do |file|
        {file, Noir::NuxtPages.mutations(read_file_content(file), file) { |component| component_meta(component, file) }}
      end
      return unless hooks.all?(&.[1].certain)

      files = page_files(app) || return
      metas = {} of String => Noir::NuxtPages::Meta
      files.each do |relative, file|
        content = read_file_content(file)
        # A script without a default export holds no component.
        next unless file.ends_with?(".vue") || content.matches?(DEFAULT_EXPORT_RE)
        localized = app["i18n.strategy"] || app["i18n.defaultLocale"]
        metas[relative] = !localized.nil? && content.matches?(I18N_PAGE_RE) ? Noir::NuxtPages::Meta.new(certain: false) : Noir::NuxtPages.page_meta(content, file)
      end

      app_root = app_root_of(app.root)
      taken = hooks.flat_map { |_, mutations| mutations.pushes.compact_map(&.name) }
      appended = hooks.flat_map { |_, mutations| mutations.pushes.reject(&.first).compact_map(&.name) }
      Noir::NuxtPages.table(metas, appended.to_set).each do |relative, urls|
        urls.each { |url| candidates << {app_root, page_endpoint(app, url, files[relative], 1)} }
      end
      page_names = Noir::NuxtPages.page_names(metas)
      times = taken.tally
      hooks.each do |file, mutations|
        pushes = mutations.pushes
        own = pushes.compact_map(&.name).tally
        first = pushes.select(&.first).compact_map(&.name).to_set
        last = {} of String => Int32
        pushes.each_with_index { |push, index| push.name.try { |name| last[name] = index } }
        pushes.each_with_index do |push, index|
          # The last page added under a name replaces the others. Across files,
          # and in front of the pages, the last one is not known.
          if name = push.name
            next if push.first && page_names.includes?(name)
            next if last[name] != index || times[name] > own[name]
            next if own[name] > 1 && first.includes?(name)
          end
          push.paths.flat_map { |path| Noir::NuxtPages.router_urls(path) || [] of String }.uniq!.each do |url|
            candidates << {app_root, page_endpoint(app, url, file, push.line)}
          end
        end
      end
    rescue e : Exception
      # The server routes and the other apps do not depend on this table.
      logger.debug "Error reading the pages of #{app.root}: #{e.message}"
    end

    # `definePageMeta` of a component a module adds, spelled relative to the
    # module file. When only its name matches, an override leaves it unknown.
    private def component_meta(component : String, module_file : String) : Noir::NuxtPages::Meta
      path = Noir::PathScope.expand(File.join(File.dirname(module_file), component))
      if file = scanned(path) || Noir::NuxtPages::EXTENSIONS.compact_map { |ext| scanned(path + ext) }.first?
        return Noir::NuxtPages.page_meta(read_file_content(file), file)
      end
      tail = "/" + component.gsub(/\A(?:[.~@]+\/)+/, "").lchop('/')
      same = ([""] + Noir::NuxtPages::EXTENSIONS).flat_map do |ext|
        CodeLocator.instance.files_by_basename(File.basename(component) + ext).select { |other| Noir::PathScope.expand(other).ends_with?(tail + ext) }
      end
      Noir::NuxtPages::Meta.new(certain: same.all? { |other| Noir::NuxtPages.page_meta(read_file_content(other), other).plain? })
    end

    # A page can give its own localized paths.
    I18N_PAGE_RE = /\b(?:defineI18nRoute|nuxtI18n)\b|\bi18n\s*:/

    private def page_endpoint(app : App, url : String, path : String, line : Int32) : Endpoint
      url = with_base(url, app.base)
      endpoint = Endpoint.new(url, "GET", Details.new(PathInfo.new(path, line)))
      Noir::URLPath.add_params(endpoint, url, *Noir::URLPath::COLON_THEN_BRACE)
      endpoint
    end

    private def with_base(url : String, base : String) : String
      return url if base.empty?
      url == "/" ? base : base + url
    end

    # Whether the page table is on, and is the files and hooks alone. The
    # options below select, rename or replace pages in ways not read here.
    private def pages_certain?(app : App) : Bool
      return false unless app["pages"].in?(nil, true, :object) && app["pages.enabled"].in?(nil, true) && app["pages.pattern"].nil?
      return false if app.layers.any?(&.config.unknown?) || !app["ignorePrefix"].in?(nil, "-")
      return false unless nuxt3?(app)
      if !app["i18n"].nil? || app.layers.any? { |layer| {"modules", "buildModules"}.any? { |key| layer.config.list(key).any?(&.matches?(/\A(?:@nuxtjs\/|nuxt-)i18n(?:-micro)?\z/)) } }
        strategy, locale = app["i18n.strategy"], app["i18n.defaultLocale"]
        return false unless app["i18n.pages"].nil? && app["i18n.customRoutes"].nil?
        return false unless strategy == "no_prefix" || (strategy.in?(nil, "prefix_except_default", "prefix_and_default") && locale.is_a?(String) && locale != "")
      end
      # `app/router.options.ts` may replace the routes.
      app.layers.none? do |layer|
        dir = source_dir(layer, app) || next
        MODULE_EXTENSIONS.any? do |ext|
          file = scanned("#{dir}/router.options#{ext}")
          file && Noir::JSRouteExtractor.strip_js_comments(read_file_content(file)).matches?(/\broutes\b/)
        end
      end
    end

    # Nuxt 2 has its own page syntax, `router.base` and `extendRoutes`, none of
    # them read here. With no version to go by, a config has to look newer.
    private def nuxt3?(app : App) : Bool
      app.major.try { |major| return major >= 3 }
      return false if app["router"]
      path = app.layers[0].path || return true
      Noir::JSRouteExtractor.strip_js_comments(read_file_content(path)).matches?(/\bdefineNuxtConfig\s*\(/)
    end

    private def scanned(path : String) : String?
      CodeLocator.instance.source_path?(path)
    end

    # Whether sources default to `app/` and `modules/` stays at the root; nil
    # when neither the installed version nor the config tells.
    private def nuxt4_layout?(layer : Layer, app : App) : Bool?
      compatibility = layer.config["future.compatibilityVersion"] || app["future.compatibilityVersion"]
      return true if compatibility.is_a?(String) && (compatibility.to_i? || 0) >= 4
      app.major.try(&.>= 4)
    end

    # A directory option. The project itself also takes on what a layer sets.
    private def layer_option(layer : Layer, app : App, key : String) : Noir::NuxtPages::Setting
      layer.root == app.root ? app[key] : layer.config[key]
    end

    # The layer's `srcDir`; nil when it is set to something not read here.
    private def source_dir(layer : Layer, app : App) : String?
      case set = layer_option(layer, app, "srcDir")
      when String then return Noir::PathScope.normalize_root(File.join(layer.root, set))
      when nil    then nil
      else             return
      end
      return layer.root if nuxt4_layout?(layer, app) == false
      # Nuxt 4 falls back to the root when `app/` holds no source of its own.
      directory = File.join(layer.root, "app")
      used = CodeLocator.instance.source_files_under(directory).any? { |file| !File.basename(file).starts_with?(/router\.options|spa-loading-template/) }
      used ? directory : layer.root
    end

    # Path below its pages directory → file, for every page file of the app.
    # The same path in two layers is one page, taken from the first.
    private def page_files(app : App) : Hash(String, String)?
      files = {} of String => String
      ignored = app.layers.flat_map(&.config.list("ignore"))
      scanned(File.join(app.root, ".nuxtignore")).try { |file| ignored.concat(read_file_content(file).lines) }
      app.layers.each do |layer|
        directory = source_dir(layer, app)
        name = layer_option(layer, app, "dir.pages")
        unless directory && (name.nil? || name.is_a?(String))
          return if layer.root == app.root
          next
        end
        prefix = Noir::PathScope.normalize_root(File.join(directory, name.as?(String) || "pages")) + "/"
        CodeLocator.instance.source_files_under(prefix).each do |file|
          expanded = Noir::PathScope.expand(file)
          next unless Noir::NuxtPages::EXTENSIONS.includes?(File.extname(file))
          next if nuxt_ignored?(expanded.lchop("#{layer.root}/"), ignored)
          relative = expanded.lchop(prefix)
          # `_id.vue` is a parameter in Nuxt 2 and plain text after it.
          next if app.major.nil? && relative.matches?(/(?:\A|\/)_/)
          files[relative] ||= file
        end
      end
      files
    end

    # gitignore patterns, read wide: a page one of them may cover is left out.
    private def nuxt_ignored?(relative : String, patterns : Array(String)) : Bool
      patterns.any? do |pattern|
        pattern = pattern.strip.lchop('/').rstrip('/')
        next if pattern.empty? || pattern.starts_with?('#') || pattern.starts_with?('!')
        {pattern, "#{pattern}/**", "**/#{pattern}", "**/#{pattern}/**"}.any? { |glob| File.match?(glob, relative) }
      rescue File::BadPatternError
        true
      end
    end

    # Files whose `pages:extend` callbacks run: each layer's config and its
    # `modules/` directory, and the local files a `modules` list names, from
    # the app's root whichever layer lists them.
    private def page_hook_files(app : App) : Array(String)
      files = app.layers.flat_map do |layer|
        local = [layer.path].compact
        next local unless layer_option(layer, app, "dir.modules").nil?
        # Before Nuxt 4 the directory moved with `srcDir`.
        newer = nuxt4_layout?(layer, app)
        parent = newer || layer_option(layer, app, "srcDir").nil? ? layer.root : (source_dir(layer, app) if newer == false)
        next local unless parent
        directory = "#{parent}/modules/"
        local + CodeLocator.instance.source_files_under(directory).select do |file|
          name = Noir::PathScope.expand(file).lchop(directory)
          name.matches?(/\A(?:[^\/]+|[^\/]+\/index)\.(?:ts|js|mjs)\z/) && !name.matches?(/\.(?:spec|test|stories|d)\.\w+\z/)
        end
      end
      app.layers.flat_map(&.config.list("modules")).each do |name|
        next unless name.starts_with?('.')
        path = Noir::PathScope.expand(File.join(app.root, name))
        spellings = [path] + [path, "#{path}/index"].flat_map { |stem| MODULE_EXTENSIONS.map { |ext| stem + ext } }
        spellings.compact_map { |spelling| scanned(spelling) }.first?.try { |file| files << file }
      end
      files.uniq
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
      RouteLocation.new(root, app_root_of(root), expanded[(idx + marker.size)..], api)
    end

    # Whether a package below the app holds the server directory. It is then a
    # server of its own, and not under the app's base.
    private def own_package?(path : String, location : RouteLocation) : Bool
      expanded = Noir::PathScope.expand(path)
      directory = File.dirname(expanded[0...(expanded.size - location.relative_path.size - 1)])
      directory = File.dirname(directory)
      while directory.size > location.root.size
        return true if scanned(File.join(directory, "package.json"))
        directory = File.dirname(directory)
      end
      false
    end

    # An expanded project root, relative to the scan base ("" for the base).
    private def app_root_of(root : String) : String
      app_root = Noir::PathScope.base_relative(root, Noir::PathScope.normalize_root(configured_base_for(root)))
      app_root == "/" || app_root == "." ? "" : app_root
    end

    # Served prefixes a Nuxt config declares: Nitro `routeRules` entries that
    # `proxy`, Nuxt 2 `@nuxtjs/proxy` contexts, and `serverMiddleware` paths.
    # Redirect-only rules and a middleware given as a bare module path (no
    # `path`) name no route of their own, so they are left out.
    # Nitro takes the base off a request that has it before it looks for a rule,
    # so a rule answers with and without it. The Nuxt 2 forwards ignore it.
    private def analyze_nuxt_config(path : String, bases : Array(String), candidates : Array(Tuple(String, Endpoint)), mutex : Mutex)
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

      rules = found.map(&.[0]).to_set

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
        line = content[0...offset].count('\n') + 1
        urls = rules.includes?(url) ? [url] + bases.map { |base| with_base(url, base) } : [url]
        urls.uniq.each do |served|
          endpoint = Endpoint.new(served, "ANY", Details.new(PathInfo.new(path, line)))
          mutex.synchronize { candidates << {app_root, endpoint} }
        end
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

    private def analyze_nuxt_file(path : String, location : RouteLocation?, bases : Array(String), candidates : Array(Tuple(String, Endpoint)), mutex : Mutex, include_callee : Bool)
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

        bases.map { |base| with_base(url, base) }.cartesian_product(methods).each do |served, method|
          endpoint = Endpoint.new(served, method)
          details = Details.new(PathInfo.new(path, line))
          endpoint.details = details

          Noir::URLPath.add_params(endpoint, served, Noir::URLPath::COLON_WORD)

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
