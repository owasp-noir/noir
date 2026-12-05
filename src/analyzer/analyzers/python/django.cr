require "../../engines/python_engine"
require "../../../miniparsers/python_method_guard"
require "json"
require "../../../utils/top_level_split"
require "./django_view_registry"
require "./django_drf_inputs"
require "../../../tagger/framework_taggers/python/django_access"

module Analyzer::Python
  class Django < PythonEngine
    analyzer_for "python_django"

    # Base path for the Django project
    @django_base_path : ::String = ""
    @visited_url_paths = Hash(String, Bool).new
    # A urlconf can be mounted under several prefixes: `{file, prefix}` of
    # the mounts already read, and the urlconfs being read (include cycles).
    @visited_url_mounts = Set(Tuple(String, String)).new
    @urlconfs_in_progress = Set(String).new
    # `{file, list, prefix}` of the imported url lists already followed,
    # and the `{file, list}` being read (a list including itself).
    @visited_url_lists = Set(Tuple(String, String, String)).new
    @url_lists_in_progress = Set(Tuple(String, String)).new
    @django_app_config_path_cache = Hash(::String, ::String).new
    @visited_app_config_paths = Set(::String).new

    # Regular expressions for extracting Django URL configurations
    REGEX_ROOT_URLCONF = /\s*ROOT_URLCONF\s*=\s*r?['"]([^'"\\]*)['"]/
    # The optional `(` admits the tuple form `include(("app.urls", "app"))`.
    REGEX_INCLUDE_URLS = /\binclude\s*\(\s*(?:\(\s*)?r?['"]([^'"\\]*)['"]/
    # `router = routers.DefaultRouter(trailing_slash=False)`
    DRF_SLASHLESS_ROUTER_RE = /\b([A-Za-z_][A-Za-z0-9_]*)\s*(?::[^=\n]+)?=\s*[A-Za-z_][\w.]*Router\s*\([^)]*\btrailing_slash\s*=\s*False\b/
    # `http_method_names = ["get", "post"]` on a view class.
    DRF_TOKEN_VIEW_RE        = /\b(?:obtain_auth_token|ObtainAuthToken|Token(?:ObtainPair|ObtainSliding|Refresh|RefreshSliding|Verify|Blacklist)View)\b/
    DRF_HTTP_METHOD_NAMES_RE = /^\s+http_method_names\s*=\s*[\[(]([^\])]*)[\])]/m

    # An auth decorator applied in the urlconf itself:
    # `path("saved/", login_required(SavedView.as_view()))`,
    # `permission_required("x")(view)`. The view file never shows it, so the
    # auth tagger (which reads decorators at the handler's line) cannot see
    # it; the analyzer tags the endpoint it builds from that pattern instead.
    URLCONF_AUTH_WRAPPER_RE = /\b(login_required|permission_required|staff_member_required|user_passes_test)\s*\(/
    TAGGER                  = "django_analyzer"

    # Verbs Django's own class-based views accept, for a urlconf that mounts
    # one directly (`auth_views.PasswordResetView.as_view()`): the class lives
    # in site-packages, outside the scan, so its body cannot be read.
    # `LogoutView` answered GET too below Django 5.
    DJANGO_BUILTIN_VIEW_METHODS = {
      "LoginView"                 => %w[GET POST],
      "LogoutView"                => %w[GET POST],
      "PasswordChangeView"        => %w[GET POST],
      "PasswordChangeDoneView"    => %w[GET],
      "PasswordResetView"         => %w[GET POST],
      "PasswordResetDoneView"     => %w[GET],
      "PasswordResetConfirmView"  => %w[GET POST],
      "PasswordResetCompleteView" => %w[GET],
      "TemplateView"              => %w[GET],
      "RedirectView"              => %w[GET],
    }

    # A module-level `X = get_class("search.views", "X")` or
    # `A, X = get_classes("m", ["A", "X"])` (Oscar's dynamic loader).
    VIEW_LOADER_BINDING_RE = /^(\([\w,\s]+\)|[\w, \t]+?)\s*=\s*get_class(?:es)?\(\s*['"]([\w.]+)['"]\s*,\s*([\[(][^\])]*[\])]|['"]\w+['"])/m

    # `def get(...)` / `async def post(...)` method heads in class-based
    # views. Precompiled — an interpolated literal would be recompiled on
    # every line of every CBV class body. Uses `HTTP_METHODS_EXCLUDING_QUERY`
    # (see `PythonEngine`): Django's CBV dispatch (`View.dispatch`) looks up
    # `request.method.lower()` against the class's `http_method_names`
    # allowlist, which does not include `query` upstream — unlike Flask's
    # duck-typed `getattr(self, request.method.lower())` dispatch, a
    # `def query(self):` method is genuinely inert unless a view manually
    # widens that allowlist, so matching it here would report a phantom
    # route.
    REGEX_CBV_METHOD_DEF = /\s+(?:async\s+)?def\s+(#{HTTP_METHODS_EXCLUDING_QUERY.join("|")})\s*\(/

    # HTTP_METHODS is a fixed table (from PythonEngine), so the
    # decorator-stack scan and the `request.method == "..."` scan below
    # (each an `.each` loop run per decorator line / per function-body
    # line) can look up a precompiled regex per method name instead of
    # interpolating and recompiling one on every iteration. Purely a
    # lookup-table hoist — the matched text/capture groups are unchanged,
    # so it doesn't affect the line/offset values computed elsewhere in
    # this file.
    #
    # `DECORATOR_METHOD_NAME_REGEXES` also uses `HTTP_METHODS_EXCLUDING_QUERY`,
    # for the OTHER reason that constant documents: it bare-word-matches a
    # method name anywhere in a decorator's text (this scan is not CBV-
    # specific — it runs over the decorator stack above a plain function
    # too), and real decorators (e.g. DRF-spectacular's
    # `OpenApiParameter("query", ...)`) commonly carry `query` as a
    # parameter name rather than a verb restriction.
    # `REQUEST_METHOD_NAME_REGEXES` keeps the full list: it only fires on
    # an explicit, quoted `request.method == "QUERY"` comparison, which is
    # unambiguous developer-written evidence, not a name collision.
    DECORATOR_METHOD_NAME_REGEXES = HTTP_METHODS_EXCLUDING_QUERY.to_h { |m| {m, /[^a-zA-Z0-9](#{m})[^a-zA-Z0-9]/} }
    REQUEST_METHOD_NAME_REGEXES   = HTTP_METHODS.to_h { |m| {m, /['"](#{m})['"]/} }

    # Map request parameters to their respective fields
    REQUEST_PARAM_FIELD_MAP = {
      "GET"          => {["GET"], "query"},
      "POST"         => {["POST"], "form"},
      "COOKIES"      => {nil, "cookie"},
      "META"         => {nil, "header"},
      "headers"      => {nil, "header"},
      "FILES"        => {["POST"], "form"},
      "data"         => {["POST", "PUT", "PATCH"], "form"},
      "query_params" => {nil, "query"},
      # DRF 2.x spelled `query_params` / `data` in capitals; projects that
      # vendor it (Taiga) still do.
      "QUERY_PARAMS" => {nil, "query"},
      "DATA"         => {["POST", "PUT", "PATCH"], "form"},
      # Not a Django attribute: what `with_request_aliases` spells a local
      # holding `json.loads(request.body)` as, so its keys read as JSON.
      "json_body" => {["POST"], "json"},
    }

    # Precompiled per-field access patterns so `extract_params_from_line`
    # never rebuilds a PCRE2 regex per request field. Compiled once from
    # REQUEST_PARAM_FIELD_MAP. {field_name, field_methods, param_type,
    # bracket_re, get_re}
    REQUEST_PARAM_FIELD_PATTERNS = REQUEST_PARAM_FIELD_MAP.map do |field_name, tuple|
      {
        field_name,
        tuple[0],
        tuple[1],
        Regex.new("request\\.#{field_name}\\[[rf]?['\"]([^'\"]*)['\"]\\]"),
        # `.get(` and `.getlist(`: Django's QueryDict (`request.GET`,
        # `request.POST`) exposes `getlist("key")` for repeated keys
        # (`?tag=a&tag=b`), reading the same first-arg key as `get`.
        Regex.new("request\\.#{field_name}\\.get(?:list)?\\([rf]?['\"]([^'\"]*)['\"]"),
        # `"auto-login" in request.COOKIES`: a presence test reads the key too.
        Regex.new("['\"]([^'\"]+)['\"]\\s+(?:not\\s+)?in\\s+request\\.#{field_name}\\b(?!\\s*[.\\[])"),
      }
    end

    # Map request parameter types to HTTP methods
    REQUEST_PARAM_TYPE_MAP = {
      "query"  => nil,
      "form"   => ["POST", "PUT", "PATCH"],
      "json"   => ["POST", "PUT", "PATCH"],
      "cookie" => nil,
      "header" => nil,
    }

    def analyze
      endpoints = [] of Endpoint

      # Find root Django URL configurations
      root_django_urls_list = find_root_django_urls()
      root_django_urls_list.each do |root_django_urls|
        logger.debug "Found Django URL configurations in #{root_django_urls.filepath}"
        @django_base_path = root_django_urls.basepath
        @settings_file = root_django_urls.settings_file
        @drf_urlconf = root_django_urls.filepath
        extract_endpoints(root_django_urls).each do |endpoint|
          endpoints << endpoint
        end
      end

      # Scan `urls.py` modules the ROOT_URLCONF-anchored pass never
      # reached as routing roots of their own. Reusable Django apps and
      # libraries (Wagtail, DRF, …) — and any project scanned at the app
      # level — ship `urls.py` files with `urlpatterns` but no project
      # `settings.py` declaring `ROOT_URLCONF`, so the anchored pass
      # finds no root at all and the whole app silently maps to zero
      # endpoints.
      #
      # The same hole opens when a root urlconf DOES exist but builds
      # `urlpatterns` at import time instead of writing it out — for
      # example authentik's `authentik/root/urls.py`, which mounts every
      # app by looping over `get_apps()` and reading each app's
      # `mountpoint` attribute. Static analysis cannot follow that loop,
      # so the anchored pass returns only the handful of literal
      # `path()` entries beside it. That is a non-empty result, so
      # gating this pass on `endpoints.empty?` (as it used to be) made
      # every other `urls.py` in the tree unreachable: authentik's 81
      # urlconfs collapsed to three health/metrics routes. The loss was
      # invisible from the outside, too — pointing the scanner at any
      # one app directory reported that app's routes correctly, because
      # then there was no settings module above it to anchor to.
      #
      # So the pass always runs now. What keeps a module the anchored
      # pass already mounted from being reported a second time without
      # its prefix is `@visited_url_paths`, which `extract_endpoints`
      # fills in as it follows `include()` — a record of what was
      # actually resolved, not a guess about which URLs look alike.
      @settings_file = nil
      extract_endpoints_from_orphan_urlconfs.each do |endpoint|
        endpoints << endpoint.mark_resolution("prefix")
      end

      endpoints.concat(extract_channels_endpoints)

      endpoints
    end

    # Treat every unvisited, non-test `urls.py` (or `urls/` package
    # module) carrying a `urlpatterns` as its own routing root. Used
    # only for modules the ROOT_URLCONF anchor never reached, so the
    # paths are app-relative — there is no host project to supply a
    # mount prefix. `extract_endpoints` marks each file (and anything
    # it `include()`s) visited, so a module pulled in by another is
    # not processed twice.
    private def extract_endpoints_from_orphan_urlconfs : Array(Endpoint)
      endpoints = [] of Endpoint

      candidates = all_files.select do |file|
        next false unless file.ends_with?(".py")
        next false if base_relative_path(file).includes?("/site-packages/")
        next false if PythonEngine.python_test_path?(file, base_path_for(file))
        File.basename(file) == "urls.py" || file.includes?("/urls/")
      end

      # Shallower paths first so a parent urlconf is processed before
      # the modules it includes, keeping include() prefixes attached
      # to the more specific routes where a parent exists in-tree.
      candidates.sort_by! { |file| {file.count('/'), file} }

      # Dotted include() targets (`include("app.sub.urls")`) and
      # `from app.sub import urls` resolve against the scan root.
      # Dedup by canonical (expanded) path. `all_files` entries and the
      # paths `extract_endpoints` records when it follows an `include()`
      # can spell the same file differently (`./` prefix, trailing or
      # doubled slashes) depending on how the base path was passed, so a
      # plain string compare would re-process a module a parent urlconf
      # already pulled in — surfacing its routes a second time without
      # the include() prefix.
      visited = Set(::String).new
      @visited_url_paths.each_key { |key| visited << Noir::PathScope.expand(key) }

      candidates.each do |file|
        candidate_base_path = base_path_for(file)
        @django_base_path = candidate_base_path
        expanded = Noir::PathScope.expand(file)
        next if visited.includes?(expanded)
        begin
          content = read_file_content(file)
        rescue
          next
        end
        next unless content.includes?("urlpatterns")

        @drf_urlconf = file
        django_urls = DjangoUrls.new("", file, candidate_base_path)
        extract_endpoints(django_urls).each do |endpoint|
          endpoints << endpoint
        end
        @visited_url_paths.each_key { |key| visited << Noir::PathScope.expand(key) }
      end

      endpoints
    end

    # Django Channels: the lists handed to `URLRouter(...)` (normally the
    # `"websocket"` branch of a `ProtocolTypeRouter`) are WebSocket routes,
    # separate from `urlpatterns`. Roots are `URLRouter` calls that are not a
    # `path(prefix, URLRouter(...))` view; nested ones are expanded under
    # their prefix. A `websocket_urlpatterns` list no root reached (an app
    # scanned without its `asgi.py`) is reported app-relative.
    private def extract_channels_endpoints : Array(Endpoint)
      endpoints = [] of Endpoint
      sources = [] of Tuple(::String, ::String)
      python_source_files.each do |file|
        content = read_file_content(file) rescue next
        sources << {file, channels_code(content)} if content.includes?("URLRouter") || content.includes?("websocket_urlpatterns")
      end
      return endpoints if sources.empty?

      visited = Set(Tuple(::String, ::String)).new
      sources.each do |file, content|
        content.scan(/URLRouter\s*\(/) do |match|
          # A `path(prefix, URLRouter(...))` view, also behind a middleware
          # wrapper (`path(prefix, AuthMiddlewareStack(URLRouter(...)))`),
          # is expanded under its prefix by the router that holds it.
          before = content[0, match.begin(0)]
          next if before.rstrip.ends_with?(',') || before[(before.rindex('\n') || -1) + 1..].matches?(/\b(?:re_)?path\s*\(/)
          if arg = channels_router_arg(content, match.end(0) - 1)
            channels_list_endpoints(file, content, arg, "", visited, endpoints)
          end
        end
      end
      # An unmounted `websocket_urlpatterns` serves at the root; one already
      # mounted under any prefix is not repeated there, and a file that only
      # imports the name is not its home.
      sources.each do |file, content|
        next unless content.matches?(WS_PATTERNS_ASSIGN)
        next if visited.any? { |(seen, key)| seen == file && key.ends_with?("\0websocket_urlpatterns") }
        channels_list_endpoints(file, content, "websocket_urlpatterns", "", visited, endpoints)
      end
      endpoints
    end

    WS_PATTERNS_ASSIGN = /^\s*websocket_urlpatterns\s*(?::[^=\n]*)?\+?=/m

    # `content` with comments cut and docstring lines blanked (line count
    # kept), so a commented-out or documented `URLRouter(...)` is not a route.
    private def channels_code(content : ::String) : ::String
      lines = content.split('\n')
      docstring = Helper.docstring_line_flags(lines)
      lines.map_with_index { |line, idx| docstring[idx] ? "" : strip_python_comment(line) }.join('\n')
    end

    # The argument text of the `URLRouter(` whose `(` sits at char `open`.
    private def channels_router_arg(text : ::String, open : Int32) : ::String?
      byte_open = text.char_index_to_byte_index(open) || return
      close = python_close_paren_byte(text.to_slice, byte_open) || return
      text.byte_slice(byte_open + 1, close - byte_open - 1).strip
    end

    private def channels_list_endpoints(file : ::String, content : ::String, arg : ::String, prefix : ::String,
                                        visited : Set(Tuple(::String, ::String)), endpoints : Array(Endpoint),
                                        active = Set(Tuple(::String, ::String)).new) : Nil
      terms = split_python_expression_terms(arg)
      if terms.size > 1 # `a.websocket_urlpatterns + [...]`
        terms.each { |term| channels_list_endpoints(file, content, term.strip, prefix, visited, endpoints, active) }
        return
      end
      entered = nil

      list = arg
      unless arg.starts_with?('[')
        module_name, _, name = arg.rpartition('.')
        # Keyed by prefix too: one list mounted under two prefixes serves
        # both. `active` holds the lists being expanded, so a list that
        # mounts itself (directly or through another) stops there.
        return unless visited.add?({file, "#{prefix}\0#{arg}"})
        return unless active.add?({file, arg})
        entered = {file, arg}
        if module_name.empty?
          if local = extract_urlpattern_lists(content)[name]?
            list = local
          elsif target = channels_import_target(content, name)
            module_name, _, name = target.rpartition('.')
          else
            return
          end
        elsif target = channels_import_target(content, module_name.partition('.')[0])
          # `from chat import routing` + `routing.websocket_urlpatterns`.
          rest = module_name.partition('.')[2]
          module_name = rest.empty? ? target : "#{target}.#{rest}"
        end
        unless module_name.empty?
          target = channels_module_file(file, module_name) || return
          return channels_list_endpoints(target, channels_code(read_file_content(target)), name, prefix, visited, endpoints, active)
        end
      end

      list_start = content.index(list) || 0
      extract_route_mappings(list).each do |route, view, _offset|
        url = join_url_parts(prefix, normalize_django_route(route))
        line = route.empty? ? nil : content.index(route, list_start).try { |idx| content[0, idx].count('\n') + 1 }
        if router = view.index("URLRouter(")
          inner = channels_router_arg(view, router + "URLRouter".size)
          channels_list_endpoints(file, content, inner, url, visited, endpoints, active) if inner
        else
          endpoint = Endpoint.new(url, "GET", Details.new(PathInfo.new(file, line)))
          endpoint.protocol = "ws"
          endpoints << endpoint
        end
      end
    ensure
      active.delete(entered) if entered
    end

    # The dotted path `name` is bound to by this file's imports:
    # `from chat import routing` -> `chat.routing`, `import game.routing as
    # gr` -> `game.routing`, `from chat.routing import urls as ws` ->
    # `chat.routing.urls`.
    private def channels_import_target(content : ::String, name : ::String) : ::String?
      escaped = Regex.escape(name)
      if m = content.match(/^\s*from\s+([\w.]+)\s+import\s+[^\n]*?\b(\w+)\s+as\s+#{escaped}\b/m)
        module_name, imported = m[1], m[2]
      elsif m = content.match(/^\s*import\s+([\w.]+)\s+as\s+#{escaped}\b/m)
        return m[1]
      elsif m = content.match(/^\s*from\s+([\w.]+)\s+import\s+[^\n]*\b#{escaped}\b/m)
        module_name, imported = m[1], name
      else
        return
      end
      module_name.ends_with?('.') ? "#{module_name}#{imported}" : "#{module_name}.#{imported}"
    end

    # `chat.routing` -> `chat/routing.py` (or a package `__init__.py`); a
    # relative `.routing` resolves beside `file`.
    private def channels_module_file(file : ::String, module_name : ::String) : ::String?
      relative = module_name.lstrip('.').gsub('.', '/')
      if module_name.starts_with?('.')
        candidate = File.join(File.dirname(file), "#{relative}.py")
        return candidate if File.file?(candidate)
      end
      {"#{relative}.py", "#{relative}/__init__.py"}.each do |path|
        found = get_files_by_relative_path(path, python_base_path_for(file)).first?
        return found if found
      end
      nil
    end

    # Find all root Django URLs
    def find_root_django_urls : Array(DjangoUrls)
      root_django_urls_list = [] of DjangoUrls

      # Driven by the shared pool on `Analyzer`. See the note in
      # `java/armeria.cr`: the inlined pool this replaces closed the channel
      # outside an `ensure` and caught only `IO::Error`, so a non-IO failure
      # in a worker killed the worker and hung the whole scan once every
      # worker was gone.
      parallel_analyze(all_files) do |file|
        # No `File.directory?` — `all_files` is `file_map`, which
        # holds regular files only.
        next if base_relative_path(file).includes?("/site-packages/")
        # `django_settings_path?` is pure string work and rejects
        # all but a handful of files, so it runs before
        # `base_path_for` / `python_test_path?`. Every gate here
        # is a pure predicate and all of them must pass, so the
        # order is free to favour the cheapest, most selective
        # one — previously each of the tens of thousands of
        # non-settings files paid the base-path resolution first.
        next unless django_settings_path?(file)
        # Skip Python test files: each Django test app under
        # `tests/<feature>/` carries its own `ROOT_URLCONF`
        # the analyzer would otherwise treat as a real Django
        # project root. Django's own repo contributes ~720
        # such phantom endpoints. Standard test conventions
        # (`tests/` dir, `tests.py`, `test_*.py`, `*_test.py`)
        # are unambiguous in Python codebases.
        current_base_path = base_path_for(file)
        next if PythonEngine.python_test_path?(file, current_base_path)
        next unless file.ends_with? ".py"

        content = read_file_content(file)
        content.each_line do |line|
          next if line.lstrip.starts_with?("#")

          line.scan(REGEX_ROOT_URLCONF) do |match|
            next if match.size != 2
            dotted_as_urlconf = match[1].split(".")
            resolve_root_urlconf_paths(file, dotted_as_urlconf, current_base_path).each do |filepath|
              basepath = django_urlconf_base(filepath, dotted_as_urlconf.size, current_base_path)
              root_django_urls_list << DjangoUrls.new("", filepath, basepath, settings_file: file)
            end
          end
        end
      end

      root_django_urls_list.uniq
    end

    private def base_path_for(file : ::String) : ::String
      python_base_path_for(file)
    end

    private def django_settings_path?(path : ::String) : Bool
      base = File.basename(path)
      return true if base == "settings.py"
      return true if base.ends_with?("_settings.py")
      path.includes?("/settings/")
    end

    private def resolve_root_urlconf_paths(settings_file : ::String,
                                           dotted_as_urlconf : Array(::String),
                                           search_dir : ::String) : Array(::String)
      relative_path = "#{dotted_as_urlconf.join("/")}.py"

      if dotted_as_urlconf.size == 1
        candidates = [
          File.join(File.dirname(settings_file), relative_path),
          File.join(search_dir, relative_path),
        ]
        return candidates.select { |path| File.exists?(path) }.uniq!
      end

      # Resolve against the scanned file index rather than
      # `Dir.glob("#{search_dir}/**/#{relative_path}")`. The glob walks
      # every directory under the scan root on each call — and this runs
      # once per ROOT_URLCONF line per `settings.py`, so a monorepo with
      # many Django services paid a full filesystem traversal per
      # service. On a 44k-file corpus that single glob was ~73% of the
      # whole analysis phase; the index lookup is O(files named
      # `urls.py`) with no syscalls. See `get_files_by_relative_path`
      # for the (deliberate) scope difference on excluded subtrees.
      found = get_files_by_relative_path(relative_path, search_dir)
      return found unless found.empty?
      # `ROOT_URLCONF = "shop.urls"` in a scan rooted at `shop/` itself.
      rest = Noir::ImportGraph::Python.root_package_relative(search_dir, dotted_as_urlconf.join("."))
      return found if rest.nil? || rest.empty?
      candidate = File.join(search_dir, "#{rest.tr(".", "/")}.py")
      CodeLocator.instance.source_file?(candidate) ? [candidate] : found
    end

    # The directory a root urlconf's dotted path is anchored at: `filepath`
    # with one directory dropped per dotted segment. When that lies above
    # the scan base (the scan is rooted at the project package itself), the
    # base stands in, and dotted lookups read `shop.x` there as `x`.
    private def django_urlconf_base(filepath : ::String, segments : Int32, scan_base : ::String) : ::String
      base = filepath
      segments.times { base = File.dirname(base) }
      normalized_scan = Noir::PathScope.normalize_root(scan_base)
      normalized_base = Noir::PathScope.normalize_root(base)
      return base if normalized_base == normalized_scan || !Noir::PathScope.under_normalized_root?(normalized_scan, normalized_base)
      scan_base
    end

    # The file the dotted module `dotted` names under `@django_base_path`:
    # `a/b.py` or the package `a/b/__init__.py`, retried without the leading
    # segment when that segment names the base package itself.
    private def django_module_file(dotted : ::String) : ::String?
      if found = django_module_candidates(dotted).find { |path| File.file?(path) }
        return found
      end
      # The retried path lies under the scan base, so it must be a scanned file.
      rest = Noir::ImportGraph::Python.root_package_relative(@django_base_path, dotted)
      return if rest.nil? || rest.empty?
      django_module_candidates(rest).find { |path| CodeLocator.instance.source_file?(path) }
    end

    private def django_module_candidates(dotted : ::String) : Array(::String)
      relative = dotted.tr(".", "/")
      ["#{relative}.py", "#{relative}/__init__.py"].map { |rel| File.join(@django_base_path, rel) }
    end

    # Extract endpoints from a Django URL configuration file
    def extract_endpoints(django_urls : DjangoUrls) : Array(Endpoint)
      logger.debug "Extracting endpoints from #{django_urls.filepath}"
      endpoints = [] of Endpoint
      url_base_path = File.dirname(django_urls.filepath)
      own_urlpatterns = django_urls.list_name == "urlpatterns"
      if own_urlpatterns
        @visited_url_paths[django_urls.filepath] = true
        @visited_url_mounts << {django_urls.filepath, url_mount_key(django_urls.prefix)}
        @urlconfs_in_progress << django_urls.filepath
      end

      # Prefer the detector-cached content over a fresh disk read; falls
      # back to File.read (same encoding: utf-8, invalid: :skip) when the
      # file wasn't cached. Byte-identical either way, so the char-offset
      # -> line-number math further down is unaffected.
      content = urlconf_source(django_urls.filepath)
      original_content = content
      parse = urlconf_parse(django_urls.filepath, url_base_path, content)
      package_map = parse.package_map
      import_aliases = parse.import_aliases
      app_config_refs = parse.app_config_refs
      drf_router_registrations = parse.drf_router_registrations
      urlpattern_lists = parse.urlpattern_lists
      route_path = PathInfo.new(django_urls.filepath)

      # A router appended to the module's `urlpatterns` belongs to that
      # list, not to another list read from the same file.
      direct_router_endpoints = if own_urlpatterns
                                  extract_drf_direct_router_endpoints(
                                    django_urls,
                                    original_content,
                                    drf_router_registrations,
                                    package_map,
                                    import_aliases,
                                    route_path
                                  )
                                else
                                  [] of Endpoint
                                end

      unresolved = [] of ::String
      # Another list of the module: only the lines binding it are read.
      candidates = own_urlpatterns ? nil : (parse.assigned[django_urls.list_name]? || [] of Int32)
      urlpatterns_contents = extract_url_list_contents(original_content, urlpattern_lists, [django_urls.list_name], unresolved, parse.lines, candidates)
      # `urlpatterns = common_patterns + ...` naming a list imported from
      # another urlconf: that list, read in its own file.
      imported_endpoints = unresolved.uniq.flat_map do |name|
        imported_list_endpoints(django_urls, django_urls.prefix, name) || [] of Endpoint
      end
      return direct_router_endpoints + imported_endpoints if urlpatterns_contents.empty?

      urlpatterns_contents.each do |urlpatterns_content|
        list_line = list_start_line(original_content, urlpatterns_content)
        splatted_router_names(urlpatterns_content).each do |router_name|
          endpoints.concat extract_drf_router_endpoints_for_router(django_urls, "", router_name, drf_router_registrations,
            package_map, import_aliases, route_path)
        end
        extract_route_mappings(urlpatterns_content, django_urls.filepath).each do |route_mapping|
          route, view, offset, verb = route_mapping
          entry_path = route_entry_path(route_path, list_line, offset)
          route = normalize_django_route(route)
          url = "/#{django_urls.prefix}/#{route}".gsub(/\/+/, "/")
          if registered = registry_include_endpoints(django_urls.filepath, url, view)
            registered.each do |endpoint|
              append_code_path(endpoint.details, entry_path)
              endpoints << endpoint
            end
            next
          end
          if new_route_path = resolve_dotted_include_target(view)
            new_django_urls = DjangoUrls.new("#{django_urls.prefix}#{route}", new_route_path, django_urls.basepath)
            unless urlconf_include_seen?(new_django_urls)
              extract_endpoints(new_django_urls).each do |endpoint|
                append_code_path(endpoint.details, PathInfo.new(new_route_path))
                endpoints << endpoint
              end
            end
            next
          end

          if app_config_path = resolve_django_app_config_include_path(view, app_config_refs)
            extract_endpoints_from_django_app_config(join_url_parts(django_urls.prefix, route).lchop("/"), app_config_path, entry_path).each do |endpoint|
              endpoints << endpoint
            end
            next
          end

          if terms = include_concat_terms(view)
            endpoints.concat(concat_include_endpoints(django_urls, route, terms, package_map, route_path, urlpattern_lists, import_aliases, drf_router_registrations))
            next
          end

          if (list_name = extract_local_include_target(view)) && !urlpattern_lists.has_key?(list_name) &&
             (imported = imported_list_endpoints(django_urls, "#{django_urls.prefix}#{route}", list_name))
            endpoints.concat(imported)
            next
          end

          if imported_urlconf_path = extract_imported_include_target(view, package_map, django_urls.filepath)
            new_django_urls = DjangoUrls.new("#{django_urls.prefix}#{route}", imported_urlconf_path, django_urls.basepath)
            unless urlconf_include_seen?(new_django_urls)
              extract_endpoints(new_django_urls).each do |endpoint|
                append_code_path(endpoint.details, PathInfo.new(imported_urlconf_path))
                endpoints << endpoint
              end
            end
            next
          end

          if inline_patterns = extract_inline_include_patterns(view)
            extract_local_urlpattern_endpoints(django_urls, route, inline_patterns, package_map, route_path, urlpattern_lists, import_aliases, drf_router_registrations).each do |endpoint|
              endpoints << endpoint
            end
            next
          end

          if local_patterns = extract_local_include_target(view)
            if pattern_content = urlpattern_lists[local_patterns]?
              extract_local_urlpattern_endpoints(django_urls, route, pattern_content, package_map, route_path, urlpattern_lists, import_aliases, drf_router_registrations, [local_patterns]).each do |endpoint|
                endpoints << endpoint
              end
              next
            end
          end

          if router_name = extract_drf_router_include_target(view)
            router_endpoints = extract_drf_router_endpoints_for_router(
              django_urls,
              route,
              router_name,
              drf_router_registrations,
              package_map,
              import_aliases,
              route_path
            )
            unless router_endpoints.empty?
              endpoints.concat(router_endpoints)
              next
            end
          end

          if view.empty?
            endpoints << Endpoint.new(url, "GET", Details.new(entry_path))
          else
            unfollowed_include = view.matches?(/\A(?:django\.urls\.)?include\s*\(/)
            wrapper = urlconf_auth_wrapper(view)
            view, action_map = drf_as_view_target(view, django_urls.filepath)
            view = extract_wrapped_view_reference(view)
            if view_target = resolve_django_view_target(view, package_map) || imported_view_target(django_urls.filepath, view)
              filepath, function_or_class_name = view_target
              with_route_verb(view_endpoints(url, filepath, function_or_class_name, action_map), verb).each do |endpoint|
                append_code_path(endpoint.details, entry_path)
                endpoint.mark_resolution("prefix") if unfollowed_include
                endpoints << tag_urlconf_auth(endpoint, wrapper)
              end
            else
              # By default, Django allows requests with methods other than GET as well
              with_route_verb(unresolved_view_endpoints(url, view, original_content, entry_path), verb).each do |endpoint|
                endpoint.mark_resolution("prefix") if unfollowed_include
                endpoints << tag_urlconf_auth(endpoint, wrapper)
              end
            end
          end
        end
      end

      endpoints.concat(direct_router_endpoints)
      endpoints.concat(imported_endpoints)
      endpoints
    ensure
      @urlconfs_in_progress.delete(django_urls.filepath) if own_urlpatterns
    end

    private def urlconf_include_seen?(django_urls : DjangoUrls) : Bool
      @urlconfs_in_progress.includes?(django_urls.filepath) ||
        @visited_url_mounts.includes?({django_urls.filepath, url_mount_key(django_urls.prefix)})
    end

    private def url_mount_key(prefix : ::String) : ::String
      prefix.gsub(/\/+/, "/").strip('/')
    end

    # The routes of url list `name` when the urlconf behind `django_urls`
    # imports it from another module (`from pretix.presale.urls import
    # event_patterns`), mounted at `prefix`; nil when `name` is no such list.
    #
    # An empty list, or a name bound to something else (`router.urls`, a
    # call, `None`), is nil too, so the caller keeps its own reading of the
    # entry. `[]` means the list was already read under this prefix.
    private def imported_list_endpoints(django_urls : DjangoUrls, prefix : ::String, name : ::String) : Array(Endpoint)?
      return unless name.matches?(/\A[A-Za-z_]\w*\z/)
      file, list = (@imported_symbols[django_urls.filepath] ||= Noir::ImportGraph::Python.find_imported_symbols(@django_base_path, django_urls.filepath, urlconf_source(django_urls.filepath)))[name]? || return
      return if list.empty? || file == django_urls.filepath
      return unless urlconf_parse(file, File.dirname(file), urlconf_source(file)).assigned.has_key?(list)
      # `from .presale.urls import urlpatterns as presale_patterns`: that
      # module, read once like any included urlconf.
      if list == "urlpatterns"
        return [] of Endpoint if urlconf_include_seen?(DjangoUrls.new(prefix, file, django_urls.basepath))
      else
        return [] of Endpoint if @url_lists_in_progress.includes?({file, list})
        return [] of Endpoint unless @visited_url_lists.add?({file, list, prefix})
      end
      @url_lists_in_progress << {file, list}
      begin
        endpoints = extract_endpoints(DjangoUrls.new(prefix, file, django_urls.basepath, list))
      ensure
        @url_lists_in_progress.delete({file, list})
      end
      return if endpoints.empty?
      endpoints.each { |endpoint| append_code_path(endpoint.details, PathInfo.new(file)) }
      endpoints
    end

    # A urlconf module's parse, shared by every list read from it.
    private record UrlconfParse,
      lines : Array(::String),
      # Line indexes binding each name: `name = ...`, `name: T = ...`,
      # `name += ...`, `name.extend(...)`.
      assigned : Hash(::String, Array(Int32)),
      package_map : Hash(::String, Tuple(::String, Int32)),
      import_aliases : Hash(::String, ::String),
      app_config_refs : Hash(::String, ::String),
      drf_router_registrations : Hash(::String, Array(DjangoDrfRegistration)),
      urlpattern_lists : Hash(::String, ::String)

    ASSIGNED_NAME_RE = /\A\s*([A-Za-z_]\w*)\s*(?::[^=\n]+)?(?:\+?=|\.\s*extend\s*\()/
    @urlconf_parses = Hash(Tuple(::String, ::String), UrlconfParse).new

    private def urlconf_parse(path : ::String, url_base_path : ::String, content : ::String) : UrlconfParse
      @urlconf_parses[{@django_base_path, path}] ||= begin
        lines = content.split("\n")
        assigned = Hash(::String, Array(Int32)).new
        lines.each_with_index do |line, idx|
          if m = line.match(ASSIGNED_NAME_RE)
            (assigned[m[1]] ||= [] of Int32) << idx
          end
        end
        UrlconfParse.new(lines, assigned,
          find_imported_modules(@django_base_path, url_base_path, content),
          extract_python_import_aliases(content),
          extract_django_app_config_refs(content),
          extract_drf_router_registrations(content, path),
          extract_urlpattern_lists(content))
      end
    end

    # The routes of each term of a concatenating include, mounted at
    # `mount` under `django_urls`: an inline `[...]`, a list of this file,
    # or one it imports.
    private def concat_include_endpoints(django_urls : DjangoUrls, mount : ::String, terms : Array(::String),
                                         package_map, route_path : PathInfo, urlpattern_lists : Hash(::String, ::String),
                                         import_aliases : Hash(::String, ::String),
                                         drf_router_registrations : Hash(::String, Array(DjangoDrfRegistration))) : Array(Endpoint)
      terms.flat_map do |term|
        content = term.starts_with?('[') ? term : urlpattern_lists[term]?
        if content
          extract_local_urlpattern_endpoints(django_urls, mount, content, package_map, route_path, urlpattern_lists, import_aliases, drf_router_registrations)
        else
          imported_list_endpoints(django_urls, join_url_parts(django_urls.prefix, mount).lchop("/"), term) || [] of Endpoint
        end
      end
    end

    # The `+` terms of an `include(...)` argument that concatenates lists
    # (`include((locale_patterns + [path(...)], "presale"))`); nil for any
    # other include.
    private def include_concat_terms(view : ::String) : Array(::String)?
      open = view.index(/\binclude\s*\(/) || return
      inner = view[(view.index('(', open) || return) + 1..].strip
      inner = inner.lchop('(').strip if inner.starts_with?('(')
      first = split_python_arguments(inner).first?.try(&.strip) || return
      while first.ends_with?(')') && first.count('(') < first.count(')')
        first = first.rchop(')').strip
      end
      terms = split_python_expression_terms(first).map(&.strip).reject(&.empty?)
      return unless terms.size > 1
      terms if terms.all? { |term| term.starts_with?('[') || term.matches?(/\A[A-Za-z_]\w*\z/) }
    end

    # `path(f"{prefix}admin/login/", view)`: an f-string route interpolating
    # a module-level string reads that string, its first top-level binding
    # (the default deployment, as `path(prefix, include(...))` mounts at "").
    # A literal with any other interpolation is left as written.
    FSTRING_ROUTE_RE = /(?<![\w'"])[rR]?[fF][rR]?(['"])([^'"\n]*\{[A-Za-z_]\w*\}[^'"\n]*)\1/
    FSTRING_FIELD_RE = /\{([A-Za-z_]\w*)\}/
    MODULE_STRING_RE = /^([A-Za-z_]\w*)\s*(?::\s*str\s*)?=\s*[rR]?(['"])([^'"\n]*)\2\s*$/m
    @urlconf_sources = Hash(::String, ::String).new

    private def urlconf_source(path : ::String) : ::String
      @urlconf_sources[path] ||= begin
        content = read_file_content(path)
        if content.includes?('{') && content.matches?(FSTRING_ROUTE_RE)
          strings = Hash(::String, ::String).new
          content.scan(MODULE_STRING_RE) { |m| strings[m[1]] ||= m[3] }
          # Inside a loop or comprehension binding a field, it is the target.
          scopes = binding_scopes(content)
          content = content.gsub(FSTRING_ROUTE_RE) do |literal, m|
            fields = m[2].scan(FSTRING_FIELD_RE).map(&.[1])
            next literal unless fields.all? { |name| strings.has_key?(name) && scopes.none? { |s| s[0].includes?(m.begin(0)) && s[1].includes?(name) } }
            "#{m[1]}#{m[2].gsub(FSTRING_FIELD_RE) { |_, f| strings[f[1]] }}#{m[1]}"
          end
        end
        content
      end
    end

    # 1-based line in `content` where the list body `body` starts, or nil
    # when `body` is not a verbatim slice of it (a rewritten binding).
    private def list_start_line(content : ::String, body : ::String) : Int32?
      # `i18n_patterns(*name)` wraps a verbatim list body on its first line.
      body = body.lchop("i18n_patterns(").rchop(')') if body.starts_with?("i18n_patterns(") && !content.index(body)
      start = content.index(body) || return
      content[0, start].count('\n') + 1
    end

    # `route_path` pointed at the entry `offset` lines into the list that
    # starts at `list_line`; the bare file path when that line is unknown.
    private def route_entry_path(route_path : PathInfo, list_line : Int32?, offset : Int32) : PathInfo
      list_line ? PathInfo.new(route_path.path, list_line + offset) : route_path
    end

    private def extract_app_config_url_contents(content : ::String, urlpattern_lists : Hash(::String, ::String)) : Array(::String)
      extract_url_list_contents(content, urlpattern_lists, ["urls", "urlpatterns"])
    end

    private def extract_url_list_contents(content : ::String,
                                          urlpattern_lists : Hash(::String, ::String),
                                          list_names : Array(::String),
                                          unresolved : Array(::String)? = nil,
                                          lines : Array(::String) = content.split("\n"),
                                          candidates : Array(Int32)? = nil) : Array(::String)
      contents = [] of ::String
      # Compile once per call; interpolated regex literals inside the
      # per-line loop would be recompiled on every line.
      list_name_re = list_names.map { |name| Regex.escape(name) }.join("|")
      assign_check_re = /^\s*(?:#{list_name_re})\s*(?::[^=\n]+)?=/
      assign_capture_re = /^\s*(#{list_name_re})\s*(?::[^=\n]+)?=\s*(.+)$/m
      bindings = Hash(::String, ::String).new
      append_check_re = /^\s*(?:#{list_name_re})\s*\+=/
      append_capture_re = /^\s*(?:#{list_name_re})\s*\+=\s*(.+)$/m
      extend_check_re = /^\s*(?:#{list_name_re})\s*\.\s*extend\s*\(/
      extend_capture_re = /^\s*(?:#{list_name_re})\s*\.\s*extend\s*\((.*)\)\s*$/m

      (candidates || (0...lines.size)).each do |index|
        line = lines[index]
        if line.matches?(assign_check_re)
          logical_line = collect_python_expression(lines, index, line)
          if assignment_match = logical_line.match(assign_capture_re)
            name = assignment_match[1]
            expression = inline_previous_binding(assignment_match[2], name, bindings[name]?)
            bindings[name] = expression if expression.lstrip.starts_with?('[')
            add_urlpattern_expression_contents(contents, expression, urlpattern_lists, lines, unresolved)
          end
        elsif line.matches?(append_check_re)
          logical_line = collect_python_expression(lines, index, line)
          if append_match = logical_line.match(append_capture_re)
            add_urlpattern_expression_contents(contents, append_match[1], urlpattern_lists, lines, unresolved)
          end
        elsif line.matches?(extend_check_re)
          logical_line = collect_python_expression(lines, index, line)
          if extend_match = logical_line.match(extend_capture_re)
            add_urlpattern_expression_contents(contents, extend_match[1], urlpattern_lists, lines, unresolved)
          end
        end
      end

      contents.uniq
    end

    private def collect_python_expression(lines : Array(::String), index : Int32, line : ::String) : ::String
      pieces = [line]
      delta = python_paren_delta(line) + python_bracket_delta(line)
      line_index = index + 1
      while line_index < lines.size && delta > 0
        pieces << lines[line_index]
        delta += python_paren_delta(lines[line_index]) + python_bracket_delta(lines[line_index])
        line_index += 1
      end

      pieces.join("\n")
    end

    private def add_urlpattern_expression_contents(contents : Array(::String),
                                                   expression : ::String,
                                                   urlpattern_lists : Hash(::String, ::String),
                                                   lines : Array(::String),
                                                   unresolved : Array(::String)? = nil) : Nil
      split_python_expression_terms(expression).each do |term|
        term = term.strip
        next if term.empty? || term == "urlpatterns"

        # `reduce(add, groups)` / `sum(groups, [])` concatenates a list of
        # url lists (Read the Docs' root URLconf): each member is a list
        # name or an inline `[path(...)]`.
        if group = term.match(URL_GROUP_FLATTEN_RE)
          group_name = group[1]? || group[2]
          url_group_members(lines, group_name).each do |member|
            add_urlpattern_expression_contents(contents, member, urlpattern_lists, lines, unresolved) unless member == group_name
          end
          next
        end

        if term.matches?(/\b(?:url|path|re_path)\s*\(/)
          contents << term
          next
        end

        # `i18n_patterns(*i18n_urls)` serves the list under `{lang}/`.
        if (star = term.match(/\Ai18n_patterns\s*\(\s*\*\s*([A-Za-z_]\w*)\s*\)\z/)) &&
           (pattern_content = urlpattern_lists[star[1]]?)
          contents << "i18n_patterns(#{pattern_content})"
          next
        end

        identifier_match = term.match(/\A([A-Za-z_][A-Za-z0-9_]*)\z/)
        next unless identifier_match

        if pattern_content = urlpattern_lists[identifier_match[1]]?
          contents.concat(pattern_content.split(URL_LIST_JOIN))
        else
          unresolved.try &.<< identifier_match[1]
        end
      end
    end

    URL_GROUP_FLATTEN_RE = /\A(?:(?:functools\.)?reduce\s*\(\s*(?:operator\.)?(?:add|iadd|concat)\s*,\s*([A-Za-z_]\w*)\s*\)|sum\s*\(\s*([A-Za-z_]\w*)\s*,\s*\[\s*\]\s*\))\z/

    # The members a list of url lists collects: its `name = [a, b]` literal
    # plus every `name.append(x)`, `name.insert(i, x)`, `name += [x]` and
    # `name.extend([x])`, conditional ones included (a setting can mount them).
    # A module-level `name = [...]` rebinds the group, dropping what came
    # before. Either branch of a ternary member can be mounted.
    private def url_group_members(lines : Array(::String), name : ::String) : Array(::String)
      members = [] of ::String
      head_re = /^\s*#{Regex.escape(name)}\s*(?::[^=\n]+)?(=|\+=|\.\s*(?:append|insert|extend)\s*\()\s*(.*)$/m
      lines.each_with_index do |line, index|
        next unless line.includes?(name)
        expression = collect_python_expression(lines, index, line).split('\n').map { |piece| strip_python_comment(piece) }.join('\n')
        next unless head = expression.match(head_re)
        op, rest = head[1], head[2].strip
        members.clear if op == "=" && !line[0]?.try(&.ascii_whitespace?)
        if op.ends_with?('(')
          rest = rest.rchop(')').strip
          rest = split_python_arguments(rest)[1]?.try(&.strip) || "" if op.includes?("insert")
          unless op.includes?("extend")
            members << rest
            next
          end
        end
        next unless rest.starts_with?('[') && rest.ends_with?(']')
        split_python_arguments(rest[1...-1]).each { |part| members << part.strip unless part.strip.empty? }
      end
      members.flat_map do |member|
        (ternary = member.match(/\A(.+?)\s+if\s+.+?\s+else\s+(.+)\z/m)) ? [ternary[1].strip, ternary[2].strip] : [member]
      end
    end

    # Same rules as `split_python_arguments`, splitting on `+` instead of `,`
    # so a concatenated URL-prefix expression breaks into its terms.
    private def split_python_expression_terms(expression : ::String) : Array(::String)
      Noir::TopLevelSplit.split(expression, '+', Noir::TopLevelSplit::Rules::PYTHON)
    end

    # `x = [path(.., include(x))]` includes the *previous* binding of x, not
    # itself: inline it so the include resolves instead of recursing forever.
    private def inline_previous_binding(text : ::String, name : ::String, previous : ::String?) : ::String
      # ponytail: size cap, since a rebind that includes itself twice doubles
      # per binding (2^n); past the cap the `seen` guard just cuts the cycle.
      return text if previous.nil? || previous.bytesize > 65_536
      text.gsub(/\binclude\s*\(\s*#{Regex.escape(name)}\s*\)/) { "include(#{previous})" }
    end

    # `name = [`, `name: list[...] = [`, `name += [` and `name.extend([`.
    URL_LIST_LITERAL_RE = /^\s*([A-Za-z_][A-Za-z0-9_]*)\s*(?::[^=\n]+)?(\+?=|\.\s*extend\s*\()\s*\[/
    # `name = list(other)`, `name: T = other`, `name += other`.
    # Joins the verbatim pieces of an extended helper list; a comment line, so
    # route scanning reads through it, and split back so each piece keeps
    # its source line.
    URL_LIST_JOIN    = "\n# noir:url-list-join\n"
    URL_LIST_COPY_RE = /^\s*([A-Za-z_][A-Za-z0-9_]*)\s*(?::[^=\n]+)?(\+?=)\s*(?:list\s*\(\s*)?([A-Za-z_][A-Za-z0-9_]*)\s*\)?\s*$/

    private def extract_urlpattern_lists(content : ::String) : Hash(::String, ::String)
      pattern_lists = Hash(::String, ::String).new
      lines = content.split("\n")

      lines.each_with_index do |line, index|
        if copy = line.match(URL_LIST_COPY_RE)
          next unless other = pattern_lists[copy[3]]?
          name = copy[1]
          pattern_lists[name] = copy[2] == "+=" && (held = pattern_lists[name]?) ? "#{held}#{URL_LIST_JOIN}#{other}" : other
          next
        end
        assignment_match = line.match(URL_LIST_LITERAL_RE)
        next unless assignment_match

        pieces = [line]
        delta = python_bracket_delta(line)
        line_index = index + 1
        while line_index < lines.size && delta > 0
          pieces << lines[line_index]
          delta += python_bracket_delta(lines[line_index])
          line_index += 1
        end

        name = assignment_match[1]
        if assignment_match[2] == "="
          pattern_lists[name] = inline_previous_binding(pieces.join("\n"), name, pattern_lists[name]?)
        else
          # An extended helper list keeps what it already held.
          piece = pieces.join("\n")
          pattern_lists[name] = (held = pattern_lists[name]?) ? "#{held}#{URL_LIST_JOIN}#{piece}" : piece
        end
      end

      pattern_lists
    end

    # Attribute name → right-hand side of each `self.X = ...` an AppConfig
    # binds in `ready()`: another app config (`apps.get_app_config("x")`)
    # or a view class (`get_class("basket.views", "BasketView")`,
    # `views.BasketView`) that `get_urls` then mounts as `self.X.as_view()`.
    private def extract_django_app_config_refs(content : ::String) : Hash(::String, ::String)
      refs = Hash(::String, ::String).new
      lines = content.split("\n")
      lines.each_with_index do |line, index|
        next unless line.includes?("self.")
        assignment = line.match(/^\s*self\.([A-Za-z_][A-Za-z0-9_]*)\s*=(?!=)\s*(.+)$/) || next
        expression = python_paren_delta(line) > 0 ? collect_python_expression(lines, index, line).partition(/=\s*/)[2] : assignment[2]
        refs[assignment[1]] = expression.strip
      end
      refs
    end

    APP_CONFIG_LABEL_RE = /\bapps\.get_app_config\s*\(\s*['"]([^'"]+)['"]\s*\)/

    private def resolve_django_app_config_include_path(view : ::String,
                                                       app_config_refs : Hash(::String, ::String)) : ::String?
      if direct_match = view.match(/\bapps\.get_app_config\s*\(\s*['"]([^'"]+)['"]\s*\)\.urls\b/)
        return resolve_django_app_config_path(direct_match[1])
      end

      if self_match = view.match(/\bself\.([A-Za-z_][A-Za-z0-9_]*)\.urls\b/)
        ref_name = self_match[1]
        if label = app_config_refs[ref_name]?.try(&.match(APP_CONFIG_LABEL_RE)).try(&.[1])
          resolve_django_app_config_path(label)
        end
      end
    end

    # `self.add_view` in an AppConfig's `get_urls` → `{views file, class}`
    # through the `ready()` binding. Oscar's `get_class("basket.views",
    # "BasketAddView")` names a module by its app-relative dotted path, so
    # it resolves to the `basket/views.py` nearest the apps.py; any other
    # expression (`views.BasketAddView`) goes through the file's imports.
    # ponytail: an Oscar fork overriding the module elsewhere in the
    # tree is not preferred over the original.
    private def resolve_app_config_view_target(view : ::String, app_config_refs : Hash(::String, ::String),
                                               app_config_path : ::String, package_map) : Tuple(::String, ::String)?
      expression = app_config_refs[view.lchop?("self.") || return]? || return
      if loader = expression.match(/\bget_class\s*\(\s*['"]([\w.]+)['"]\s*,\s*['"](\w+)['"]/)
        file = get_class_module_file(loader[1], app_config_path)
        return file ? {file, loader[2]} : nil
      end
      resolve_django_view_target(expression, package_map)
    end

    # The file an Oscar loader's app-relative dotted module (`basket.views`)
    # names: `basket/views.py` or `basket/views/__init__.py`, preferring the
    # one under `near`'s directory.
    private def get_class_module_file(dotted : ::String, near : ::String) : ::String?
      near_dir = "#{File.dirname(near)}/"
      relative = dotted.gsub('.', '/')
      # Whole tree, not `@django_base_path`: the loader walks INSTALLED_APPS,
      # and the sandbox project that anchors the scan does not contain them.
      candidates = get_files_by_relative_path("#{relative}.py") + get_files_by_relative_path("#{relative}/__init__.py")
      candidates.find(&.starts_with?(near_dir)) || candidates.min_by? { |c| {c.count('/'), c} }
    end

    # Where `name` really lives when `filepath` only re-binds it at module
    # level: `X = get_class("search.views", "X")`, a `get_classes(...)`
    # tuple, or `from .catalogue import Y as X`. Nil when it is bound some
    # other way, or not at all.
    private def resolve_view_reexport(filepath : ::String, content : ::String, name : ::String) : Tuple(::String, ::String)?
      content.scan(VIEW_LOADER_BINDING_RE) do |binding|
        index = binding[1].delete("()").split(',').map(&.strip).index(name) || next
        target = binding[3].scan(/['"](\w+)['"]/)[index]?.try(&.[1]) || next
        file = get_class_module_file(binding[2], filepath) || next
        return {file, target}
      end
      if imported = Noir::ImportGraph::Python.find_imported_symbols(@django_base_path, filepath, content)[name]?
        return imported unless imported[1].empty?
        return
      end
      site = python_definition_site(filepath, name)
      site unless site.nil? || site[0] == filepath
    end

    STAR_IMPORT_RE = /^from\s+([\w.]+)\s+import\s+\*/m

    # `{file, name}` of the class or function `name` names in `file`: its
    # own declaration, else the module it re-exports it from, explicitly
    # or through `from .mod import *` (a package `__init__.py` gathering
    # its modules), a few hops deep.
    @definition_sites = Hash(Tuple(::String, ::String), Tuple(::String, ::String)?).new

    private def python_definition_site(file : ::String, name : ::String, depth = 0) : Tuple(::String, ::String)?
      key = {file, name}
      return @definition_sites[key] if @definition_sites.has_key?(key)
      @definition_sites[key] = nil # cycle guard
      @definition_sites[key] = find_definition_site(file, name, depth)
    end

    private def find_definition_site(file : ::String, name : ::String, depth : Int32) : Tuple(::String, ::String)?
      view_file = view_file_index(file)
      return {file, name} if view_file.classes.has_key?(name) || view_file.defs.has_key?(name)
      return if depth > 4
      symbols = @imported_symbols[file] ||= Noir::ImportGraph::Python.find_imported_symbols(@django_base_path, file, view_file.content)
      if target = symbols[name]?
        return if target[1].empty? || target[0] == file || !File.file?(target[0])
        return python_definition_site(target[0], target[1], depth + 1)
      end
      # The last `import *` binding the name wins, as it does in Python.
      view_file.content.scan(STAR_IMPORT_RE).reverse_each do |m|
        target = Noir::ImportGraph::Python.find_imported_symbols(@django_base_path, file, "from #{m[1]} import #{name}")[name]? || next
        next if target[1].empty? || target[0] == file || !File.file?(target[0])
        if site = python_definition_site(target[0], target[1], depth + 1)
          return site
        end
      end
      nil
    end

    # A urlconf view nothing in the tree defines. Django's own class-based
    # views (`auth_views.PasswordResetView`, `generic.RedirectView`) get
    # the verbs they accept and the reference as a location-less handler;
    # anything else stays a bare GET.
    # ponytail: the import is read one line at a time, so a parenthesised
    # multi-line `from django... import (...)` does not count.
    private def unresolved_view_endpoints(url : ::String, view : ::String, content : ::String,
                                          entry_path : PathInfo) : Array(Endpoint)
      root = view.partition('.')[0]
      name = view.rpartition('.')[2]
      # DRF's and simplejwt's token views serve POST only.
      token_view = name.matches?(DRF_TOKEN_VIEW_RE)
      methods = token_view ? ["POST"] : DJANGO_BUILTIN_VIEW_METHODS[name]?
      django_import = methods && content.each_line.any? do |line|
        statement = line.strip
        statement.starts_with?(token_view ? "from rest_framework" : "from django") &&
          statement.partition(" import ")[2].split(',').any? { |spec| spec.split(/\s+as\s+/).last.strip == root }
      end
      return [Endpoint.new(url, "GET", Details.new(entry_path))] unless methods && django_import

      methods.map do |method|
        endpoint = Endpoint.new(url, method, Details.new(entry_path))
        endpoint.handler = Handler.new(view)
        endpoint
      end
    end

    private def resolve_django_app_config_path(label : ::String) : ::String?
      cache_key = "#{@django_base_path}:#{label}"
      if cached = @django_app_config_path_cache[cache_key]?
        return cached.empty? ? nil : cached
      end

      escaped_label = Regex.escape(label)
      label_re = Regex.new("^\\s*label\\s*=\\s*[r]?['\"]#{escaped_label}['\"]")
      exact_name_re = Regex.new("^\\s*name\\s*=\\s*[r]?['\"]#{escaped_label}['\"]")
      tail_name_re = Regex.new("^\\s*name\\s*=\\s*[r]?['\"][^'\"]*\\.#{escaped_label}['\"]")

      candidates = all_files.select do |file|
        next false unless file.ends_with?(".py")
        next false if base_relative_path(file).includes?("/site-packages/")
        next false if PythonEngine.python_test_path?(file, base_path_for(file))
        base = File.basename(file)
        base == "apps.py" || base == "config.py"
      end
      candidates.sort_by! { |file| {file.ends_with?("/config.py") ? 0 : 1, file.count('/'), file} }

      candidates.each do |file|
        begin
          content = read_file_content(file)
        rescue
          next
        end

        if content.each_line.any? { |line| line.matches?(label_re) || line.matches?(exact_name_re) || line.matches?(tail_name_re) }
          @django_app_config_path_cache[cache_key] = file
          return file
        end
      end

      @django_app_config_path_cache[cache_key] = ""
      nil
    end

    private def extract_endpoints_from_django_app_config(prefix : ::String,
                                                         app_config_path : ::String,
                                                         parent_route_path : PathInfo) : Array(Endpoint)
      endpoints = [] of Endpoint
      expanded_key = "#{Noir::PathScope.expand(app_config_path)}:#{prefix}"
      return endpoints if @visited_app_config_paths.includes?(expanded_key)
      @visited_app_config_paths << expanded_key

      begin
        content = read_file_content(app_config_path)
        package_map = find_imported_modules(@django_base_path, File.dirname(app_config_path), content)
        urlpattern_lists = extract_urlpattern_lists(content)
        app_config_refs = extract_django_app_config_refs(content)
        route_path = PathInfo.new(app_config_path)

        extract_app_config_url_contents(content, urlpattern_lists).each do |pattern_content|
          extract_app_config_pattern_endpoints(prefix, pattern_content, app_config_path, package_map, urlpattern_lists, app_config_refs, route_path, parent_route_path).each do |endpoint|
            endpoints << endpoint
          end
        end
      rescue e
        logger.debug e.message
      end

      endpoints
    end

    private def extract_app_config_pattern_endpoints(prefix : ::String,
                                                     pattern_content : ::String,
                                                     current_app_config_path : ::String,
                                                     package_map,
                                                     urlpattern_lists : Hash(::String, ::String),
                                                     app_config_refs : Hash(::String, ::String),
                                                     route_path : PathInfo,
                                                     parent_route_path : PathInfo,
                                                     seen : Array(::String) = [] of ::String) : Array(Endpoint)
      if pattern_content.includes?(URL_LIST_JOIN)
        return pattern_content.split(URL_LIST_JOIN).flat_map do |piece|
          extract_app_config_pattern_endpoints(prefix, piece, current_app_config_path, package_map, urlpattern_lists,
            app_config_refs, route_path, parent_route_path, seen)
        end
      end
      endpoints = [] of Endpoint

      list_line = list_start_line(read_file_content(current_app_config_path), pattern_content)
      extract_route_mappings(pattern_content).each do |route_mapping|
        route, view, offset, verb = route_mapping
        entry_path = route_entry_path(route_path, list_line, offset)
        route = normalize_django_route(route)
        nested_prefix = join_url_parts(prefix, route).lchop("/")

        if nested_app_config_path = resolve_django_app_config_include_path(view, app_config_refs)
          extract_endpoints_from_django_app_config(nested_prefix, nested_app_config_path, entry_path).each do |endpoint|
            append_code_path(endpoint.details, parent_route_path)
            endpoints << endpoint
          end
          next
        end

        if local_patterns = extract_local_include_target(view)
          if !seen.includes?(local_patterns) && (nested_pattern_content = urlpattern_lists[local_patterns]?)
            extract_app_config_pattern_endpoints(nested_prefix, nested_pattern_content, current_app_config_path, package_map, urlpattern_lists, app_config_refs, route_path, parent_route_path, seen + [local_patterns]).each do |endpoint|
              endpoints << endpoint
            end
            next
          end
        end

        if inline_patterns = extract_inline_include_patterns(view)
          extract_app_config_pattern_endpoints(nested_prefix, inline_patterns, current_app_config_path, package_map, urlpattern_lists, app_config_refs, route_path, parent_route_path, seen).each do |endpoint|
            endpoints << endpoint
          end
          next
        end

        if imported_urlconf_path = extract_imported_include_target(view, package_map, current_app_config_path)
          new_django_urls = DjangoUrls.new(nested_prefix, imported_urlconf_path, @django_base_path)
          unless urlconf_include_seen?(new_django_urls)
            extract_endpoints(new_django_urls).each do |endpoint|
              append_code_path(endpoint.details, entry_path)
              append_code_path(endpoint.details, parent_route_path)
              endpoints << endpoint
            end
          end
          next
        end

        url = join_url_parts(prefix, route)
        if view.empty?
          endpoint = Endpoint.new(url, "GET", Details.new(entry_path))
          append_code_path(endpoint.details, parent_route_path)
          endpoints << endpoint
        else
          unfollowed_include = view.matches?(/\A(?:django\.urls\.)?include\s*\(/)
          wrapper = urlconf_auth_wrapper(view)
          view, action_map = drf_as_view_target(view, current_app_config_path)
          view = extract_wrapped_view_reference(view)
          view_target = resolve_django_view_target(view, package_map) ||
                        resolve_app_config_view_target(view, app_config_refs, current_app_config_path, package_map) ||
                        imported_view_target(current_app_config_path, view)
          if view_target
            filepath, function_or_class_name = view_target
            with_route_verb(view_endpoints(url, filepath, function_or_class_name, action_map), verb).each do |endpoint|
              append_code_path(endpoint.details, entry_path)
              append_code_path(endpoint.details, parent_route_path)
              endpoint.mark_resolution("prefix") if unfollowed_include
              endpoints << tag_urlconf_auth(endpoint, wrapper)
            end
          else
            with_route_verb(unresolved_view_endpoints(url, view, read_file_content(current_app_config_path), entry_path), verb).each do |endpoint|
              append_code_path(endpoint.details, parent_route_path)
              endpoint.mark_resolution("prefix") if unfollowed_include
              endpoints << tag_urlconf_auth(endpoint, wrapper)
            end
          end
        end
      end

      endpoints
    end

    # A view the import map leaves unresolved, by what the urlconf's
    # imports bind it to: `from app.views import X` naming a package whose
    # `__init__.py` re-exports `X` (`from .misc import *`).
    private def imported_view_target(urlconf : ::String, view : ::String) : Tuple(::String, ::String)?
      return unless view.matches?(/\A[A-Za-z_][\w.]*\z/)
      resolve_python_class(urlconf, view)
    end

    private def resolve_django_view_target(view : ::String, package_map) : Tuple(::String, ::String)?
      dotted_as_names_split = view.split(".")

      dotted_as_names_split.each_with_index do |name, index|
        if (package_map.has_key? name) && (index < dotted_as_names_split.size)
          filepath, package_type = package_map[name]
          function_or_class_name = name
          if package_type == PackageType::FILE && index + 1 < dotted_as_names_split.size
            function_or_class_name = dotted_as_names_split[index + 1]
          end

          return {filepath, function_or_class_name} if !filepath.empty? && /^[a-zA-Z_][a-zA-Z0-9_]*$/.match(function_or_class_name)
        end
      end

      nil
    end

    # Argument lists of each top-level `url|path|re_path|register(...)` call
    # in `text`. A call nested in another's arguments (an inline
    # `include([...])` body) is skipped here and read when that include is
    # expanded. Scans bytes: every delimiter is ASCII, so UTF-8 is safe and
    # each call costs one forward pass.
    # `url|path|re_path|register(`, or a project wrapper named `*_path(`
    # (Zulip's `rest_path`); group 1 is set for the wrapper.
    ROUTE_CALL_RE = /\b(?:url|path|re_path|register|([A-Za-z_]\w*_path))\s*\(/
    # `rest_path("users/me", GET=get_me, PATCH=update_me)`: the keyword
    # names the verb, its value the view serving it.
    VERB_KEYWORD_RE = /\A\s*(GET|POST|PUT|PATCH|DELETE|HEAD|OPTIONS)\s*=(?!=)\s*(.+)\z/m

    # `{args, wrapper?}` per top-level route call in `text`.
    private def route_call_args(text : ::String) : Array(Tuple(Array(::String), Bool))
      calls = [] of Tuple(Array(::String), Bool)
      bytes = text.to_slice
      pos = 0
      while call = ROUTE_CALL_RE.match_at_byte_index(text, pos)
        open = call.byte_end(0) - 1
        close = python_close_paren_byte(bytes, open)
        break unless close
        calls << {split_python_arguments(text.byte_slice(open + 1, close - open - 1)), !call[1]?.nil?}
        pos = close + 1
      end
      calls
    end

    # A wrapper route serves each verb's view for that verb only.
    private def with_route_verb(endpoints : Array(Endpoint), verb : ::String?) : Array(Endpoint)
      return endpoints unless verb
      endpoint = endpoints.find { |candidate| candidate.method == verb } || endpoints.first? || return endpoints
      endpoint.method = verb
      [endpoint]
    end

    # Byte index of the `)` closing the `(` at `open`, skipping quoted runs.
    private def python_close_paren_byte(bytes : Bytes, open : Int32) : Int32?
      depth = 0
      quote : UInt8? = nil
      escaped = false
      (open...bytes.size).each do |i|
        b = bytes[i]
        if quote
          if escaped
            escaped = false
          elsif b === '\\'
            escaped = true
          elsif b == quote
            quote = nil
          end
        elsif b === '\'' || b === '"'
          quote = b
        elsif b === '('
          depth += 1
        elsif b === ')'
          depth -= 1
          return i if depth == 0
        end
      end
      nil
    end

    # `{route, view, line offset}` per `path|re_path|url(...)` entry in
    # `content`; the offset is the entry's 0-based line within `content`,
    # for `route_entry_path` to turn into a file line.
    #
    # With `source_path` (the urlconf `content` was read from), list
    # comprehensions over a literal table are expanded first and a route
    # concatenating plain literals (`"a" + "b/"`) is read whole.
    private def extract_route_mappings(content : ::String, source_path : ::String? = nil) : Array(Tuple(::String, ::String, Int32, ::String?))
      mappings = [] of Tuple(::String, ::String, Int32, ::String?)
      # Comments go first: a commented-out `path(...)` or a `(` in a
      # trailing comment would otherwise be read as code once lines are
      # joined into one logical call.
      lines = content.split("\n").map { |line| strip_python_comment(line) }
      lines = expand_route_comprehensions(lines.join("\n"), source_path).split("\n") if source_path
      # Last line of the call just read: every top-level call on it is
      # already mapped, and a call nested in its arguments (an inline
      # `include([...])` or Channels `URLRouter([...])` body, however its
      # brackets wrap) is read when that include is expanded.
      skip_through = -1
      # `i18n_patterns(path(...), ...)` serves everything it holds under a
      # language-code segment (`/en/basket/`); `{lang}` stands for it.
      # ponytail: `prefix_default_language=False` also serves the bare path
      # for the default language; that twin is not emitted.
      i18n = content.lstrip.starts_with?("i18n_patterns")

      lines.each_with_index do |line, index|
        next if index <= skip_through
        next if line.lstrip.starts_with?("#")
        next unless line.matches?(ROUTE_CALL_RE)

        logical_line, call_end = python_paren_delta(line) > 0 ? python_call_span(lines, index, line) : {line, index}
        mapped_before = mappings.size

        # One line can hold several sibling calls (`[path('a', v), path('b', w)]`,
        # or an inline `include([...])` body), so read every top-level call.
        route_call_args(logical_line).each do |args, wrapper|
          next if args.size < 2
          # A literal route built from a loop target left unbound.
          next if source_path && args[0].matches?(COMP_LITERAL_RE) && reads_loop_target?(args[0], comprehension_env(source_path)[2])

          # A wrapper without verb keywords (`distill_path("about/", view)`)
          # reads like `path(...)`.
          verbs = wrapper ? args.compact_map(&.match(VERB_KEYWORD_RE)) : [] of Regex::MatchData
          unless verbs.empty?
            next unless route = Helper.extract_python_string(args[0])
            route = "{lang}/#{route.lchop('^')}" if i18n
            verbs.each do |keyword|
              view = keyword[2].strip
              # Zulip's `POST=(view, {"allow_anonymous_user_web"})`.
              view = split_python_arguments(view[1...-1]).first?.try(&.strip) || view if view.starts_with?('(') && view.ends_with?(')')
              mappings << {route, view, index, keyword[1]}
            end
            next
          end

          view_expr = extract_python_keyword_expression(args, "view")
          view_expr ||= args[1]?.try do |candidate|
            if keyword_view = candidate.match(/^\s*view\s*=\s*(.+)$/m)
              keyword_view[1].strip
            else
              candidate.strip
            end
          end
          view_expr ||= ""

          route = plain_literal_concat(args[0]) if source_path && split_python_expression_terms(args[0]).size > 1
          route ||= Helper.extract_python_string(args[0])
          route ||= extract_python_keyword_string(args, "route")
          route ||= extract_python_keyword_string(args, "regex")

          # A route prefix that isn't a string literal — the canonical shape is
          # a deployment sub-path pulled from settings, e.g. NetBox's root
          # urlconf, which is nothing but
          # `urlpatterns = [path(settings.BASE_PATH, include(_patterns))]`.
          # Skipping the whole entry threw away not just the prefix but every
          # route the `include()` mounts: NetBox's entire URL tree hung off
          # that one line, so the ROOT_URLCONF pass returned zero and the
          # orphan-urlconf fallback re-derived each app's routes app-relative,
          # dropping the `/api/<app>/` mount that distinguishes the REST API
          # from the web UI.
          #
          # Mounting the subtree at the empty prefix is the right recovery:
          # these settings-driven prefixes are empty in the default deployment
          # (BASE_PATH is `''` unless the operator serves NetBox under a
          # sub-path), so the paths are exactly right far more often than not,
          # and a missing leading segment is a much smaller error than a
          # missing API. The tolerance is deliberately limited to `include()`
          # views: for a leaf `path(some_var, view)` there is no subtree to
          # rescue, and guessing `/` for it would invent an endpoint.
          route ||= "" if view_expr.matches?(/\binclude\s*\(/)
          next unless route

          # Only `^` goes: `normalize_django_route` still reads the `$`.
          route = "{lang}/#{route.lchop('^')}" if i18n
          mappings << {route, view_expr, index, nil}
        end

        skip_through = call_end if mappings.size > mapped_before
      end

      mappings
    end

    # `[path(f"{name}/", view) for name, view in SECTIONS.items()]`: Django
    # runs the comprehension, so each entry of a literal table is one route,
    # its targets bound in the route and the view. A route reading a loop
    # target Noir cannot evaluate (an imported or local table, `%`,
    # `.format`, a subscripted list) is dropped, never read as `/{name}/`.
    COMP_TARGETS_RE    = /\A\(?\s*([A-Za-z_]\w*(?:\s*,\s*[A-Za-z_]\w*)*)\s*,?\s*\)?\z/
    COMP_STRING_RE     = /\A(?:'([^'"\\\n{}]*)'|"([^'"\\\n{}]*)")\z/
    COMP_ITEM_RE       = /\A(?:'[^'"\\\n{}]*'|"[^'"\\\n{}]*"|[A-Za-z_][\w.]*|\d+)\z/
    COMP_LITERAL_RE    = /(?<![\w'"])([rRuUfF]{0,2})(?:'((?:[^'\\\n]|\\.)*)'|"((?:[^"\\\n]|\\.)*)")/
    COMP_PLAIN_RE      = /\A\s*[rRuU]?(?:'([^'\n]*)'|"([^"\n]*)")/
    COMP_FILTER_RE     = /\A\s*([A-Za-z_]\w*)\s+(==|!=|not\s+in|in)\s+(.+?)\s*\z/m
    COMP_ROUTE_CALL_RE = /\A(?:url|path|re_path)\s*\(/
    COMP_RANGE_CAP     = 64
    @comprehension_envs = Hash(::String, Tuple(Hash(::String, ::String), Array(::String), Set(::String))).new

    # The string a `+` / implicit concatenation of plain (non-f) literals
    # spells, else nil.
    private def plain_literal_concat(expression : ::String) : ::String?
      value = ""
      split_python_expression_terms(expression).each do |term|
        rest = term.strip
        return unless piece = rest.match(COMP_PLAIN_RE)
        while piece
          value += piece[1]? || piece[2]
          rest = rest[piece[0].size..]
          piece = rest.match(COMP_PLAIN_RE)
        end
        return unless rest.blank?
      end
      value
    end

    # `text` with each list comprehension of route calls replaced by its
    # entries (or by `[]`), keeping its line count.
    private def expand_route_comprehensions(text : ::String, path : ::String) : ::String
      return text unless text.matches?(/\bfor\b/)
      chars = text.chars
      String.build do |io|
        i = 0
        quote : Char? = nil
        while i < chars.size
          ch = chars[i]
          if quote
            if ch == '\\' && i + 1 < chars.size
              io << ch
              i += 1
              ch = chars[i]
            elsif ch == quote
              quote = nil
            end
          elsif ch == '\'' || ch == '"'
            quote = ch
          elsif (ch == '[' || ch == '(') && list_head?(chars, i) && (close = comprehension_scan(chars, i)[1]) &&
                ",)]+".includes?(chars[skip_space(chars, close + 1, 1)]? || ',') &&
                (replacement = comprehension_replacement(chars[i + 1...close].join, path))
            io << ch << replacement << chars[close] << "\n" * chars[i..close].count('\n')
            i = close + 1
            next
          end
          io << ch
          i += 1
        end
      end
    end

    # Depth-0 `for`/`in`/`if`/`async`/`lambda` words of the bracket opened
    # at `open` (offsets inside it), or of all of `chars` when `open` is
    # nil, and the index of that bracket's close.
    private def comprehension_scan(chars : Array(Char), open : Int32?) : Tuple(Array(Tuple(Int32, ::String)), Int32?)
      words = [] of Tuple(Int32, ::String)
      depth = open ? 0 : 1
      quote : Char? = nil
      i = open || 0
      while i < chars.size
        ch = chars[i]
        if quote
          if ch == '\\'
            i += 1
          elsif ch == quote
            quote = nil
          end
        elsif ch == '\'' || ch == '"'
          quote = ch
        elsif "([{".includes?(ch)
          depth += 1
        elsif ")]}".includes?(ch)
          depth -= 1
          return {words, i} if depth == 0
        elsif depth == 1 && (ch.ascii_letter? || ch == '_') && (i == 0 || !(chars[i - 1].ascii_alphanumeric? || chars[i - 1] == '_'))
          j = i
          while j < chars.size && (chars[j].ascii_alphanumeric? || chars[j] == '_')
            j += 1
          end
          word = chars[i...j].join
          words << {open ? i - open - 1 : i, word} if {"for", "in", "if", "async", "lambda"}.includes?(word)
          i = j
          next
        end
        i += 1
      end
      {words, nil}
    end

    # Whether the bracket at `open` starts a list Django receives whole (a
    # list, or a generator `list()`/`tuple()` consumes) rather than one a
    # ternary picks or a call's own parentheses; the caller checks that
    # nothing subscripts or compares it.
    private def list_head?(chars : Array(Char), open : Int32) : Bool
      before = skip_space(chars, open - 1, -1)
      if chars[open] == '('
        word = before
        while word >= 0 && (chars[word].ascii_alphanumeric? || chars[word] == '_')
          word -= 1
        end
        return false unless before >= 0 && {"list", "tuple"}.includes?(chars[word + 1..before].join)
        before = skip_space(chars, word, -1)
      end
      before < 0 || "([,=+*".includes?(chars[before])
    end

    private def skip_space(chars : Array(Char), at : Int32, step : Int32) : Int32
      while at >= 0 && at < chars.size && chars[at].whitespace?
        at += step
      end
      at
    end

    # The entries `e1, e2` of a comprehension of route calls over a literal
    # table, nil for any other bracket.
    private def comprehension_replacement(inner : ::String, path : ::String) : ::String?
      words = comprehension_scan(inner.chars, nil)[0]
      fors = words.select { |word| word[1] == "for" }
      return if fors.empty?
      element = inner[0...fors[0][0]].strip.gsub('\n', ' ')
      return unless element.matches?(COMP_ROUTE_CALL_RE)
      comprehension_entries(inner, words, fors, element, path).try(&.join(", "))
    end

    # Whether a route expression reads one of the file's loop targets (a
    # bare name or an f-string field) that was not bound to a literal.
    private def reads_loop_target?(expression : ::String, targets : Set(::String)) : Bool
      names = [] of ::String
      rest = expression.gsub(COMP_LITERAL_RE) do |_, m|
        names.concat((m[2]? || m[3]).scan(/(?<!\{)\{([A-Za-z_]\w*)/).map(&.[1])) if m[1].downcase.includes?('f')
        " "
      end
      # A call (`_("about/")`) is not read as its name.
      names.concat(rest.scan(COMP_NAME_RE).reject { |m| rest[m.end(0)..].lstrip.starts_with?('(') }.map(&.[1]))
      names.any? { |name| targets.includes?(name) }
    end

    # Char spans of `content` in which a `for` binds names, with those
    # names: a comprehension's brackets and a `for` statement's body.
    private def binding_scopes(content : ::String) : Array(Tuple(Range(Int32, Int32), Array(::String)))
      scopes = [] of Tuple(Range(Int32, Int32), Array(::String))
      targets = ->(at : Int32) { content.match(/\Gfor\s+([\w\s,()\[\]]+?)\s+in\b/, at).try(&.[1].split(/[\s,()\[\]]+/).reject(&.empty?)) || [] of ::String }
      starts = [0]
      content.each_char_with_index { |char, k| starts << k + 1 if char == '\n' }
      lines = content.split('\n')
      lines.each_with_index do |line, idx|
        next unless head = line.match(/\A[ \t]*(?:async[ \t]+)?for\b/)
        last = idx
        ((idx + 1)...lines.size).each do |j|
          next if lines[j].blank?
          break unless lines[j].size - lines[j].lstrip.size > line.size - line.lstrip.size
          last = j
        end
        scopes << {starts[idx]..(starts[last] + lines[last].size), targets.call(starts[idx] + head[0].size - 3)}
      end
      chars = content.chars
      stack = [] of Tuple(Int32, Array(::String))
      quote : Char? = nil
      i = 0
      while i < chars.size
        ch = chars[i]
        if quote
          i += 1 if ch == '\\'
          quote = nil if ch == quote
        elsif ch == '#'
          i = (content.index('\n', i) || chars.size) - 1
        elsif ch == '\'' || ch == '"'
          quote = ch
        elsif "([{".includes?(ch)
          stack << {i, [] of ::String}
        elsif ")]}".includes?(ch)
          if (open = stack.pop?) && !open[1].empty?
            scopes << {open[0]..i, open[1]}
          end
        elsif ch == 'f' && !stack.empty? && (i == 0 || !(chars[i - 1].ascii_alphanumeric? || chars[i - 1] == '_'))
          stack.last[1].concat(targets.call(i))
        end
        i += 1
      end
      scopes
    end

    private def comprehension_entries(inner : ::String, words : Array(Tuple(Int32, ::String)), fors : Array(Tuple(Int32, ::String)),
                                      element : ::String, path : ::String) : Array(::String)?
      # One `for`, no nested comprehension, lambda or conditional entry, at
      # most one `if` filter.
      return if fors.size > 1 || words.any? { |word| word[1] == "async" || word[1] == "lambda" || (word[1] == "if" && word[0] < fors[0][0]) }
      return if element.gsub(COMP_LITERAL_RE, "\"\"").matches?(/\bfor\b/)
      in_word = words.find { |word| word[1] == "in" && word[0] > fors[0][0] } || return
      ifs = words.select { |word| word[1] == "if" && word[0] > in_word[0] }
      return if ifs.size > 1
      targets = inner[fors[0][0] + 3...in_word[0]].strip.match(COMP_TARGETS_RE).try(&.[1].split(',').map(&.strip)) || return
      return if targets.uniq.size != targets.size
      table = comprehension_table(inner[in_word[0] + 2...(ifs.first?.try(&.[0]) || inner.size)], targets.size, path) || return
      condition = ifs.first?.try { |word| inner[word[0] + 2..] }
      strings = comprehension_env(path)[0]
      table.compact_map do |entry|
        binding = targets.zip(entry).to_h
        if condition
          keep = comprehension_filter(condition, binding)
          return if keep.nil?
          next unless keep
        end
        bound = bind_comprehension_entry(element, binding, strings)
        route = comprehension_route_arg(bound) || return
        return unless plain_literal_concat(route)
        bound
      end
    end

    # The route argument of a `path(...)` call: `route=`/`regex=`, else the first.
    private def comprehension_route_arg(call : ::String) : ::String?
      args = route_call_args(call).first?.try(&.[0]) || return
      keyword = args.find(&.matches?(/\A\s*(?:route|regex)\s*=(?!=)/))
      keyword ? keyword.sub(/\A\s*\w+\s*=/, "") : args[0]?
    end

    COMP_NAME_RE = /(?<![\w.])([A-Za-z_]\w*)\b(?!\s*=(?!=))/

    # `element` with its targets bound: f-string fields read the entry's
    # string (or a module-level string), and a bare target is replaced by
    # the entry's text (`views.docs`). A field it cannot read stays an
    # f-string, which the caller rejects as a route.
    private def bind_comprehension_entry(element : ::String, binding : Hash(::String, ::String),
                                         strings : Hash(::String, ::String)) : ::String
      String.build do |io|
        pos = 0
        while literal = COMP_LITERAL_RE.match(element, pos)
          io << element[pos...literal.begin(0)].gsub(COMP_NAME_RE) { |word, m| binding[m[1]]? || word }
          io << bind_fstring(literal, binding, strings)
          pos = literal.end(0)
        end
        io << element[pos..].gsub(COMP_NAME_RE) { |word, m| binding[m[1]]? || word }
      end
    end

    private def bind_fstring(literal : Regex::MatchData, binding : Hash(::String, ::String),
                             strings : Hash(::String, ::String)) : ::String
      prefix = literal[1].downcase
      return literal[0] unless prefix.includes?('f')
      quote = literal[2]? ? '\'' : '"'
      bound = true
      value = (literal[2]? || literal[3]).gsub(/\{\{|\}\}|\{([^{}]*)\}/) do |field, m|
        next field[0].to_s unless name = m[1]?
        text = binding.has_key?(name) ? comprehension_string(binding[name]) : strings[name]?
        bound = false unless text
        text || field
      end
      bound ? "#{prefix.includes?('r') ? "r" : ""}#{quote}#{value}#{quote}" : literal[0]
    end

    # The text a bound entry spells in an f-string: a string literal's
    # value or a `range()` integer.
    private def comprehension_string(item : ::String) : ::String?
      return item if item.matches?(/\A\d+\z/)
      item.match(COMP_STRING_RE).try { |m| m[1]? || m[2] }
    end

    # `target ==|!=|in|not in <string literal(s)>`: whether the entry is
    # kept; nil for any other condition.
    private def comprehension_filter(condition : ::String, binding : Hash(::String, ::String)) : Bool?
      m = condition.match(COMP_FILTER_RE) || return
      value = binding[m[1]]?.try(&.match(COMP_STRING_RE)).try { |s| s[1]? || s[2] } || return
      operator, rhs = m[2].gsub(/\s+/, " "), m[3]
      if operator == "==" || operator == "!="
        literal = rhs.match(COMP_STRING_RE) || return
        return (value == (literal[1]? || literal[2])) == (operator == "==")
      end
      return unless rhs.matches?(/\A[\[({].*[\])}]\z/m)
      members = split_python_arguments(rhs[1...-1]).map(&.strip).reject(&.empty?).map do |member|
        member.match(COMP_STRING_RE).try { |s| s[1]? || s[2] } || return
      end
      members.includes?(value) == (operator == "in")
    end

    # One entry (its `arity` item texts) per element of the iterable: a
    # literal or a module-level table, a dict through `.items()`/`.keys()`/
    # `.values()`, or `range(<int>)`. Nil when any element is not a plain
    # string, (dotted) name or integer.
    private def comprehension_table(iterable : ::String, arity : Int32, path : ::String) : Array(Array(::String))?
      iterable = iterable.strip
      if range = iterable.match(/\Arange\s*\(\s*(\d+)\s*\)\z/)
        count = range[1].to_i
        return if count > COMP_RANGE_CAP || arity != 1
        return (0...count).map { |i| [i.to_s] }
      end
      view = nil
      if method = iterable.match(/\A(.+?)\s*\.\s*(items|keys|values)\s*\(\s*\)\z/m)
        iterable, view = method[1].strip, method[2]
      end
      literal = iterable.matches?(/\A[A-Za-z_]\w*\z/) ? module_literal_table(path, iterable) : iterable
      return unless literal && literal.size >= 2
      open, close, body = literal[0], literal[-1], literal[1...-1]
      items = split_python_arguments(body).map(&.strip)
      items.pop if items.size > 1 && items.last.empty?
      return if items.any?(&.empty?)
      entries = if open == '{' && close == '}'
                  pairs = items.map do |item|
                    pair = item.match(/\A('[^'"\\\n{}]*'|"[^'"\\\n{}]*")\s*:\s*(.+)\z/m) || return
                    [pair[1], pair[2].strip]
                  end
                  return if pairs.uniq(&.[0]).size != pairs.size
                  case view
                  when "items"  then pairs
                  when "values" then pairs.map { |pair| [pair[1]] }
                  else               pairs.map { |pair| [pair[0]] }
                  end
                elsif !view && ((open == '[' && close == ']') || (open == '(' && close == ')'))
                  # `("a")` is a parenthesised string, not a tuple.
                  return if open == '(' && items.size == 1 && !body.rstrip.ends_with?(',')
                  items.map do |item|
                    next [item] unless item.matches?(/\A[\[(].*[\])]\z/m)
                    parts = split_python_arguments(item[1...-1]).map(&.strip)
                    parts.pop if parts.size > 1 && parts.last.empty?
                    parts
                  end
                else
                  return
                end
      entries if entries.all? { |entry| entry.size == arity && entry.all?(&.matches?(COMP_ITEM_RE)) }
    end

    # The literal a module-level `name` is bound to, when that is its only
    # binding and every other line naming it reads it as `in name[.items()]`.
    private def module_literal_table(path : ::String, name : ::String) : ::String?
      lines = comprehension_env(path)[1]
      word = /\b#{name}\b/
      binding_re = /\A#{name}[ \t]*(?::[^=\n]*)?=(?!=)[ \t]*(?=[\[({])/
      read_re = /\bin\s+#{name}\b(?:\s*\.\s*(?:items|keys|values)\s*\(\s*\))?/
      span = nil
      lines.each_with_index do |line, idx|
        next if (span && idx <= span[1]) || !line.matches?(word) || line.lstrip.starts_with?('#')
        if span.nil? && line.matches?(binding_re)
          last = idx
          depth = 0
          (idx...lines.size).each do |j|
            depth += python_paren_delta(lines[j]) + python_bracket_delta(lines[j]) + python_delimiter_delta(lines[j], '{', '}')
            last = j
            break if depth <= 0
          end
          span = {idx, last}
        elsif line.gsub(read_re, "").matches?(word)
          return
        end
      end
      span.try { |s| (s[0]..s[1]).map { |i| strip_python_comment(lines[i]).strip }.join(' ').sub(binding_re, "").strip }
    end

    private def comprehension_env(path : ::String) : Tuple(Hash(::String, ::String), Array(::String), Set(::String))
      @comprehension_envs[path] ||= begin
        source = urlconf_source(path)
        strings = Hash(::String, ::String).new
        source.scan(MODULE_STRING_RE) { |m| strings[m[1]] ||= m[3] }
        {strings, source.split("\n"), binding_scopes(read_file_content(path)).flat_map(&.[1]).to_set}
      end
    end

    private def normalize_django_route(route : ::String) : ::String
      normalized = Noir::URLPath.strip_regex_anchors(route)
      normalized = normalize_django_named_regex_groups(normalized)
      # `logo(?:/{filename})?` — an optional non-capturing segment is one of
      # the paths the pattern matches; keep its text like `/?` keeps `/`.
      normalized = normalized.gsub(/\(\?:([^()|]*)\)\??/, "\\1") if normalized.includes?("(?:")
      normalized = strip_django_optional_quantifiers(normalized)
      # `^api/tags/?$` matches `/api/tags` and `/api/tags/`; report the
      # shorter one so it merges with a spec's `/api/tags`. Only a `$`-anchored
      # (leaf) pattern: an include prefix is concatenated with its children.
      route.ends_with?("/?$") ? normalized.rchop('/') : normalized
    end

    # `re_path(r'^tags/?$')` is the Django idiom for "trailing slash
    # optional", and `?` there is a regex quantifier on the preceding `/`,
    # not a character of the path. Carried through, it lands in the URL as
    # the query delimiter: `/tags/?` rendered with query params came out as
    # `/tags/??q=&page=`, so the first parameter reached the server named
    # `?q`. The anchors, the named groups and the `\.` escapes of a
    # `re_path` pattern are already translated out; this finishes the job
    # for the one quantifier that changes what the URL means.
    #
    # Only quantifiers whose target is a path token this method can keep
    # are dropped: `/?` keeps the slash (one of the two paths the pattern
    # matches), and `{name}?` keeps the parameter, since noir's URL shape
    # has no way to spell an optional segment. A `?` anywhere else belongs
    # to regex syntax the normalizer does not claim to translate (`(?:`,
    # `(?P<`, a lazy `+?`) and is left alone.
    private def strip_django_optional_quantifiers(route : ::String) : ::String
      return route unless route.includes?('?')

      String.build do |io|
        index = 0
        while index < route.size
          ch = route[index]
          if ch == '?' && index > 0 && optional_quantifier_target?(route[index - 1])
            index += 1
            next
          end
          io << ch
          index += 1
        end
      end
    end

    private def optional_quantifier_target?(previous : Char) : Bool
      previous == '/' || previous == '}'
    end

    private def normalize_django_named_regex_groups(route : ::String) : ::String
      normalized = String.build do |io|
        index = 0
        while index < route.size
          if route.byte_slice(index, 4) == "(?P<"
            name_start = index + 4
            name_end = route.index('>', name_start)
            unless name_end
              io << route[index]
              index += 1
              next
            end

            name = route[name_start...name_end]
            if name.matches?(/^[A-Za-z_][A-Za-z0-9_]*$/)
              group_end = django_named_group_end(route, name_end + 1)
              if group_end
                # `(?P<path>.*)` matches across `/`: the rest of the path,
                # not one segment.
                rest = route[(name_end + 1)...group_end].matches?(/\A\.[*+]\??\z/)
                io << (rest ? "{*#{name}}" : "{#{name}}")
                index = group_end + 1
                next
              end
            end
          end

          io << route[index]
          index += 1
        end
      end
      normalized
    end

    private def django_named_group_end(route : ::String, start_index : Int32) : Int32?
      depth = 1
      index = start_index
      in_char_class = false
      escaped = false

      while index < route.size
        ch = route[index]
        if escaped
          escaped = false
        elsif ch == '\\'
          escaped = true
        elsif in_char_class
          in_char_class = false if ch == ']'
        elsif ch == '['
          in_char_class = true
        elsif ch == '('
          depth += 1
        elsif ch == ')'
          depth -= 1
          return index if depth == 0
        end
        index += 1
      end

      nil
    end

    # Local name -> imported name for every `from … import …` name. Read
    # through the import graph's statement walker so a parenthesised or
    # `\`-continued name list binds the same names the package map does.
    private def extract_python_import_aliases(content : ::String) : Hash(::String, ::String)
      aliases = Hash(::String, ::String).new
      Noir::ImportGraph::Python.each_import_statement(content) do |from_import, names|
        next if from_import.empty?
        names.split(',').each do |import_expr|
          import_expr = import_expr.strip
          if alias_match = import_expr.match(/\A([A-Za-z_][A-Za-z0-9_]*)\s+as\s+([A-Za-z_][A-Za-z0-9_]*)\z/)
            aliases[alias_match[2]] = alias_match[1]
          elsif import_expr.matches?(/\A[A-Za-z_][A-Za-z0-9_]*\z/)
            aliases[import_expr] = import_expr
          end
        end
      end
      aliases
    end

    private def extract_drf_router_registrations(content : ::String, file : ::String) : Hash(::String, Array(DjangoDrfRegistration))
      registrations = Hash(::String, Array(DjangoDrfRegistration)).new do |hash, key|
        hash[key] = [] of DjangoDrfRegistration
      end
      # `DefaultRouter(trailing_slash=False)` drops the `/` DRF appends to
      # every route it builds.
      slashless = Set(::String).new
      content.scan(DRF_SLASHLESS_ROUTER_RE) { |match| slashless << match[1] }
      lines = content.split("\n")
      # drf-extensions' NestedRouterMixin: `projects = router.register(...)`
      # returns an item whose `.register(prefix, ..., parents_query_lookups=
      # [...])` routes under the parent, on the root router:
      # `projects/(?P<parent_lookup_project__slug>[^/.]+)/versions`.
      # Item name -> {root router, own prefix, parent item}.
      nested_items = Hash(::String, Tuple(::String, ::String, ::String?)).new

      unread_items = Set(::String).new
      lines.each_with_index do |line, index|
        next if line.lstrip.starts_with?("#")
        next unless line.includes?(".register(")

        logical_line = python_paren_delta(line) > 0 ? join_until_python_call_closes(lines, index, line) : line
        register_match = logical_line.match(/\b([A-Za-z_][A-Za-z0-9_]*)\.register\s*\((.*)\)/m)
        next unless register_match

        args = split_python_arguments(register_match[2])
        next if args.empty?

        prefix, unread = Helper.python_string_with_status(args[0])
        if prefix.nil? && (expression = extract_python_keyword_expression(args, "prefix"))
          prefix, unread = Helper.python_string_with_status(expression)
        end
        next unless prefix

        view_ref = extract_python_keyword_expression(args, "viewset") || args[1]?.try(&.strip)
        next unless view_ref
        view_ref = clean_python_reference(view_ref)
        next if view_ref.empty?

        receiver = register_match[1]
        router = receiver
        route_prefix = prefix
        if item = nested_items[receiver]?
          unread ||= unread_items.includes?(receiver)
          router = item[0]
          lookups = (extract_python_keyword_expression(args, "parents_query_lookups") || "").scan(/[rf]?['"]([^'"]+)['"]/).map(&.[1])
          route_prefix = nested_drf_prefix(nested_items, receiver, lookups, prefix)
        end
        if (assigned = logical_line.match(DRF_REGISTER_ASSIGN_RE)) && assigned[2] == receiver
          unread ? unread_items.add(assigned[1]) : unread_items.delete(assigned[1])
          nested_items[assigned[1]] = {router, prefix, nested_items.has_key?(receiver) ? receiver : nil}
        end

        registration = DjangoDrfRegistration.new(route_prefix, view_ref, !slashless.includes?(router), unread)
        registration.extra_routes = drf_router_extra_routes(content, file, router)
        registrations[router] << registration
      end

      registrations
    end

    DRF_REGISTER_ASSIGN_RE = /\A\s*([A-Za-z_]\w*)\s*=\s*([A-Za-z_]\w*)\s*\.\s*register\s*\(/

    # NestedRegistryItem.get_prefix: each item up the chain contributes
    # `<its prefix>/(?P<parent_lookup_<lookup>>[^/.]+)/`, the innermost
    # lookup for the nearest parent.
    private def nested_drf_prefix(items : Hash(::String, Tuple(::String, ::String, ::String?)),
                                  item_name : ::String, lookups : Array(::String), prefix : ::String) : ::String
      parent_prefix = ""
      current = item_name
      i = lookups.size - 1
      while current && (item = items[current]?)
        lookup = lookups[i]? || "pk"
        parent_prefix = "#{item[1]}/(?P<parent_lookup_#{lookup}>[^/.]+)/#{parent_prefix}"
        i -= 1
        current = item[2]
      end
      "#{parent_prefix}#{prefix}".strip('/')
    end

    # Verbs a project router class adds to DRF's own route table, as
    # `{detail?, verb, viewset method}`: NetBox-style bulk operations,
    # `self.routes[0].mapping.update({"put": "bulk_update"})`. Index 0 of
    # `SimpleRouter.routes` is the list route, 2 the detail route.
    DRF_ROUTE_MAPPING_UPDATE_RE = /\broutes\s*\[\s*([02])\s*\]\s*\.\s*mapping\s*\.\s*update\s*\(\s*\{([^}]*)\}/
    DRF_ROUTE_MAPPING_SET_RE    = /\broutes\s*\[\s*([02])\s*\]\s*\.\s*mapping\s*\[\s*['"](\w+)['"]\s*\]\s*=\s*['"](\w+)['"]/

    private def drf_router_extra_routes(content : ::String, file : ::String, router : ::String) : Array(Tuple(Bool, ::String, ::String))
      routes = [] of Tuple(Bool, ::String, ::String)
      assignment = content.match(/^[ \t]*#{Regex.escape(router)}[ \t]*(?::[^=\n]+)?=[ \t]*([A-Za-z_][\w.]*)[ \t]*\(/m) || return routes
      target = resolve_python_class(file, assignment[1]) || return routes
      drf_class_chain(target[0], target[1]).each do |klass|
        klass.codeblock.scan(DRF_ROUTE_MAPPING_UPDATE_RE) do |m|
          m[2].scan(/['"](\w+)['"]\s*:\s*['"](\w+)['"]/) { |pair| routes << {m[1] == "2", pair[1].upcase, pair[2]} }
        end
        klass.codeblock.scan(DRF_ROUTE_MAPPING_SET_RE) { |m| routes << {m[1] == "2", m[2].upcase, m[3]} }
      end
      routes
    end

    private def extract_drf_router_include_target(view : ::String) : ::String?
      include_match = view.match(/\binclude\s*\(\s*(?:\(\s*)?([A-Za-z_][A-Za-z0-9_]*)\.urls\b/)
      include_match ? include_match[1] : nil
    end

    private def extract_local_include_target(view : ::String) : ::String?
      include_match = view.match(/\binclude\s*\(\s*(?:\(\s*)?([A-Za-z_][A-Za-z0-9_]*)\b/)
      return unless include_match
      return if view.includes?("#{include_match[1]}.urls")

      include_match[1]
    end

    private def extract_inline_include_patterns(view : ::String) : ::String?
      # `include([...])`, or the `include(([...], "app_name"))` tuple form.
      include_match = view.match(/\binclude\s*\(\s*(?:\(\s*)?(\[[\s\S]*\])\s*(?:,\s*namespace\s*=|\))?/m)
      include_match ? include_match[1] : nil
    end

    # Resolve `include("app.sub.urls")` — the dotted-module form — against
    # the project root, returning the urlconf file it names: a module
    # (`app/sub/urls.py`) or a package (`app/sub/urls/__init__.py`).
    private def resolve_dotted_include_target(view : ::String) : ::String?
      view.scan(REGEX_INCLUDE_URLS) do |match|
        next if match.size != 2
        if file = django_module_file(match[1])
          return file
        end
      end

      nil
    end

    private def extract_imported_include_target(view : ::String, package_map, urlconf_path : ::String) : ::String?
      include_match = view.match(/\binclude\s*\(\s*(?:\(\s*)?([A-Za-z_][A-Za-z0-9_]*)\b/)
      return unless include_match

      # `include((pretix.control.urls, "control"))` after `import
      # pretix.control.urls`: the module that dotted name binds.
      if (dotted = view.match(/\binclude\s*\(\s*(?:\(\s*)?([A-Za-z_]\w*(?:\.[A-Za-z_]\w*)+)\s*[,)]/)) &&
         (target = (@imported_symbols[urlconf_path] ||= Noir::ImportGraph::Python.find_imported_symbols(@django_base_path, urlconf_path, read_file_content(urlconf_path)))[dotted[1]]?) &&
         target[1].empty? && File.file?(target[0])
        return target[0]
      end

      target_name = include_match[1]
      return imported_module_urls(target_name, urlconf_path) if view.includes?("#{target_name}.urls")
      imported = package_map[target_name]?
      return unless imported

      filepath, package_type = imported
      return unless package_type == PackageType::FILE
      return unless File.exists?(filepath)

      filepath
    end

    # `include(shop.urls)` after `import shop.urls` (or `import shop`): the
    # `shop/urls.py` urlconf. `X.urls` is otherwise a DRF router's url list,
    # which is never an imported module, so this resolves nothing for it.
    private def imported_module_urls(name : ::String, urlconf_path : ::String) : ::String?
      symbols = Noir::ImportGraph::Python.find_imported_symbols(@django_base_path, urlconf_path, read_file_content(urlconf_path))
      if (target = symbols["#{name}.urls"]?) && target[1].empty?
        return target[0]
      end
      module_file, attr = symbols[name]? || return
      return unless attr.empty? && File.basename(module_file) == "__init__.py"
      dir = File.dirname(module_file)
      {File.join(dir, "urls.py"), File.join(dir, "urls", "__init__.py")}.find { |candidate| File.file?(candidate) }
    end

    private def extract_local_urlpattern_endpoints(django_urls : DjangoUrls,
                                                   mount_route : ::String,
                                                   pattern_content : ::String,
                                                   package_map,
                                                   route_path : PathInfo,
                                                   urlpattern_lists : Hash(::String, ::String),
                                                   import_aliases : Hash(::String, ::String),
                                                   drf_router_registrations : Hash(::String, Array(DjangoDrfRegistration)),
                                                   seen : Array(::String) = [] of ::String) : Array(Endpoint)
      if pattern_content.includes?(URL_LIST_JOIN)
        return pattern_content.split(URL_LIST_JOIN).flat_map do |piece|
          extract_local_urlpattern_endpoints(django_urls, mount_route, piece, package_map, route_path, urlpattern_lists,
            import_aliases, drf_router_registrations, seen)
        end
      end
      endpoints = [] of Endpoint

      list_line = list_start_line(urlconf_source(django_urls.filepath), pattern_content)
      splatted_router_names(pattern_content).each do |router_name|
        endpoints.concat extract_drf_router_endpoints_for_router(django_urls, mount_route, router_name, drf_router_registrations,
          package_map, import_aliases, route_path)
      end
      extract_route_mappings(pattern_content, django_urls.filepath).each do |route_mapping|
        route, view, offset, verb = route_mapping
        entry_path = route_entry_path(route_path, list_line, offset)
        route = normalize_django_route(route)
        nested_mount = join_url_parts(mount_route, route).lchop("/")

        if registered = registry_include_endpoints(django_urls.filepath, join_url_parts(django_urls.prefix, mount_route, route), view)
          registered.each do |endpoint|
            append_code_path(endpoint.details, entry_path)
            endpoints << endpoint
          end
          next
        end

        # `include("app.urls")` — the dotted-module form. `extract_endpoints`
        # has always followed it, but this sibling loop (a urlpatterns list
        # held in a local variable rather than assigned to `urlpatterns`) did
        # not, so a project that assembles its routes in a `_patterns` list
        # lost every app it mounts that way: the dotted include fell through
        # to view resolution and emitted a bare GET on the mount point
        # instead of the app's routes.
        if dotted_urlconf_path = resolve_dotted_include_target(view)
          new_django_urls = DjangoUrls.new(join_url_parts(django_urls.prefix, nested_mount).lchop("/"), dotted_urlconf_path, django_urls.basepath)
          unless urlconf_include_seen?(new_django_urls)
            extract_endpoints(new_django_urls).each do |endpoint|
              append_code_path(endpoint.details, PathInfo.new(dotted_urlconf_path))
              endpoints << endpoint
            end
          end
          next
        end

        if local_patterns = extract_local_include_target(view)
          if !seen.includes?(local_patterns) && (nested_pattern_content = urlpattern_lists[local_patterns]?)
            extract_local_urlpattern_endpoints(django_urls, nested_mount, nested_pattern_content, package_map, route_path, urlpattern_lists, import_aliases, drf_router_registrations, seen + [local_patterns]).each do |endpoint|
              endpoints << endpoint
            end
            next
          end
        end

        if inline_patterns = extract_inline_include_patterns(view)
          extract_local_urlpattern_endpoints(django_urls, nested_mount, inline_patterns, package_map, route_path, urlpattern_lists, import_aliases, drf_router_registrations, seen).each do |endpoint|
            endpoints << endpoint
          end
          next
        end

        if terms = include_concat_terms(view)
          endpoints.concat(concat_include_endpoints(django_urls, nested_mount, terms, package_map, route_path, urlpattern_lists, import_aliases, drf_router_registrations))
          next
        end

        if (list_name = extract_local_include_target(view)) && !urlpattern_lists.has_key?(list_name) &&
           (imported = imported_list_endpoints(django_urls, join_url_parts(django_urls.prefix, nested_mount).lchop("/"), list_name))
          endpoints.concat(imported)
          next
        end

        if imported_urlconf_path = extract_imported_include_target(view, package_map, django_urls.filepath)
          new_django_urls = DjangoUrls.new(join_url_parts(django_urls.prefix, nested_mount).lchop("/"), imported_urlconf_path, django_urls.basepath)
          unless urlconf_include_seen?(new_django_urls)
            extract_endpoints(new_django_urls).each do |endpoint|
              append_code_path(endpoint.details, PathInfo.new(imported_urlconf_path))
              endpoints << endpoint
            end
          end
          next
        end

        if router_name = extract_drf_router_include_target(view)
          router_endpoints = extract_drf_router_endpoints_for_router(
            django_urls,
            nested_mount,
            router_name,
            drf_router_registrations,
            package_map,
            import_aliases,
            route_path
          )
          unless router_endpoints.empty?
            endpoints.concat(router_endpoints)
            next
          end
        end

        url = join_url_parts(django_urls.prefix, mount_route, route)
        if view.empty?
          endpoints << Endpoint.new(url, "GET", Details.new(entry_path))
          next
        end

        unfollowed_include = view.matches?(/\A(?:django\.urls\.)?include\s*\(/)
        wrapper = urlconf_auth_wrapper(view)
        view, action_map = drf_as_view_target(view, django_urls.filepath)
        view = extract_wrapped_view_reference(view)
        resolved = resolve_django_view_reference(view, package_map) || imported_view_target(django_urls.filepath, view)
        if resolved
          filepath, function_or_class_name = resolved
          if /^[a-zA-Z_][a-zA-Z0-9_]*$/.match(function_or_class_name)
            with_route_verb(view_endpoints(url, filepath, function_or_class_name, action_map), verb).each do |endpoint|
              append_code_path(endpoint.details, entry_path)
              endpoint.mark_resolution("prefix") if unfollowed_include
              endpoints << tag_urlconf_auth(endpoint, wrapper)
            end
            next
          end
        end

        with_route_verb(unresolved_view_endpoints(url, view, read_file_content(django_urls.filepath), entry_path), verb).each do |endpoint|
          endpoint.mark_resolution("prefix") if unfollowed_include
          endpoints << tag_urlconf_auth(endpoint, wrapper)
        end
      end

      endpoints
    end

    private def extract_drf_direct_router_endpoints(django_urls : DjangoUrls,
                                                    content : ::String,
                                                    drf_router_registrations : Hash(::String, Array(DjangoDrfRegistration)),
                                                    package_map,
                                                    import_aliases : Hash(::String, ::String),
                                                    route_path : PathInfo) : Array(Endpoint)
      endpoints = [] of Endpoint

      extract_drf_direct_router_names(content).each do |router_name|
        endpoints.concat extract_drf_router_endpoints_for_router(
          django_urls,
          "",
          router_name,
          drf_router_registrations,
          package_map,
          import_aliases,
          route_path
        )
      end

      endpoints
    end

    # Routers unpacked straight into a url list: `[path(...), *router.urls]`.
    # Only the list's own elements count; one inside a nested
    # `include([...])` belongs to that include's mount.
    private def splatted_router_names(list_text : ::String) : Array(::String)
      return [] of ::String unless list_text.includes?(".urls")
      list_text = list_text.split("\n").join("\n") { |line| strip_python_comment(line) }
      open = list_text.index('[') || return [] of ::String
      close = list_text.rindex(']') || return [] of ::String
      return [] of ::String if close <= open
      split_python_arguments(list_text[(open + 1)...close]).compact_map do |element|
        element.strip.match(/\A\*\s*([A-Za-z_][A-Za-z0-9_]*)\.urls\z/).try(&.[1])
      end.uniq!
    end

    private def extract_drf_direct_router_names(content : ::String) : Array(::String)
      router_names = [] of ::String
      scan_content = content.lines.reject(&.lstrip.starts_with?("#")).join("\n")

      scan_content.scan(/\burlpatterns\s*=\s*([A-Za-z_][A-Za-z0-9_]*)\.urls\b/) do |match|
        router_names << match[1] if match.size == 2
      end

      scan_content.scan(/\burlpatterns\s*\+=\s*([A-Za-z_][A-Za-z0-9_]*)\.urls\b/) do |match|
        router_names << match[1] if match.size == 2
      end

      scan_content.scan(/\burlpatterns\b[^\n]*\+\s*([A-Za-z_][A-Za-z0-9_]*)\.urls\b/) do |match|
        router_names << match[1] if match.size == 2
      end

      scan_content.scan(/\burlpatterns\s*\.\s*extend\s*\(\s*([A-Za-z_][A-Za-z0-9_]*)\.urls\s*\)/) do |match|
        router_names << match[1] if match.size == 2
      end

      router_names.uniq
    end

    # `registration_path` is the file the `register()` call is in: the
    # urlconf, or the module an imported router comes from.
    private def extract_drf_router_endpoints(django_urls : DjangoUrls,
                                             mount_route : ::String,
                                             registration : DjangoDrfRegistration,
                                             package_map,
                                             registration_path : ::String) : Array(Endpoint)
      # A ViewSet imported from a package (`from app.api.views import
      # WidgetViewSet`, defined or re-exported by its `__init__.py`) has no
      # file in the package map; follow the imports the way urlconf views do.
      resolved = resolve_django_view_reference(registration.view_ref, package_map) ||
                 imported_view_target(registration_path, registration.view_ref)
      unless resolved
        logger.debug "DRF router: #{registration.view_ref} for prefix '#{registration.prefix}' not resolved from #{registration_path}"
        return [] of Endpoint
      end

      filepath, class_name = resolved
      route_base = join_url_parts(django_urls.prefix, mount_route, registration.prefix)
      extract_drf_viewset_endpoints(route_base, filepath, class_name, registration.trailing_slash, registration.extra_routes)
    end

    private def extract_drf_router_endpoints_for_router(django_urls : DjangoUrls,
                                                        mount_route : ::String,
                                                        router_name : ::String,
                                                        drf_router_registrations : Hash(::String, Array(DjangoDrfRegistration)),
                                                        package_map : Hash(::String, Tuple(::String, Int32)),
                                                        import_aliases : Hash(::String, ::String),
                                                        route_path : PathInfo) : Array(Endpoint)
      endpoints = [] of Endpoint
      registrations = drf_router_registrations[router_name]? || [] of DjangoDrfRegistration
      registration_package_map = package_map
      registration_path = django_urls.filepath
      router_path_info = route_path

      if registrations.empty?
        imported_router = package_map[router_name]?
        return endpoints unless imported_router

        imported_path, _imported_type = imported_router
        return endpoints unless File.exists?(imported_path)

        imported_content = read_file_content(imported_path)
        imported_registrations = extract_drf_router_registrations(imported_content, imported_path)
        imported_router_name = import_aliases[router_name]? || router_name
        registrations = imported_registrations[imported_router_name]? || [] of DjangoDrfRegistration
        return endpoints if registrations.empty?

        registration_package_map = find_imported_modules(@django_base_path, imported_path, imported_content)
        registration_path = imported_path
        router_path_info = PathInfo.new(imported_path)
      end

      registrations.each do |registration|
        extract_drf_router_endpoints(django_urls, mount_route, registration, registration_package_map, registration_path).each do |endpoint|
          append_code_path(endpoint.details, route_path)
          endpoint.mark_resolution("prefix") if registration.prefix_unresolved?
          append_code_path(endpoint.details, router_path_info)
          endpoints << endpoint
        end
      end

      endpoints
    end

    # `SnippetViewSet.as_view({"get": "list", "post": "create"})`, and the
    # module-level names bound to one.
    AS_VIEW_ACTIONS_RE  = /([A-Za-z_][\w.]*)\.as_view\(\s*\{([^}]*)\}/
    AS_VIEW_BINDING_RE  = /^([A-Za-z_]\w*)\s*=\s*([A-Za-z_][\w.]*\.as_view\(\s*\{[^}]*\})/m
    AS_VIEW_ACTION_PAIR = /['"](\w+)['"]\s*:\s*['"](\w+)['"]/

    @as_view_bindings = Hash(::String, Hash(::String, ::String)).new

    private def as_view_bindings(file : ::String) : Hash(::String, ::String)
      @as_view_bindings[file] ||= begin
        bindings = Hash(::String, ::String).new
        content = read_file_content(file) rescue ""
        content.scan(AS_VIEW_BINDING_RE) { |m| bindings[m[1]] = m[2] } if content.includes?(".as_view(")
        bindings
      end
    end

    # The view reference and the `{verb, action}` map of a ViewSet bound
    # with `as_view({...})`, inline or through a name `urlconf` binds.
    private def drf_as_view_target(view : ::String, urlconf : ::String) : Tuple(::String, Array(Tuple(::String, ::String))?)
      view = as_view_bindings(urlconf)[view.strip]? || view
      {view, drf_as_view_actions(view)}
    end

    private def drf_as_view_actions(expression : ::String) : Array(Tuple(::String, ::String))?
      match = expression.match(AS_VIEW_ACTIONS_RE) || return
      pairs = match[2].scan(AS_VIEW_ACTION_PAIR).compact_map do |pair|
        verb = pair[1].upcase
        {verb, pair[2]} if verb.in?("GET", "POST", "PUT", "PATCH", "DELETE")
      end
      pairs unless pairs.empty?
    end

    # A ViewSet bound with an action map serves exactly those verbs, each
    # by its action; a name the views module binds to one is followed too.
    private def view_endpoints(url : ::String, filepath : ::String, name : ::String,
                               action_map : Array(Tuple(::String, ::String))?) : Array(Endpoint)
      if action_map.nil? && (bound = as_view_bindings(filepath)[name]?) && (map = drf_as_view_actions(bound)) &&
         (target = resolve_python_class(filepath, extract_wrapped_view_reference(bound)))
        filepath, name = target
        action_map = map
      end
      if action_map
        found = extract_drf_viewset_endpoints(url, filepath, name, action_map: action_map)
        return found unless found.empty?
      end
      extract_endpoints_from_file(url, filepath, name)
    end

    private def extract_wrapped_view_reference(view : ::String) : ::String
      if as_view_match = view.match(/([A-Za-z_][A-Za-z0-9_]*(?:\.[A-Za-z_][A-Za-z0-9_]*)*)\.as_view\s*\(/)
        return as_view_match[1]
      end
      # `login_required(views.drafts)` / `cache_page(60)(views.drafts)`: the
      # function view is the last call's sole argument.
      # ponytail: any `f(x)` unwraps to `x`, so a factory taking a view would too.
      if wrapped_match = view.match(/\(\s*([A-Za-z_][A-Za-z0-9_]*(?:\.[A-Za-z_][A-Za-z0-9_]*)*)\s*\)\s*\z/)
        return wrapped_match[1]
      end

      view
    end

    # The auth decorator call wrapping `view` in the urlconf, from its name
    # on, read before `extract_wrapped_view_reference` strips it; nil when
    # there is none.
    private def urlconf_auth_wrapper(view : ::String) : ::String?
      view.match(URLCONF_AUTH_WRAPPER_RE).try { |found| view[found.begin(0)..] }
    end

    private def tag_urlconf_auth(endpoint : Endpoint, wrapper : ::String?) : Endpoint
      return endpoint unless wrapper
      name = wrapper.match(URLCONF_AUTH_WRAPPER_RE).try(&.[1]).to_s
      # Nested wrappers (`login_required(permission_required("a.b")(view))`) all run.
      requires = [] of Access::Clause
      wrapper.scan(URLCONF_AUTH_WRAPPER_RE) do |found|
        _, args, source = DjangoAccess.call(wrapper[found.begin(0)..]) || next
        cnf = DjangoAccess.decorator(found[1], args, source) || DjangoAccess.unresolved(source)
        requires.concat Access.clauses(cnf, source)
      end
      requires = Access.clauses(DjangoAccess.unresolved(wrapper), wrapper) if requires.empty?
      endpoint.add_tag(Tag.new("auth", "Protected by Django #{name} in urlconf", TAGGER, requires: requires))
      endpoint
    end

    private def clean_python_reference(expression : ::String) : ::String
      reference = expression.strip
      reference = reference.split("#", 2)[0].strip
      return reference if reference.matches?(/^[A-Za-z_][A-Za-z0-9_]*(?:\.[A-Za-z_][A-Za-z0-9_]*)*$/)

      ""
    end

    # A views module split once, with where each `def NAME(` / `class NAME(`
    # first matches: every URL pattern pointing into the module used to
    # re-split it and regex-search it from the top, so N views in one file
    # cost O(N * file).
    private record ViewFileIndex,
      content : ::String,
      lines : Array(::String),
      defs : Hash(::String, Tuple(Int32, Int32)),
      classes : Hash(::String, Tuple(Int32, Int32)) do
      # The file from a `{line, byte column}` position on, as lines.
      def tail(start : Tuple(Int32, Int32)) : Array(::String)
        line, column = start
        [lines[line].byte_slice(column)] + lines[(line + 1)..]
      end
    end

    VIEW_DEF_RE   = /(?:async\s+)?def\s+([^\s(]+)\s*\(/
    VIEW_CLASS_RE = /class\s+([^\s(:]+)\s*[\(:]/

    @view_file_index = Hash(::String, ViewFileIndex).new

    private def view_file_index(filepath : ::String) : ViewFileIndex
      @view_file_index[filepath] ||= begin
        content = read_file_content(filepath)
        lines = content.split("\n")
        defs = Hash(::String, Tuple(Int32, Int32)).new
        classes = Hash(::String, Tuple(Int32, Int32)).new
        lines.each_with_index do |line, index|
          if line.includes?("def")
            line.scan(VIEW_DEF_RE) { |m| defs.put_if_absent(m[1]) { {index, m.byte_begin(0)} } }
          end
          if line.includes?("class")
            line.scan(VIEW_CLASS_RE) { |m| classes.put_if_absent(m[1]) { {index, m.byte_begin(0)} } }
          end
        end
        ViewFileIndex.new(content, lines, defs, classes)
      end
    end

    # Extract endpoints from a given file
    def extract_endpoints_from_file(url : ::String, filepath : ::String, function_or_class_name : ::String, hops = 0)
      @logger.debug "Extracting endpoints from #{filepath}"

      endpoints = Array(Endpoint).new
      suspicious_http_methods = ["GET"]
      suspicious_params = Array(Param).new

      view_file = view_file_index(filepath)
      content = view_file.content
      content_lines = view_file.lines

      # Function Based View
      function_start = view_file.defs[function_or_class_name]?
      restricted = false
      unless function_start.nil?
        function_codeblock = parse_code_block(view_file.tail(function_start))
        unless function_codeblock.nil?
          lines = function_codeblock.split "\n"
          function_define_line = lines[0]
          lines = lines[1..]

          # Check the decorator stack above the def for HTTP methods.
          # Walk every contiguous decorator line (not just the one
          # directly above the def) so a method-restricting decorator
          # under, say, `@login_required` is still seen.
          # No earlier line can equal it: it would hold an earlier `def`.
          index = content_lines.index(function_define_line, function_start[0])
          unless index.nil?
            restricted_methods = nil
            index -= 1
            while index >= 0
              preceding_definition = content_lines[index]
              stripped = preceding_definition.lstrip
              index -= 1
              next if stripped.empty?                 # tolerate blank lines between stacked decorators
              break unless stripped.starts_with?("@") # only the contiguous decorator stack

              # `django.views.decorators.http` restrictors pin the exact
              # verb set and, crucially, drop the implicit GET default —
              # a `@require_POST` view answers 405 to GET, so emitting GET
              # was a false positive (and POST was missed entirely because
              # the bare `require_POST` token has no trailing delimiter for
              # the generic scan below).
              if methods = extract_django_require_methods(stripped)
                restricted_methods ||= [] of ::String
                methods.each { |m| restricted_methods << m unless restricted_methods.includes?(m) }
              else
                HTTP_METHODS_EXCLUDING_QUERY.each do |http_method_name|
                  method_name_match = preceding_definition.downcase.match DECORATOR_METHOD_NAME_REGEXES[http_method_name]
                  unless method_name_match.nil?
                    suspicious_http_methods << http_method_name.upcase
                  end
                end
              end
            end

            # A method-restricting decorator replaces the implicit GET.
            if rm = restricted_methods
              unless rm.empty?
                suspicious_http_methods = rm
                restricted = true
              end
            end
          end

          # A decorator-restricted view keeps its verb set: body accessors
          # (`request.data`, `request.POST`) must not widen it.
          branched_reads = [] of Tuple(Array(::String), Array(Param))
          suspicious_params.concat scan_function_view_lines(lines, filepath, suspicious_http_methods, restricted, branched_reads)

          # What the functions it hands `request` to read and test, scoped
          # to the `request.method` branch that calls them.
          helper_groups = request_helper_bodies(lines, filepath, 0).map do |branch, late, helper_path, helper_lines|
            methods = branch ? branch.dup : suspicious_http_methods
            {branch, late, scan_function_view_lines(helper_lines, helper_path, methods, restricted || !branch.nil?)}
          end
          branch_verbs = helper_groups.compact_map(&.[0]).flatten.to_set

          # Build once outside the per-method emit loop: a view function
          # routinely emits multiple endpoints (one per detected HTTP
          # method), but they all share the same handler body. The
          # codeblock starts at the `def` line, so `body_start_line` is
          # that line's 0-based index — derived from the char offset.
          body_start_line = function_start[0]
          definition_line = body_start_line + 1
          handler_callees = build_callees_from(
            function_codeblock,
            body_start_line,
            filepath,
            definition_base_path: @django_base_path,
            source: content
          )

          suspicious_http_methods.uniq.each do |http_method_name|
            details = Details.new(PathInfo.new(filepath, definition_line))
            method_params = suspicious_params.dup
            helper_groups.each do |branch, late, params|
              applies = branch ? branch.includes?(http_method_name) : !(late && branch_verbs.includes?(http_method_name))
              method_params.concat(params) if applies
            end
            endpoint_params = filter_params(http_method_name, method_params)
            # The verb branch already says which verb carries the body.
            branched_reads.each { |verbs, params| endpoint_params.concat(params) if verbs.includes?(http_method_name) }
            endpoint = Endpoint.new(url, http_method_name, endpoint_params, details)
            endpoint.handler = Handler.new(function_or_class_name, filepath, definition_line)
            handler_callees.each { |c| endpoint.push_callee(c) }
            endpoints << endpoint
          end

          return endpoints
        end
      end

      # Class Based View
      class_start = view_file.classes[function_or_class_name]?
      unless class_start.nil?
        class_lines = view_file.tail(class_start)
        class_codeblock = parse_python_class_codeblock(class_lines) || parse_code_block(class_lines)
        unless class_codeblock.nil?
          lines = class_codeblock.split "\n"
          class_define_line = lines[0]
          lines = lines[1..]

          # The bases a view inherits from the project itself: a DRF base
          # three mixins up still makes it an APIView.
          chain = drf_class_chain(filepath, function_or_class_name)
          chain_header = chain.empty? ? class_define_line : chain.join(" ", &.header)
          # `View.dispatch` (and DRF's, which extends it) serves only the
          # verbs the class has a handler for, so a plain `View` subclass
          # gets no implicit GET; only the verbs it defines.
          plain_view = chain.any? { |klass| python_class_bases(klass.header).any? { |base| base.split('.').last == "View" } }

          # A DRF view by what it inherits, not by what it is called.
          drf_view = chain.any? do |klass|
            view_file_index(klass.filepath).content.includes?("rest_framework") &&
              python_class_bases(klass.header).any? { |base| base.rpartition('.')[2].matches?(/\A\w*(?:APIView|ViewSet)\z/) && resolve_python_class(klass.filepath, base).nil? }
          end

          drf_generic_class = false
          if drf_methods = default_drf_generic_view_methods(chain_header)
            drf_generic_class = true
            suspicious_http_methods = drf_methods
          elsif plain_view
            suspicious_http_methods = [] of ::String
          else
            # Determine implicit HTTP methods based on class name
            if class_define_line.includes? "Form"
              suspicious_http_methods << "GET"
              suspicious_http_methods << "POST"
            elsif class_define_line.includes? "Delete"
              # Django's generic `DeleteView` serves the confirmation page
              # on GET and performs the delete on POST — it does NOT expose
              # the HTTP DELETE verb. Emitting DELETE here was a false
              # positive on every `class X(DeleteView)` (wagtail: 5). A view
              # that genuinely handles HTTP DELETE defines `def delete(self,
              # request, ...)`, which the explicit method-def scan below
              # already picks up, so real DELETE endpoints are unaffected.
              suspicious_http_methods << "POST"
            elsif class_define_line.includes? "Create"
              suspicious_http_methods << "POST"
            elsif class_define_line.includes? "Update"
              suspicious_http_methods << "POST"
            end
          end

          body_start_line = class_start[0]
          class_definition_line = body_start_line + 1
          method_callees = Hash(String, Array(Callee)).new
          method_lines = Hash(String, Int32).new
          common_params = Array(Param).new
          method_params = Hash(String, Array(Param)).new do |hash, key|
            hash[key] = [] of Param
          end
          current_http_methods : Array(String)? = nil

          # Check HTTP methods in class methods. Params are read off the
          # folded view so a wrapped `request.GET.get(` call still counts.
          folded_lines = fold_python_continuations(lines)
          lines.each_with_index do |line, offset|
            method_function_match = line.match(REGEX_CBV_METHOD_DEF)
            any_method_function_match = line.match(/\s+(?:async\s+)?def\s+([A-Za-z_][A-Za-z0-9_]*)\s*\(/)
            unless any_method_function_match.nil?
              current_http_methods = nil
            end

            if method_function_match
              method_name = method_function_match[1].upcase
              current_http_methods = [method_name]
              suspicious_http_methods << method_name
              method_lines[method_name] = body_start_line + offset + 2

              if codeblock = parse_code_block(lines[offset..])
                method_callees[method_name] = build_callees_from(
                  codeblock,
                  body_start_line + offset + 1,
                  filepath,
                  definition_base_path: @django_base_path,
                  source: content
                )
                method_params[method_name].concat drf_serializer_params(codeblock, filepath, chain, verb: method_name)
                method_params[method_name].concat cached_cbv_params(codeblock, filepath, chain, 0, method_name)
              end
            elsif drf_generic_class && any_method_function_match && (drf_methods = drf_generic_action_http_methods(any_method_function_match[1]))
              current_http_methods = drf_methods
              # `create` validating `self.get_serializer(data=request.data)`
              # reads that serializer's fields for the verbs it serves.
              action_body = parse_code_block(lines[offset..])
              drf_methods.each do |method_name|
                next unless suspicious_http_methods.includes?(method_name)
                method_lines[method_name] ||= body_start_line + offset + 2
                if action_body
                  method_params[method_name].concat drf_serializer_params(action_body, filepath, chain, verb: method_name)
                end
              end
            end

            if method_names = current_http_methods
              scan_methods = method_names.dup
              extract_params_from_line(folded_lines[offset], scan_methods).each do |param|
                method_names.each do |mapped_method_name|
                  next unless suspicious_http_methods.includes?(mapped_method_name)
                  method_params[mapped_method_name] << param
                end
              end
            else
              extract_params_from_line(folded_lines[offset], suspicious_http_methods).each do |param|
                common_params << param
              end
            end
          end

          # A verb handler the view inherits from a project base class is
          # served by that base's method: `post` on a shared mixin.
          method_owners = Hash(String, DrfClass).new
          chain.each_with_index do |klass, owner_index|
            next if owner_index == 0
            klass.codeblock.split("\n").each_with_index do |line, offset|
              next unless inherited = line.match(REGEX_CBV_METHOD_DEF)
              method_name = inherited[1].upcase
              next if method_lines.has_key?(method_name)
              suspicious_http_methods << method_name
              method_lines[method_name] = klass.line_index + offset + 1
              method_owners[method_name] = klass
              if codeblock = parse_code_block(klass.codeblock.split("\n")[offset..])
                method_params[method_name].concat drf_serializer_params(codeblock, klass.filepath, chain, verb: method_name)
                method_params[method_name].concat cached_cbv_params(codeblock, klass.filepath, chain, owner_index, method_name)
              end
            end
          end

          # A stock `CreateAPIView.post` / `UpdateAPIView.put` validates the body.
          if drf_generic_class
            suspicious_http_methods.each do |verb|
              method_params[verb].concat generic_query_params(chain, chain_header, verb)
            end
            {"POST" => "create", "PUT" => "update", "PATCH" => "partial_update"}.each do |verb, action|
              next if method_lines.has_key?(verb) || !suspicious_http_methods.includes?(verb)
              method_params[verb].concat drf_serializer_params(STOCK_SERIALIZER_CALL, filepath, chain, action, verb)
            end
          end

          if declared = declared_http_method_names(view_file, class_codeblock, class_define_line)
            suspicious_http_methods = declared
          end

          suspicious_http_methods = ["GET"] if suspicious_http_methods.empty? && plain_view && !drf_generic_class
          if suspicious_http_methods.empty?
            return endpoints
          end

          suspicious_http_methods.uniq.each do |http_method_name|
            owner = method_owners[http_method_name]?
            source_path = owner.try(&.filepath) || filepath
            definition_line = method_lines[http_method_name]? || class_definition_line
            details = Details.new(PathInfo.new(source_path, definition_line))
            # Served by a base's method: the view class itself is the
            # endpoint's code too (its mixins and attributes apply).
            details.add_path(PathInfo.new(filepath, class_definition_line)) if owner
            own_params = method_params[http_method_name]? || [] of Param
            endpoint_params = drf_view ? filter_params(http_method_name, common_params) + drf_filter_params(http_method_name, own_params) : filter_params(http_method_name, common_params + own_params)
            endpoint = Endpoint.new(url, http_method_name, endpoint_params, details)
            # A verb with no body in the project (served by the framework
            # base, `TemplateView.get`) has no handler to point at.
            if method_lines.has_key?(http_method_name)
              endpoint.handler = Handler.new(owner.try(&.name) || function_or_class_name, source_path, definition_line)
            end
            if callees = method_callees[http_method_name]?
              callees.each { |c| endpoint.push_callee(c) }
            end
            endpoints << endpoint
          end

          return endpoints
        end
      end

      # Neither defined here: follow a module-level re-export to the real
      # view. The hop bound also breaks a re-export cycle.
      if hops < 3 && (target = resolve_view_reexport(filepath, content, function_or_class_name))
        return extract_endpoints_from_file(url, target[0], target[1], hops + 1)
      end

      # Default to GET method
      [Endpoint.new(url, "GET", Details.new(PathInfo.new(filepath)))]
    end

    # The verbs `View.dispatch` lets through when the class (or a base
    # declared in the same file) sets `http_method_names`; every other
    # verb gets a 405, so the declaration replaces whatever the class name
    # and `def` scan implied. `BasketAddView(FormView)` with `["post"]`
    # has no GET. Nil when nothing in reach declares it.
    # ponytail: one level of same-file bases; a mixin from another module
    # that sets it is not read. HEAD/OPTIONS/TRACE are no surface of their
    # own and are dropped.
    private def declared_http_method_names(view_file : ViewFileIndex, class_codeblock : ::String,
                                           class_define_line : ::String, depth = 0) : Array(::String)?
      if allowed = class_codeblock.match(DRF_HTTP_METHOD_NAMES_RE)
        return allowed[1].scan(/['"]([A-Za-z]+)['"]/).map(&.[1].upcase) & %w[GET POST PUT PATCH DELETE]
      end
      return if depth > 0
      bases = class_define_line.match(/\(([^)]*)\)/).try(&.[1]) || return
      bases.split(',').each do |base|
        base_start = view_file.classes[base.strip]? || next
        base_lines = view_file.tail(base_start)
        base_codeblock = parse_python_class_codeblock(base_lines) || parse_code_block(base_lines) || next
        if declared = declared_http_method_names(view_file, base_codeblock, base_codeblock.lines.first? || "", depth + 1)
          return declared
        end
      end
      nil
    end

    private def default_drf_generic_view_methods(class_define_line : ::String) : Array(::String)?
      # DRF's and simplejwt's token views are APIViews that define only `post`.
      return ["POST"] if class_define_line.matches?(DRF_TOKEN_VIEW_RE)
      return unless class_define_line.includes?("APIView")

      if class_define_line.includes?("RetrieveUpdateDestroyAPIView")
        ["GET", "PUT", "PATCH", "DELETE"]
      elsif class_define_line.includes?("RetrieveUpdateAPIView")
        ["GET", "PUT", "PATCH"]
      elsif class_define_line.includes?("RetrieveDestroyAPIView")
        ["GET", "DELETE"]
      elsif class_define_line.includes?("ListCreateAPIView")
        ["GET", "POST"]
      elsif class_define_line.includes?("RetrieveAPIView")
        ["GET"]
      elsif class_define_line.includes?("ListAPIView")
        ["GET"]
      elsif class_define_line.includes?("CreateAPIView")
        ["POST"]
      elsif class_define_line.includes?("UpdateAPIView")
        ["PUT", "PATCH"]
      elsif class_define_line.includes?("DestroyAPIView")
        ["DELETE"]
      else
        [] of ::String
      end
    end

    private def drf_generic_action_http_methods(method_name : ::String) : Array(::String)?
      case method_name
      when "list", "retrieve"
        ["GET"]
      when "create"
        ["POST"]
      when "update"
        ["PUT", "PATCH"]
      when "partial_update"
        ["PATCH"]
      when "destroy"
        ["DELETE"]
      end
    end

    # One class of a ViewSet's in-repo inheritance chain.
    private record DrfClass, filepath : ::String, name : ::String, codeblock : ::String,
      header : ::String, line_index : Int32

    # The class and the in-repo bases it inherits from, nearest first: a
    # depth-first walk of the bases in declaration order, which is Python's
    # MRO for the one-concrete-base-per-branch shape ViewSets use. A base
    # that resolves to no scanned file (DRF's own) ends its branch.
    @class_chains = Hash(Tuple(::String, ::String), Array(DrfClass)).new
    @imported_symbols = Hash(::String, Hash(::String, Tuple(::String, ::String))).new

    private def drf_class_chain(filepath : ::String, class_name : ::String) : Array(DrfClass)
      @class_chains[{filepath, class_name}] ||= collect_class_chain(filepath, class_name, Set(::String).new, 0)
    end

    private def collect_class_chain(filepath : ::String, class_name : ::String,
                                    seen : Set(::String), depth : Int32) : Array(DrfClass)
      chain = [] of DrfClass
      return chain if depth > 6 || !seen.add?("#{filepath}:#{class_name}")
      view_file = view_file_index(filepath)
      start = view_file.classes[class_name]? || return chain
      codeblock = parse_python_class_codeblock(view_file.tail(start)) || return chain
      header = extract_python_definition_header(codeblock.split("\n"))
      chain << DrfClass.new(filepath, class_name, codeblock, header, start[0])

      python_class_bases(header).each do |base|
        if target = resolve_python_class(filepath, base)
          chain.concat collect_class_chain(target[0], target[1], seen, depth + 1)
        end
      end
      chain
    end

    # `{file, class name}` for a class `name` refers to in `filepath`: one
    # declared there, or one imported into it (`Base`, `mixins.Base`).
    private def resolve_python_class(filepath : ::String, name : ::String) : Tuple(::String, ::String)?
      view_file = view_file_index(filepath)
      return {filepath, name} if view_file.classes.has_key?(name)
      symbols = @imported_symbols[filepath] ||= Noir::ImportGraph::Python.find_imported_symbols(@django_base_path, filepath, view_file.content)
      head, _, attr = name.rpartition('.')
      target = if head.empty?
                 symbols[name]? || python_definition_site(filepath, name)
               elsif imported = symbols[head]?
                 {imported[0], imported[1].empty? ? attr : ""}
               end
      return unless target
      return if target[1].empty? || !File.file?(target[0])
      python_definition_site(target[0], target[1]) || target
    end

    # `XSerializer(data=request.data)` / `self.get_serializer(data=...)`.
    # DRF's mixins make the second call for a stock create/update.
    STOCK_SERIALIZER_CALL = "self.get_serializer(data=request.data)"
    SERIALIZER_DATA_RE    = /\b([A-Za-z_][A-Za-z0-9_.]*)\s*\(\s*(?:[^()]*?,\s*)?data\s*=\s*[^,()]*\brequest\.data\b/
    # A declared serializer field: `name = serializers.CharField(`.
    SERIALIZER_FIELD_RE = /^(\s+)([a-z_][a-z0-9_]*)\s*=\s*(?:[A-Za-z_][A-Za-z0-9_]*\.)*([A-Z][A-Za-z0-9_]*(?:Field|Serializer))\s*\(/

    # The class an `@action(...)` decorator on method `action` passes as
    # `key` (`serializer_class=`, `pagination_class=`), named where that
    # method is declared: DRF sets it on the view for that action.
    private def action_kwarg(view_chain : Array(DrfClass), action : ::String?, key : ::String) : Tuple(::String, ::String)?
      return unless action
      view_chain.each do |klass|
        found = nil
        each_python_class_method(klass.codeblock.split("\n")[1..]) do |method_name, decorators, _|
          found = decorators if method_name == action && found.nil?
        end
        next unless decorators = found
        args = drf_action_decorator_args(decorators) || return
        split_python_arguments(args).each do |arg|
          attr, _, value = arg.partition('=')
          return {klass.filepath, value.strip} if attr.strip == key
        end
        return
      end
      nil
    end

    private def drf_serializer_params(codeblock : ::String, filepath : ::String, view_chain : Array(DrfClass),
                                      action : ::String? = nil, verb : ::String? = nil) : Array(Param)
      params = [] of Param
      return params unless codeblock.includes?("request.data")
      codeblock.scan(SERIALIZER_DATA_RE) do |call|
        name = call[1]
        candidates = [{filepath, name}]
        uncertain = false
        if name.ends_with?("get_serializer") || name == "self.serializer_class"
          attribute = action_kwarg(view_chain, action, "serializer_class") || class_attribute(view_chain, "serializer_class")
          if name == "self.serializer_class"
            candidates = [attribute].compact
          else
            candidates, uncertain = serializer_choices(view_chain, "get_serializer_class", action, verb, attribute)
            if attribute && candidates.any? { |candidate| !resolve_python_class(*candidate) }
              candidates << attribute
              uncertain = true
            end
          end
        elsif name.matches?(/\A[a-z_]\w*\z/)
          # Some handlers ask a registry for a serializer by its class name,
          # then call that local with data=request.data. The registry may
          # substitute a different implementation for this request.
          prefix = codeblock.byte_slice(0, call.byte_begin(1)).rpartition('\n')[0]
          guard = ->(expr : ::String) { serializer_guard(expr, view_chain, action, verb) }
          Noir::PythonDeclarations.reachable_values(prefix, guard, name).each do |value|
            if factory = value.match(/\A[\w.]+\(\s*(['"])([\w.]+Serializer)\1\s*\)\z/)
              candidates << {filepath, factory[2]}
              uncertain = true
            end
          end
        end
        candidates.each do |file, ref|
          target = resolve_python_class(file, ref) || next
          fields = @serializer_inputs[target] ||= serializer_inputs(target)
          fields.each do |field|
            next if params.any? { |param| param.name == field }
            param = Param.new(field, "", "form")
            param.tags << Tag.new("conditional", "The serializer class depends on runtime dispatch.", TAGGER) if uncertain
            params << param
          end
        end
      end
      params
    end

    # The input fields class `target` and its project bases declare as
    # `name = <...>Field(` / `<...>Serializer(` attributes, the read-only
    # ones left out. Serializers and Django forms declare them alike.
    # Field classes DRF never reads from input: `HyperlinkedIdentityField`
    # (and project subclasses keeping the name) forces `read_only`.
    OUTPUT_ONLY_FIELD_RE = /\A(?:SerializerMethodField|ReadOnlyField|HiddenField|\w*IdentityField)\z/

    # A field class that never takes input: one of DRF's, or a project
    # class built on one (`RelatedObjectCountField(serializers.ReadOnlyField)`).
    private def output_only_field?(type_name : ::String, filepath : ::String) : Bool
      return true if type_name.rpartition('.')[2].matches?(OUTPUT_ONLY_FIELD_RE)
      target = resolve_python_class(filepath, type_name) || return false
      drf_class_chain(target[0], target[1]).any? do |klass|
        python_class_bases(klass.header).any?(&.rpartition('.')[2].matches?(OUTPUT_ONLY_FIELD_RE))
      end
    end

    private def declared_input_fields(target : Tuple(::String, ::String)) : Array(::String)
      fields = [] of ::String
      # The nearest class declaring a name wins: a subclass redeclaring a
      # base's field `read_only` takes it out of the input.
      declared = Set(::String).new
      drf_class_chain(target[0], target[1]).each do |klass|
        body = klass.codeblock.split("\n")[1..]
        level = body.compact_map { |line| line.size - line.lstrip.size unless line.strip.empty? }.min? || next
        body.each_with_index do |line, index|
          field = line.match(SERIALIZER_FIELD_RE) || next
          next unless field[1].size == level
          next unless declared.add?(field[2])
          next if output_only_field?(field[3], klass.filepath)
          next if python_call_span(body, index, line)[0].matches?(/\bread_only\s*=\s*True\b/)
          fields << field[2]
        end
      end
      meta_fields(target).each { |name| fields << name if declared.add?(name) }
      fields
    end

    META_FIELDS_RE           = /^\s+fields\s*=\s*[\[(]([^\])]*)[\])]/m
    META_READ_ONLY_FIELDS_RE = /^\s+read_only_fields\s*=\s*[\[(]([^\])]*)[\])]/m

    # The names a literal `class Meta: fields = [...]` lists, from the
    # nearest class declaring one, minus its `read_only_fields`, the model
    # pk and a hyperlinked serializer's own `url`.
    private def meta_fields(target : Tuple(::String, ::String)) : Array(::String)
      chain = drf_class_chain(target[0], target[1])
      chain.each do |klass|
        lines = klass.codeblock.split("\n")
        index = lines.index(&.matches?(/^\s+class\s+Meta\b/)) || next
        meta = parse_code_block(lines[index..]) || next
        # The nearest `Meta` decides; `"__all__"` or no list reads nothing.
        listed = meta.match(META_FIELDS_RE) || return [] of ::String
        names = listed[1].scan(/['"](\w+)['"]/).map(&.[1])
        names -= meta.match(META_READ_ONLY_FIELDS_RE).try(&.[1].scan(/['"](\w+)['"]/).map(&.[1])) || [] of ::String
        names -= %w[id pk]
        names.delete("url") if chain.any? { |base| base.header.includes?("HyperlinkedModelSerializer") }
        return names
      end
      [] of ::String
    end

    # `WebhookForm(request.POST)` / `SearchForm(data=request.GET)`: a form
    # bound to the request reads every field its class declares, from the
    # body or the query string. Only a class the scan holds counts.
    # ponytail: declared fields only; a ModelForm's `Meta.fields` columns
    # are not resolved.
    # Earlier arguments may come first: `AuthenticationForm(request,
    # data=request.POST)`, `PasswordChangeForm(user=request.user, data=...)`.
    FORM_BINDING_RE = /(?<![\w.])([A-Za-z_][\w.]*)\s*\(\s*(?:[^()]*?,\s*)?(?:data\s*=\s*)?request\.(POST|GET)\b(?!\s*\.|\s*\[)/

    # The input fields of the forms `django.contrib.auth.forms` ships, which
    # the scan never holds.
    DJANGO_AUTH_FORM_FIELDS = {
      "AuthenticationForm"      => %w[username password],
      "PasswordChangeForm"      => %w[old_password new_password1 new_password2],
      "SetPasswordForm"         => %w[new_password1 new_password2],
      "AdminPasswordChangeForm" => %w[password1 password2],
      "PasswordResetForm"       => %w[email],
      "UserCreationForm"        => %w[username password1 password2],
      "BaseUserCreationForm"    => %w[username password1 password2],
    }

    private def bound_form_params(code : ::String, filepath : ::String, methods : Array(::String),
                                  view_chain : Array(DrfClass) = [] of DrfClass,
                                  self_forms : Array(Tuple(::String, ::String))? = nil) : Array(Param)
      params = [] of Param
      return params unless code.includes?("request.POST") || code.includes?("request.GET")
      code.scan(FORM_BINDING_RE) do |call|
        location = call[2] == "GET" ? "query" : "form"
        if self_forms && call[1].starts_with?("self.")
          self_forms << {call[1], location}
          next
        end
        target = settings_loaded_class(code, call[1], filepath) unless call[1].includes?('.')
        fields = form_class_fields(call[1], filepath, view_chain, target) || next
        methods << "POST" if location == "form" && !methods.includes?("POST")
        fields.each { |field| params << Param.new(field, "", location) }
      end
      params
    end

    # The fields of form class `name` as used in `filepath`: a project
    # class (its declared fields, and a ModelForm's `Meta.fields`), one of
    # Django's auth forms, or `self.form` read off the view's class
    # attribute (`form = forms.TenantForm`, nearest class first).
    private def form_class_fields(name : ::String, filepath : ::String, view_chain : Array(DrfClass),
                                  target : Tuple(::String, ::String)? = nil) : Array(::String)?
      if attr = name.lchop?("self.")
        attr_re = /^\s+#{Regex.escape(attr)}\s*=\s*([A-Za-z_][\w.]*)\s*$/m
        view_chain.each do |klass|
          bound = klass.codeblock.match(attr_re) || next
          return form_class_fields(bound[1], klass.filepath, [] of DrfClass)
        end
        return
      end
      if target ||= resolve_python_class(filepath, name)
        chain = drf_class_chain(target[0], target[1])
        return if chain.empty?
        fields = declared_input_fields(target)
        if chain.any?(&.header.matches?(/\bModelForm\b/))
          chain.each do |klass|
            meta = klass.codeblock.match(/^([ \t]+)class[ \t]+Meta\b[^\n]*\n((?:\1[ \t]+[^\n]*\n?|[ \t]*\n)*)/m) || next
            list = meta[2].match(/^\s+fields\s*=\s*[\[(]([^\])]*)[\])]/m) || next
            list[1].scan(/['"](\w+)['"]/) { |m| fields << m[1] unless fields.includes?(m[1]) }
            break
          end
          chain.each { |klass| fields.concat(builtin_form_bases(klass)) }
        end
        return fields.uniq
      end
      short = name.rpartition('.')[2]
      DJANGO_AUTH_FORM_FIELDS[short]? if django_auth_form_import?(filepath, short)
    end

    # `login_form = import_string(settings.USER_LOGIN_FORM)`: a local bound
    # to the class a setting names by dotted path, through Django's
    # `import_string` or a project function that ends in it.
    SETTINGS_LOADED_RE = /^\s*([A-Za-z_]\w*)\s*=\s*([A-Za-z_][\w.]*)\s*\(\s*settings\.([A-Z][A-Z0-9_]*)\s*\)\s*$/m
    IMPORT_STRING_CALL = /(?<![\w.])(?:module_loading\.)?import_string\s*\(/

    @string_importers = Hash(Tuple(::String, Int32), Bool).new
    @settings_strings = Hash(::String, Hash(::String, Set(::String))).new

    # `{file, class}` of the class local `name` holds, nil unless the scan
    # holds it and every settings module that sets the setting agrees.
    private def settings_loaded_class(code : ::String, name : ::String, filepath : ::String) : Tuple(::String, ::String)?
      return unless code.includes?("settings.")
      binding = code.scan(SETTINGS_LOADED_RE).find { |m| m[1] == name } || return
      return unless string_importer?(binding[2], filepath, 0)
      values = settings_string_values[binding[3]]? || return
      return unless values.size == 1
      module_path, _, class_name = values.first.rpartition('.')
      return if module_path.empty?
      file = django_module_file(module_path) || return
      python_definition_site(file, class_name)
    end

    # Whether calling `callee` from `filepath` imports a dotted path:
    # Django's `import_string`, or a project function whose body calls it
    # (or returns a call to one that does).
    private def string_importer?(callee : ::String, filepath : ::String, depth : Int32) : Bool
      return view_file_index(filepath).content.includes?("module_loading") if callee.matches?(/\A(?:module_loading\.)?import_string\z/)
      return false if depth > 1
      source_cache = {filepath => view_file_index(filepath).content}
      site = resolve_python_callee_definition(callee, filepath, source_cache, callee_import_map(@django_base_path, filepath, source_cache[filepath])) || return false
      cached = @string_importers[site]?
      return cached unless cached.nil?
      @string_importers[site] = false # cycle guard
      lines = view_file_index(site[0]).lines
      body = (parse_code_block(lines[(site[1] - 1)..]) if lines[site[1] - 1]?.try(&.lstrip.matches?(/^def\s/))) || ""
      found = body.matches?(IMPORT_STRING_CALL) && view_file_index(site[0]).content.includes?("module_loading")
      found ||= body.scan(/^\s*return\s+([A-Za-z_][\w.]*)\s*\(/m).any? { |m| string_importer?(m[1], site[0], depth + 1) }
      @string_importers[site] = found
    end

    # Every string value a project settings module assigns each
    # upper-case setting at module level.
    private def settings_string_values : Hash(::String, Set(::String))
      @settings_strings[@django_base_path] ||= begin
        values = Hash(::String, Set(::String)).new
        all_files.each do |file|
          next unless file.ends_with?(".py") && django_settings_path?(file) && file.starts_with?(@django_base_path)
          read_file_content(file).scan(/^([A-Z][A-Z0-9_]*)\s*=\s*[rf]?['"]([\w.]+)['"]\s*$/m) do |m|
            (values[m[1]] ||= Set(::String).new) << m[2]
          end
        end
        values
      end
    end

    DJANGO_AUTH_FORM_IMPORTS = DJANGO_AUTH_FORM_FIELDS.keys.to_h do |name|
      {name, /^\s*from\s+django\.contrib\.auth\.forms\s+import\s+(?:\([^)]*|[^\n]*)\b#{name}\b/m}
    end

    private def builtin_form_bases(klass : DrfClass) : Array(::String)
      python_class_bases(klass.header).flat_map do |base|
        short = base.rpartition('.')[2]
        django_auth_form_import?(klass.filepath, short) ? (DJANGO_AUTH_FORM_FIELDS[short]? || [] of ::String) : [] of ::String
      end
    end

    # The local `form` (what `form.cleaned_data` reads) is bound only to
    # classes whose field set is closed, at least once to the request.
    FORM_LOCAL_BINDING_RE = /^\s*form\s*=\s*([A-Za-z_][\w.]*)\s*\(/m

    private def closed_form_variable?(code : ::String, filepath : ::String) : Bool
      return false unless code.matches?(/^\s*form\s*=\s*[A-Za-z_][\w.]*\s*\([^\n]*\brequest\.(?:POST|GET)\b/m)
      names = code.scan(FORM_LOCAL_BINDING_RE).map(&.[1]).uniq!
      names.all? do |name|
        target = (settings_loaded_class(code, name, filepath) unless name.includes?('.')) || resolve_python_class(filepath, name)
        target ? closed_form_class?(target) : false
      end
    end

    FORM_LIBRARY_BASES = %w[Form ModelForm BaseForm BaseModelForm]

    # Whether the declared fields are all the input form class `target`
    # takes: no field added at runtime (`self.fields[...] =`), no raw
    # `self.data` read, every base resolved (or Django's own), and a
    # ModelForm's `Meta.fields` an explicit list.
    private def closed_form_class?(target : Tuple(::String, ::String)) : Bool
      chain = drf_class_chain(target[0], target[1])
      return false if chain.empty?
      model_form = false
      meta_list = false
      chain.each do |klass|
        return false if klass.codeblock.matches?(/\bself\.(?:fields\b\s*(?:\[|\.(?:update|setdefault)\b)|data\b)/)
        python_class_bases(klass.header).each do |base|
          short = base.rpartition('.')[2]
          model_form ||= short.in?("ModelForm", "BaseModelForm")
          next if short.in?(FORM_LIBRARY_BASES) || DJANGO_AUTH_FORM_FIELDS.has_key?(short)
          return false unless resolve_python_class(klass.filepath, base)
        end
        if meta = klass.codeblock.match(/^([ \t]+)class[ \t]+Meta\b[^\n]*\n((?:\1[ \t]+[^\n]*\n?|[ \t]*\n)*)/m)
          return false if meta[2].matches?(/^\s+exclude\s*=/m)
          meta_list ||= meta[2].matches?(/^\s+fields\s*=\s*[\[(]/m)
          return false if meta[2].matches?(/^\s+fields\s*=\s*(?![\[(])/m) && !meta_list
        end
      end
      !model_form || meta_list
    end

    # Whether `filepath` imports `name` from `django.contrib.auth.forms`.
    private def django_auth_form_import?(filepath : ::String, name : ::String) : Bool
      import_re = DJANGO_AUTH_FORM_IMPORTS[name]? || return false
      view_file_index(filepath).content.matches?(import_re)
    end

    # What a class-based view method body reads besides its own `request.X`
    # lines: forms it binds to the request, and the `self` methods it hands
    # `request` to (`self.get_return_url(request, obj)`), two calls deep.
    # Zero-width, so `scan` also sees a call nested in another's arguments
    # (`self.paginate_queryset(self.get_queryset())`).
    SELF_REQUEST_CALL_RE = /(?=\b(self|super\(\s*\))\.([A-Za-z_]\w*)\s*\(([^()\n]*))/

    @cbv_reads = Hash(Tuple(::String, ::String, ::String), Tuple(Array(Param), Array(Tuple(::String, ::String)), Set(::String))).new

    # `cbv_body_params` for a method of `chain[owner_index]`, computed once
    # per method and verb however many views inherit it: helpers resolve on
    # the owner's chain, and only the `self.form`-style bindings are read
    # off each view's own chain.
    private def cached_cbv_params(codeblock : ::String, filepath : ::String, chain : Array(DrfClass),
                                  owner_index : Int32, verb : ::String) : Array(Param)
      params, self_forms, helpers = @cbv_reads[{codeblock, filepath, verb}] ||= begin
        forms = [] of Tuple(::String, ::String)
        names = Set(::String).new
        {cbv_body_params(codeblock, filepath, chain[owner_index..], verb, self_forms: forms, helpers: names), forms, names}
      end
      # A class before the owner overriding a helper the method calls: the
      # override is what runs, so this view's MRO is read uncached.
      if chain[0...owner_index].any? { |klass| helpers.any? { |name| klass.codeblock.includes?("def #{name}(") } }
        return cbv_body_params(codeblock, filepath, chain, verb, at: owner_index)
      end
      params = params.dup
      self_forms.uniq.each do |name, location|
        form_class_fields(name, filepath, chain).try &.each { |field| params << Param.new(field, "", location) }
      end
      params
    end

    private def cbv_body_params(codeblock : ::String, filepath : ::String, chain : Array(DrfClass), verb : ::String,
                                depth = 0, seen = Set(::String).new,
                                self_forms : Array(Tuple(::String, ::String))? = nil, at = 0,
                                helpers : Set(::String)? = nil, action : ::String? = nil) : Array(Param)
      params = [] of Param
      folded = with_request_aliases(fold_python_continuations(codeblock.split("\n")), verb)
      code = folded.join('\n')
      params.concat bound_form_params(code, filepath, [verb], chain, self_forms)
      params.concat mapping_helper_params(code, filepath)
      folded.each { |line| params.concat extract_params_from_line(line, [verb]) }
      return params if depth >= 2
      # Module functions it hands `request` to (`get_results_limit(request)`).
      request_helper_bodies(folded, filepath, 1).each do |_, _, path, helper_lines|
        fold_python_continuations(helper_lines).each { |line| params.concat extract_params_from_line(line, [verb]) }
        params.concat bound_form_params(helper_lines.join('\n'), path, [verb])
      end
      code.scan(SELF_REQUEST_CALL_RE) do |call|
        # A method handed nothing still sees the request as `self.request`
        # (`self.get_queryset()`); only one that reads it there counts.
        passed = call[3].matches?(/(?<![\w.])request\b|\bself\.request\b/)
        # `super().get(request, ...)` runs the next class's method.
        is_super = call[1] != "self"
        helpers << call[2] if helpers && !is_super && passed
        next unless seen.add?("#{is_super}:#{call[2]}")
        def_re = /^\s+(?:async\s+)?def\s+#{Regex.escape(call[2])}\s*\(/
        chain.each_with_index do |klass, index_in_chain|
          next if is_super && index_in_chain <= at
          next unless klass.codeblock.includes?(call[2])
          lines = klass.codeblock.split("\n")
          index = lines.index(&.matches?(def_re)) || next
          if body = parse_code_block(lines[index..])
            break unless passed || body.matches?(/\bself\.request\b/)
            params.concat drf_serializer_params(body, klass.filepath, chain, action, verb)
            params.concat cbv_body_params(body, klass.filepath, chain, verb, depth + 1, seen, self_forms, index_in_chain, helpers, action)
          end
          break
        end
      end
      params
    end

    # Verb checks and request reads in a function view's (or a helper's)
    # body lines. A view that reads the raw body takes one: unrestricted,
    # it answers POST.
    RAW_BODY_RE = /(?<![\w.])request\.body\b/

    private def scan_function_view_lines(lines : Array(::String), filepath : ::String,
                                         methods : Array(::String), restricted : Bool,
                                         branched : Array(Tuple(Array(::String), Array(Param)))? = nil) : Array(Param)
      params = [] of Param
      scan_methods = restricted ? methods.dup : methods
      folded = with_request_aliases(fold_python_continuations(lines))
      code = folded.join('\n')
      form_params = bound_form_params(code, filepath, scan_methods)
      # When every class `form` is bound to declares its whole field set, a
      # `form.cleaned_data` key it does not declare is one its `clean()`
      # computed (`cleaned_data["user"]`), not an input.
      read_cleaned = !closed_form_variable?(code, filepath)
      folded.each_with_index do |line, index|
        # A JSON body read under `if request.method == "PUT":` is that
        # verb's alone.
        if branched && line.includes?("request.json_body") && (verbs = enclosing_method_branch(folded, index))
          branched << {verbs, extract_params_from_line(line, [] of ::String).select(&.param_type.==("json"))}
          line = line.gsub(/request\.json_body\b/, "_json_body")
        end
        # Check if line has 'request.method == "GET"' similar pattern
        if line.includes? "request.method"
          suspicious_code = line.split("request.method")[1].strip
          HTTP_METHODS.each do |http_method_name|
            unless suspicious_code.downcase.match(REQUEST_METHOD_NAME_REGEXES[http_method_name]).nil?
              methods << http_method_name.upcase
            end
          end
        end
        scan_methods << "POST" if !scan_methods.includes?("POST") && line.matches?(RAW_BODY_RE)
        params.concat extract_params_from_line(line, scan_methods, cleaned_data: read_cleaned)
      end
      params.concat form_params
      params.concat mapping_helper_params(code, filepath)
      params.concat validated_model_params(code, filepath)
      params
    end

    # `Spec.model_validate(request.json)` / `Model.model_validate_json(
    # request.body)`: a Pydantic model the view validates the request body
    # with names the JSON fields it reads, its annotated attributes.
    # ponytail: field names as declared; `Field(alias=...)` and alias
    # generators are not applied.
    MODEL_VALIDATE_RE = /(?<![\w.])([A-Za-z_][\w.]*)\.model_validate(?:_json)?\s*\(\s*(?:json\.loads\s*\(\s*)?request\.\w+/
    MODEL_FIELD_RE    = /^(\s+)([a-z_]\w*)\s*:\s*(?!ClassVar\b)\S/

    private def validated_model_params(code : ::String, filepath : ::String) : Array(Param)
      params = [] of Param
      return params unless code.includes?("model_validate")
      code.scan(MODEL_VALIDATE_RE) do |call|
        target = resolve_python_class(filepath, call[1]) || next
        drf_class_chain(target[0], target[1]).each do |klass|
          body = klass.codeblock.split("\n")[1..]
          level = body.compact_map { |line| line.size - line.lstrip.size unless line.strip.empty? }.min? || next
          body.each do |line|
            field = line.match(MODEL_FIELD_RE) || next
            params << Param.new(field[2], "", "json") if field[1].size == level
          end
        end
      end
      params
    end

    # `headers = request.META` then `headers.get("HTTP_USER_AGENT")`: reads
    # through a local bound to a request mapping, spelled as reads of the
    # mapping itself.
    REQUEST_ALIAS_RE = /^\s*([A-Za-z_]\w*)\s*=\s*(request\.(?:META|headers|GET|POST|COOKIES|FILES|data|query_params))\s*$/

    # `data = request.POST if request.method == "POST" else request.GET`:
    # which mapping the local names depends on the verb served.
    REQUEST_VERB_ALIAS_RE = /^\s*([A-Za-z_]\w*)\s*=\s*(request\.(?:GET|POST|data|query_params))\s+if\s+request\.method\s*==\s*['"](\w+)['"]\s+else\s+(request\.(?:GET|POST|data|query_params))\s*$/

    # `data = json.loads(request.body)` (or `request.body.decode()`): the
    # local's top-level keys are JSON body fields.
    JSON_BODY_ALIAS_RE = /^\s*([A-Za-z_]\w*)\s*=\s*json\.loads\s*\(\s*request\.body\b[\w.()]*\s*\)\s*$/

    private def with_request_aliases(lines : Array(::String), verb : ::String? = nil) : Array(::String)
      aliases = lines.compact_map do |line|
        if verb && (verb_alias = line.match(REQUEST_VERB_ALIAS_RE))
          next {/(?<![\w.])#{verb_alias[1]}(?=\s*(?:\.get(?:list)?\s*\(|\[))/, verb_alias[3].upcase == verb.upcase ? verb_alias[2] : verb_alias[4]}
        end
        if json_body = line.match(JSON_BODY_ALIAS_RE)
          next {/(?<![\w.])#{json_body[1]}(?=\s*(?:\.get\s*\(|\[))/, "request.json_body"}
        end
        line.match(REQUEST_ALIAS_RE).try { |m| {/(?<![\w.])#{m[1]}(?=\s*(?:\.get(?:list)?\s*\(|\[))/, m[2]} }
      end
      return lines if aliases.empty?
      lines.map { |line| aliases.reduce(line) { |text, (name, target)| text.gsub(name, target) } }
    end

    # `bool_from_request(request.GET, "include_predictions", False)`: a
    # project function handed a request mapping and a key reads that key
    # when its body looks the key up in the mapping (`params.get(key, ...)`,
    # `params[key]`), judged by its definition.
    MAPPING_HELPER_CALL_RE = /(?<![\w.])([A-Za-z_]\w*(?:\.[A-Za-z_]\w*)?)\s*\(\s*(?:self\.)?request\.(GET|POST|data|query_params)\s*,\s*[rf]?['"]([^'"]+)['"]/

    @mapping_helpers = Hash(Tuple(::String, Int32), Bool).new

    private def mapping_helper_params(code : ::String, filepath : ::String) : Array(Param)
      params = [] of Param
      return params unless code.includes?("request.")
      calls = code.scan(MAPPING_HELPER_CALL_RE)
      return params if calls.empty?
      source_cache = {filepath => view_file_index(filepath).content}
      import_map = callee_import_map(@django_base_path, filepath, source_cache[filepath])
      calls.each do |call|
        # A bare name follows re-exports (`from core.utils.common import
        # int_from_request` naming a function defined elsewhere).
        site = python_definition_site(filepath, call[1]).try { |file, name| view_file_index(file).defs[name]?.try { |at| {file, at[0] + 1} } } unless call[1].includes?('.')
        site ||= resolve_python_callee_definition(call[1], filepath, source_cache, import_map) || next
        reads = @mapping_helpers.fetch(site) { @mapping_helpers[site] = reads_key_from_mapping?(site[0], site[1]) }
        next unless reads
        params << Param.new(call[3], "", REQUEST_PARAM_FIELD_MAP[call[2]][1])
      end
      params
    end

    # Whether the function defined at `path:line` looks its second argument
    # up in its first, neither rebound in its body.
    private def reads_key_from_mapping?(path : ::String, line : Int32) : Bool
      lines = view_file_index(path).lines
      return false unless lines[line - 1]?.try(&.lstrip.matches?(/^(?:async\s+)?def\s/))
      body = parse_code_block(lines[(line - 1)..]) || return false
      header = extract_python_definition_header(body.split("\n"))
      args = header.match(/\((.*)\)/m).try { |m| split_python_arguments(m[1]) } || return false
      names = args.map(&.strip.split(/[:=]/, 2)[0].strip).reject { |name| name.empty? || name == "self" || name.starts_with?('*') }
      mapping, key = names[0]?, names[1]?
      return false unless mapping && key
      rebinds = /^\s*(?:#{mapping}|#{key})\s*(?:[-+*\/|&]|\/\/)?=(?!=)|^\s*(?:async\s+)?for\s+[^:]*(?<![\w.])(?:#{mapping}|#{key})\b[^:]*\sin\s|\bas\s+(?:#{mapping}|#{key})\b|(?<![\w.])(?:#{mapping}|#{key})\s*:=/m
      statements = body.split("\n")[1..].join('\n')
      return false if statements.matches?(rebinds)
      statements.matches?(/(?<![\w.])#{mapping}\s*(?:\.get(?:list)?\s*\(\s*#{key}\b|\[\s*#{key}\s*\])/)
    end

    # `return webhook_form(request, channel)`: a function view that hands its
    # `request` to a project function runs it to serve the request, so the
    # verbs it tests and the data it reads are the view's. Each comes back
    # as {verbs of the `request.method` branch calling it (nil outside one),
    # whether the call follows such a branch (it serves the other verbs),
    # its file, its body lines}, two calls deep.
    REQUEST_HELPER_CALL_RE = /(?<![\w.])([A-Za-z_]\w*(?:\.[A-Za-z_]\w*)?)\s*\(\s*request\s*[,)]/
    METHOD_BRANCH_RE       = /^\s*(?:if|elif)\b.*(?<![\w.])request\.method\b/

    private def request_helper_bodies(lines : Array(::String), filepath : ::String, depth : Int32,
                                      seen : Set(::String) = Set(::String).new) : Array(Tuple(Array(::String)?, Bool, ::String, Array(::String)))
      found = [] of Tuple(Array(::String)?, Bool, ::String, Array(::String))
      return found if depth > 1 || !lines.any?(&.includes?("request"))
      content = view_file_index(filepath).content
      source_cache = {filepath => content}
      import_map = callee_import_map(@django_base_path, filepath, content)
      after_branch = false
      lines.each_with_index do |raw, index|
        line = strip_python_comment(raw)
        after_branch ||= line.matches?(METHOD_BRANCH_RE)
        next unless line.includes?("request")
        line.scan(REQUEST_HELPER_CALL_RE) do |call|
          definition = resolve_python_callee_definition(call[1], filepath, source_cache, import_map) || next
          path, def_line = definition
          next unless seen.add?("#{path}:#{def_line}")
          helper_lines = view_file_index(path).lines
          next unless helper_lines[def_line - 1]?.try(&.lstrip.matches?(/^(?:async\s+)?def\s/))
          body = parse_code_block(helper_lines[(def_line - 1)..]) || next
          body_lines = body.split("\n")[1..]
          branch = enclosing_method_branch(lines, index)
          late = branch.nil? && after_branch
          found << {branch, late, path, body_lines}
          request_helper_bodies(body_lines, path, depth + 1, seen).each do |inner_branch, inner_late, inner_path, inner_lines|
            found << {inner_branch || branch, late || inner_late, inner_path, inner_lines}
          end
        end
      end
      found
    end

    # The verbs an `if request.method == "POST":` (or `in (...)`) header
    # governing line `index` selects; nil under none, an `else`, or a
    # negated test.
    private def enclosing_method_branch(lines : Array(::String), index : Int32) : Array(::String)?
      indent = Int32::MAX
      index.downto(0) do |current|
        stripped = lines[current].lstrip
        next if stripped.empty? || stripped.starts_with?('#')
        line_indent = lines[current].size - stripped.size
        next if current != index && line_indent >= indent
        indent = line_indent
        return if stripped.starts_with?("else")
        next unless stripped.matches?(METHOD_BRANCH_RE)
        test = stripped.split("request.method", 2)[1]
        return if test.matches?(/\A\s*(?:!=|not\s+in)/)
        verbs = test.split(':', 2)[0].scan(/['"]([A-Za-z]+)['"]/).map(&.[1].upcase).select { |verb| HTTP_METHODS.any? { |m| m.upcase == verb } }
        return verbs.empty? ? nil : verbs
      end
      nil
    end

    # `class X(A, mixins.B, C[Model], metaclass=M):` → ["A", "mixins.B", "C"].
    private def python_class_bases(header : ::String) : Array(::String)
      bases = [] of ::String
      open = header.byte_index('(') || return bases
      close = python_close_paren_byte(header.to_slice, open) || return bases
      split_python_arguments(header.byte_slice(open + 1, close - open - 1)).each do |base|
        base = base.strip
        next if base.includes?('=')
        base = base.sub(/\[[\s\S]*\z/, "").strip
        bases << base if base.matches?(/\A[A-Za-z_][A-Za-z0-9_.]*\z/)
      end
      bases
    end

    # Each method of a class body with the decorator source stacked above
    # it, as `{name, decorators, 0-based line within body_lines}`.
    private def each_python_class_method(body_lines : Array(::String), &)
      level = body_lines.compact_map do |line|
        stripped = line.lstrip
        line.size - stripped.size if stripped.starts_with?('@') || stripped.matches?(/\A(?:async\s+)?def\s/)
      end.min?
      return unless level

      pending = [] of ::String
      depth = 0
      body_lines.each_with_index do |line, offset|
        if depth > 0
          pending << line
          depth += python_paren_delta(line)
          next
        end
        stripped = line.lstrip
        next if stripped.empty? || stripped.starts_with?('#')
        indent = line.size - stripped.size
        if indent == level && stripped.starts_with?('@')
          pending << line
          depth = python_paren_delta(line)
          next
        end
        if indent == level && (method = stripped.match(/\A(?:async\s+)?def\s+([A-Za-z_][A-Za-z0-9_]*)\s*\(/))
          yield method[1], pending.join("\n"), offset
        end
        pending.clear if indent <= level
      end
    end

    # `@action(...)`, and the `@list_route(...)` / `@detail_route(...)` it
    # replaced in DRF 3.8 (still the API of projects that vendor DRF, like
    # Taiga): a list route is `detail=False`, a detail route `detail=True`.
    DRF_ACTION_DECORATOR_RE = /@(?:[A-Za-z_][A-Za-z0-9_]*\.)?(action|list_route|detail_route)\s*\(/

    # The argument text of an `@action(...)` decorator in `decorators`.
    private def drf_action_decorator_args(decorators : ::String) : ::String?
      drf_action_decorator(decorators).try(&.[1])
    end

    # The extra-action decorator in `decorators`, as {kind, argument text}.
    private def drf_action_decorator(decorators : ::String) : Tuple(::String, ::String)?
      call = decorators.match(DRF_ACTION_DECORATOR_RE) || return
      open = call.byte_end(0) - 1
      close = python_close_paren_byte(decorators.to_slice, open) || return
      {call[1], decorators.byte_slice(open + 1, close - open - 1)}
    end

    private def extract_drf_viewset_endpoints(route_base : ::String, filepath : ::String, class_name : ::String,
                                              trailing_slash : Bool = true,
                                              extra_routes = [] of Tuple(Bool, ::String, ::String),
                                              action_map : Array(Tuple(::String, ::String))? = nil) : Array(Endpoint)
      endpoints = [] of Endpoint
      chain = drf_class_chain(filepath, class_name)
      return endpoints if chain.empty?

      own = chain.first
      class_definition_line = own.line_index + 1
      lookup_param = chain.compact_map { |klass| drf_lookup_param(klass.codeblock) }.first? || "pk"
      # Mixins anywhere up the chain decide which standard actions exist.
      actions = default_drf_viewset_actions(chain.join(" ", &.header))

      # Python resolves a method on the nearest class that defines it, so
      # the first definition of a name wins and a base's is shadowed.
      defined = Set(::String).new
      method_sites = Hash(::String, Tuple(DrfClass, Array(::String), Int32)).new
      extra_actions = Hash(::String, DjangoDrfAction).new
      mappings = [] of Tuple(::String, ::String, ::String, DrfClass, Array(::String), Int32)
      chain.each do |klass|
        body_lines = klass.codeblock.split("\n")[1..]
        each_python_class_method(body_lines) do |method_name, decorators, offset|
          next unless defined.add?(method_name)
          method_sites[method_name] = {klass, body_lines, offset}

          method_actions = [] of DjangoDrfAction
          if decorator = drf_action_decorator(decorators)
            kind, args = decorator
            detail = kind == "action" ? args.matches?(/\bdetail\s*=\s*True\b/) : kind == "detail_route"
            # DRF: `url_path` defaults to the method name itself; only
            # `url_name` (the reverse() name) swaps `_` for `-`.
            url_path = normalize_django_route(extract_drf_action_url_path(args) || method_name)
            method_actions = extract_drf_action_methods(args).map { |verb| DjangoDrfAction.new(method_name, verb, detail, url_path) }
            extra_actions[method_name] = method_actions.first unless method_actions.empty?
          elsif mapping = decorators.match(/@([A-Za-z_][A-Za-z0-9_]*)\.mapping\.(get|post|put|patch|delete)\b/)
            mappings << {mapping[1], mapping[2].upcase, method_name, klass, body_lines, offset}
            next
          elsif action = drf_action_for_method(method_name)
            method_actions << action
          end

          method_actions.each do |drf_action|
            fill_drf_action(drf_action, klass, body_lines, offset, chain)
            actions.reject! { |existing| existing.method == drf_action.method && existing.detail == drf_action.detail && existing.path == drf_action.path }
            actions << drf_action
          end
        end
      end

      # `@download.mapping.post def upload(...)`: another verb on the
      # `download` action's route, served by `upload`.
      mappings.each do |target, verb, method_name, klass, body_lines, offset|
        base = extra_actions[target]? || next
        drf_action = DjangoDrfAction.new(method_name, verb, base.detail, base.path)
        fill_drf_action(drf_action, klass, body_lines, offset, chain)
        actions.reject! { |existing| existing.method == verb && existing.detail == base.detail && existing.path == base.path }
        actions << drf_action
      end

      # A route the router adds is served when the viewset has the method
      # (DRF's `get_method_map` skips the ones it lacks).
      extra_routes.each do |detail, verb, method_name|
        klass, body_lines, offset = method_sites[method_name]? || next
        next unless route_kwargs_fit?(body_lines, offset, detail, lookup_param)
        next if actions.any? { |existing| existing.method == verb && existing.detail == detail && existing.path.empty? }
        drf_action = DjangoDrfAction.new(method_name, verb, detail, "")
        fill_drf_action(drf_action, klass, body_lines, offset, chain)
        actions << drf_action
      end

      # A method named after a verb (`def patch(self, request)`) is what
      # `View.dispatch` calls for that verb on every route the router built
      # for the viewset, when no action is mapped to it there.
      routed = actions.select(&.path.empty?).map(&.detail).uniq!
      %w[get post put patch delete].each do |verb_name|
        klass, body_lines, offset = method_sites[verb_name]? || next
        verb = verb_name.upcase
        routed.each do |detail|
          next unless route_kwargs_fit?(body_lines, offset, detail, lookup_param)
          next if actions.any? { |existing| existing.method == verb && existing.detail == detail && existing.path.empty? }
          drf_action = DjangoDrfAction.new(verb_name, verb, detail, "")
          fill_drf_action(drf_action, klass, body_lines, offset, chain)
          actions << drf_action
        end
      end

      # `as_view({...})` binds exactly its verbs, each to the named method,
      # on the one URL `route_base` then is.
      if action_map
        detail = route_base.includes?('<') || route_base.includes?('{')
        actions = action_map.compact_map do |verb, name|
          site = method_sites[name]?
          next unless site || actions.any?(&.name.==(name))
          drf_action = DjangoDrfAction.new(name, verb, detail, "")
          site.try { |klass, body_lines, offset| fill_drf_action(drf_action, klass, body_lines, offset, chain) }
          drf_action
        end
      end

      # View.dispatch refuses any verb missing from `http_method_names`.
      if allowed = chain.compact_map(&.codeblock.match(DRF_HTTP_METHOD_NAMES_RE)).first?
        verbs = allowed[1].scan(/['"]([A-Za-z]+)['"]/).map(&.[1].upcase)
        actions.select! { |action| verbs.includes?(action.method) }
      end

      # A standard action left to its mixin, or handed back to it
      # (`super().list(request)`), runs DRF's own body, which reads the
      # queryset: `list` through `get_queryset()`, a detail action through
      # `get_object()`, which calls it in turn.
      queryset_reads = {} of Bool => Array(Param)
      actions.each do |action|
        next unless action.name.in?("list", "create", "retrieve", "update", "partial_update", "destroy")
        if action.handler
          _, body_lines, offset = method_sites[action.name]? || next
          next unless parse_code_block(body_lines[offset..]).try(&.matches?(/\bsuper\(\s*\)\.#{action.name}\s*\(/))
        end
        # The mixin's `create` / `update` validate the request body.
        if action.name.in?("create", "update", "partial_update")
          action.body_params.concat drf_serializer_params(STOCK_SERIALIZER_CALL, own.filepath, chain, action.name, action.method)
          next if action.name == "create"
        end
        calls = action.detail ? "self.get_object()\nself.get_queryset()" : "self.get_queryset()"
        reads = queryset_reads[action.detail] ||= cbv_body_params(calls, own.filepath, chain, "GET")
        action.params.concat reads
        if action.name == "list"
          action.params.concat pagination_params(chain, action.name)
          action.params.concat drf_backend_params(chain, action.name)
        elsif filters_object?(chain)
          action.params.concat drf_backend_params(chain, action.name)
        end
      end

      actions.each do |action|
        endpoint_path = action_map ? route_base : drf_action_path(route_base, lookup_param, action, trailing_slash)
        params = filter_params(action.method, action.params) + action.body_params
        params << Param.new(lookup_param, "", "path") if action.detail && !action_map
        params = dedupe_params(params)
        source_path = action.filepath || own.filepath
        details = Details.new(PathInfo.new(source_path, action.definition_line || class_definition_line))
        # An action a base class serves still runs on this viewset, with
        # its permissions: the viewset class is the endpoint's code too.
        details.add_path(PathInfo.new(own.filepath, class_definition_line)) if action.handler.try { |name| !name.starts_with?("#{own.name}.") }
        endpoint = Endpoint.new(endpoint_path, action.method, params, details)
        # A standard action inherited from DRF itself has no body in the
        # project to point at, so it gets no handler.
        if (handler_name = action.handler) && (line = action.definition_line)
          endpoint.handler = Handler.new(handler_name, source_path, line)
        end
        action.callees.each { |callee| endpoint.push_callee(callee) }
        endpoints << endpoint
      end

      endpoints
    end

    # Whether the method `offset` lines into a class body can take the
    # kwargs a route passes it: none on the list route, the lookup on the
    # detail route. `def delete(self, request, id)` serves only the detail
    # route of a viewset looked up by `id`.
    private def route_kwargs_fit?(body_lines : Array(::String), offset : Int32, detail : Bool, lookup : ::String) : Bool
      header, _ = python_call_span(body_lines, offset, body_lines[offset])
      params, defaults = python_signature(header)
      required = params[1..]? || [] of ::String # after `request`
      required = required.reject { |param| defaults.has_key?(param) }
      if detail
        (required - [lookup]).empty? && (params.includes?(lookup) || header.includes?("**"))
      else
        required.empty?
      end
    end

    # Point `drf_action` at the method `offset` lines into `klass`'s body:
    # its definition site, handler name, params and callees.
    private def fill_drf_action(drf_action : DjangoDrfAction, klass : DrfClass, body_lines : Array(::String), offset : Int32,
                                chain : Array(DrfClass))
      drf_action.definition_line = klass.line_index + offset + 2
      drf_action.filepath = klass.filepath
      drf_action.handler = "#{klass.name}.#{drf_action.name}"
      codeblock = parse_code_block(body_lines[offset..]) || return
      input_lines = Noir::PythonMethodGuard.lines_for(codeblock.lines, drf_action.method, request_argument: true)
      fold_python_continuations(input_lines).each do |body_line|
        drf_action.params.concat extract_params_from_line(body_line, [drf_action.method])
      end
      input_code = input_lines.join('\n')
      # What the action's serializer reads is its body, whatever the verb
      # (`ChangeLogMessageSerializer(data=request.data)` on DELETE), unless
      # the body branches on the verb and the binding may be another's.
      serializer_params = drf_serializer_params(input_code, klass.filepath, chain, drf_action.name, drf_action.method)
      (input_code.includes?("request.method") ? drf_action.params : drf_action.body_params).concat serializer_params
      drf_action.params.concat cbv_body_params(input_code, klass.filepath, chain, drf_action.method, action: drf_action.name)
      # A DELETE action's own body reads, unless it branches on the verb
      # and they may be another's.
      if drf_action.method == "DELETE" && !input_code.includes?("request.method")
        drf_action.body_params.concat drf_filter_params(drf_action.method, drf_action.params)
      end
      if input_code.matches?(/\bself\.filter_queryset\s*\(/) || (input_code.matches?(/\bself\.get_object\s*\(/) && filters_object?(chain))
        drf_action.params.concat drf_backend_params(chain, drf_action.name)
      end
      if paginates?(input_code, klass.filepath, body_lines, offset)
        drf_action.params.concat pagination_params(chain, drf_action.name)
      end
      drf_action.callees = build_callees_from(
        codeblock,
        klass.line_index + offset + 1,
        klass.filepath,
        definition_base_path: @django_base_path,
        source: read_file_content(klass.filepath)
      )
    end

    PAGINATE_CALL_RE = /\bself\.paginate_queryset\s*\(/

    # Whether the action `offset` lines into `body_lines` pages its result
    # itself: its body calls `self.paginate_queryset`, or a project
    # decorator stacked on it does (`@paginate` wrapping the queryset the
    # action returns). The stock list is handled with the other mixin actions.
    private def paginates?(codeblock : ::String, filepath : ::String, body_lines : Array(::String), offset : Int32) : Bool
      return true if codeblock.matches?(PAGINATE_CALL_RE)
      def_indent = body_lines[offset].size - body_lines[offset].lstrip.size
      index = offset - 1
      while index >= 0
        line = body_lines[index]
        stripped = line.lstrip
        break if stripped.empty?
        indent = line.size - stripped.size
        break if indent <= def_indent && !stripped.starts_with?('@') && !stripped.starts_with?(')')
        if indent == def_indent && (name = stripped.match(/\A@([A-Za-z_]\w*)\s*$/).try(&.[1]))
          if (site = python_definition_site(filepath, name)) && File.file?(site[0])
            lines = read_file_content(site[0]).split("\n")
            def_re = /^(?:async\s+)?def\s+#{Regex.escape(site[1])}\s*\(/
            if (def_index = lines.index(&.matches?(def_re))) && parse_code_block(lines[def_index..]).try(&.matches?(PAGINATE_CALL_RE))
              return true
            end
          end
        end
        index -= 1
      end
      false
    end

    # The query parameters the view's `pagination_class` reads, with DRF's
    # defaults for the paginator it builds on (`page`; `limit` / `offset`;
    # `cursor`) unless a class in its chain renames or drops one. The
    # action's own `@action(pagination_class=...)` comes first.
    private def pagination_params(chain : Array(DrfClass), action : ::String) : Array(Param)
      params = [] of Param
      binding = action_kwarg(chain, action, "pagination_class") || class_attribute(chain, "pagination_class") || drf_setting("DEFAULT_PAGINATION_CLASS")
      return params unless binding
      paginator = configured_class(*binding)
      kinds = configured_bases(binding[1], paginator)
      attrs = {} of ::String => ::String?
      if kinds.includes?("LimitOffsetPagination")
        attrs["limit_query_param"] = "limit"
        attrs["offset_query_param"] = "offset"
      elsif kinds.includes?("CursorPagination")
        attrs["cursor_query_param"] = "cursor"
        attrs["page_size_query_param"] = nil
      elsif kinds.includes?("PageNumberPagination")
        attrs["page_query_param"] = "page"
        attrs["page_size_query_param"] = nil
      else
        return params
      end
      # The nearest class setting an attribute wins.
      uncertain = Set(::String).new
      paginator.reverse_each do |base|
        scope(base).attributes.each do |key, value|
          next unless attrs.has_key?(key)
          if value == "None" || (literal = quoted_name(value))
            attrs[key] = literal
            uncertain.delete(key)
          else
            uncertain << key
          end
        end
      end
      # Page-number and cursor pagination return before reading the page
      # token if the page size is disabled and the client cannot supply it.
      if attrs.has_key?("page_size_query_param") && !attrs["page_size_query_param"] && !uncertain.includes?("page_size_query_param") && !class_method(paginator, "get_page_size")
        size = class_attribute(paginator, "page_size") || drf_setting("PAGE_SIZE")
        return params if size && size[1].in?("None", "0")
      end
      attrs.each do |key, name|
        next unless name
        param = Param.new(name, "", "query")
        param.tags << Tag.new("conditional", "The paginator selects the query parameter name at runtime.", TAGGER) if uncertain.includes?(key)
        params << param
      end
      params
    end

    private def default_drf_viewset_actions(class_define_line : ::String) : Array(DjangoDrfAction)
      actions = [] of DjangoDrfAction

      if class_define_line.includes?("ReadOnlyModelViewSet")
        actions << DjangoDrfAction.new("list", "GET", false, "")
        actions << DjangoDrfAction.new("retrieve", "GET", true, "")
      elsif class_define_line.includes?("ModelViewSet")
        actions << DjangoDrfAction.new("list", "GET", false, "")
        actions << DjangoDrfAction.new("create", "POST", false, "")
        actions << DjangoDrfAction.new("retrieve", "GET", true, "")
        actions << DjangoDrfAction.new("update", "PUT", true, "")
        actions << DjangoDrfAction.new("partial_update", "PATCH", true, "")
        actions << DjangoDrfAction.new("destroy", "DELETE", true, "")
      end

      actions << DjangoDrfAction.new("list", "GET", false, "") if class_define_line.includes?("ListModelMixin")
      actions << DjangoDrfAction.new("create", "POST", false, "") if class_define_line.includes?("CreateModelMixin")
      actions << DjangoDrfAction.new("retrieve", "GET", true, "") if class_define_line.includes?("RetrieveModelMixin")
      actions << DjangoDrfAction.new("update", "PUT", true, "") if class_define_line.includes?("UpdateModelMixin")
      actions << DjangoDrfAction.new("partial_update", "PATCH", true, "") if class_define_line.includes?("UpdateModelMixin")
      actions << DjangoDrfAction.new("destroy", "DELETE", true, "") if class_define_line.includes?("DestroyModelMixin")

      actions
    end

    private def drf_action_for_method(method_name : ::String) : DjangoDrfAction?
      case method_name
      when "list"
        DjangoDrfAction.new(method_name, "GET", false, "")
      when "create"
        DjangoDrfAction.new(method_name, "POST", false, "")
      when "retrieve"
        DjangoDrfAction.new(method_name, "GET", true, "")
      when "update"
        DjangoDrfAction.new(method_name, "PUT", true, "")
      when "partial_update"
        DjangoDrfAction.new(method_name, "PATCH", true, "")
      when "destroy"
        DjangoDrfAction.new(method_name, "DELETE", true, "")
      end
    end

    private def extract_python_definition_header(lines : Array(::String)) : ::String
      header = [] of ::String
      delta = 0

      lines.each do |line|
        header << line.strip
        delta += python_paren_delta(line)
        break if delta <= 0 && line.includes?(":")
      end

      header.join(" ")
    end

    private def parse_python_class_codeblock(lines : Array(::String)) : ::String?
      return if lines.empty?

      class_indent = lines[0].size - lines[0].lstrip.size
      collected = [] of ::String
      delta = 0
      index = 0
      header_closed = false

      while index < lines.size
        line = lines[index]
        collected << line
        delta += python_paren_delta(line)
        index += 1

        if delta <= 0 && line.includes?(":")
          header_closed = true
          break
        end
      end
      return unless header_closed

      while index < lines.size
        line = lines[index]
        if line.strip.empty?
          collected << line
          index += 1
          next
        end

        indent = line.size - line.lstrip.size
        break if indent <= class_indent

        collected << line
        index += 1
      end

      collected.join("\n").strip
    end

    private def extract_drf_action_methods(args : ::String) : Array(::String)
      methods_match = args.match(/\bmethods\s*=\s*(\[[^\]]*\]|\([^\)]*\)|[rf]?['"][^'"]+['"])/)
      return ["GET"] unless methods_match

      methods = methods_match[1].scan(/[rf]?['"]([^'"]+)['"]/).map(&.[1].upcase)
      methods.empty? ? ["GET"] : methods
    end

    private def extract_drf_action_url_path(args : ::String) : ::String?
      url_path_match = args.match(/\burl_path\s*=\s*[rf]?['"]([^'"]+)['"]/)
      url_path_match ? url_path_match[1] : nil
    end

    # The class attribute, not `self.lookup_field = "slug"` set inside one
    # action (Taiga's `retrieve` for `by_slug`), nor a method-local
    # `lookup_field = ...`: the router reads the class body's own line.
    private def drf_lookup_param(class_codeblock : ::String) : ::String?
      body_line = class_codeblock.each_line.skip(1).find { |line| !line.blank? } || return
      indent = body_line[0, body_line.size - body_line.lstrip.size]
      %w[lookup_url_kwarg lookup_field].each do |attr|
        class_codeblock.each_line do |line|
          next if !line.starts_with?(indent) || line[indent.size]?.try(&.ascii_whitespace?)
          if value = line.match(/\A\s*#{attr}\s*=\s*[rf]?['"]([^'"]+)['"]/)
            return value[1]
          end
        end
      end
      nil
    end

    private def drf_action_path(route_base : ::String, lookup_param : ::String, action : DjangoDrfAction,
                                trailing_slash : Bool) : ::String
      parts = [route_base]
      parts << "{#{lookup_param}}" if action.detail
      parts << action.path unless action.path.empty?
      path = join_url_parts(parts)
      trailing_slash ? ensure_trailing_slash(path) : path
    end

    private def join_url_parts(parts : Array(::String)) : ::String
      cleaned = parts.map(&.strip).reject(&.empty?)
      return "/" if cleaned.empty?

      "/#{cleaned.join("/")}".gsub(/\/+/, "/")
    end

    private def join_url_parts(*parts : ::String) : ::String
      join_url_parts(parts.to_a)
    end

    private def ensure_trailing_slash(path : ::String) : ::String
      return "/" if path.empty?
      path.ends_with?("/") ? path : "#{path}/"
    end

    private def dedupe_params(params : Array(Param)) : Array(Param)
      deduped = [] of Param
      params.each do |param|
        next if deduped.any? { |existing| existing.name == param.name && existing.param_type == param.param_type }
        deduped << param
      end

      deduped
    end

    private def resolve_django_view_reference(view_ref : ::String, package_map) : Tuple(::String, ::String)?
      dotted_as_names_split = view_ref.split(".")

      dotted_as_names_split.each_with_index do |name, index|
        next unless package_map.has_key?(name)

        filepath, package_type = package_map[name]
        # The import graph records a package *directory* import with an
        # empty file path (`find_imported_package` only ever fills `py_path`
        # for a module file). Handing that back as a resolution made the
        # callers read `""` and abort the entire analyzer with "Error opening
        # file with mode 'r': ''" — one unresolvable view in one urlconf took
        # every Django endpoint in the project down with it. The sibling
        # `resolve_django_view_target` has always guarded this; treat an
        # empty path as "not resolved" here too and let the caller fall back
        # to the plain GET endpoint.
        next if filepath.empty?

        function_or_class_name = name
        if package_type == PackageType::FILE && index + 1 < dotted_as_names_split.size
          function_or_class_name = dotted_as_names_split[index + 1]
        end

        return {filepath, function_or_class_name}
      end

      nil
    end

    private def append_code_path(details : Details, path_info : PathInfo)
      return if details.code_paths.any? { |existing| existing == path_info }
      details.add_path(path_info)
    end

    # Map a `django.views.decorators.http` restrictor decorator line to
    # the exact HTTP verbs it allows, or nil when the decorator isn't a
    # method restrictor. These decorators define the allowed-method set
    # authoritatively (everything else 405s), so the caller uses the
    # result to REPLACE the implicit GET default rather than add to it.
    private def extract_django_require_methods(decorator : ::String) : Array(::String)?
      if match = decorator.match(/@\s*(?:\w+\.)*require_http_methods\s*\(\s*(?:request_method_list\s*=\s*)?[\[(]([^\])]*)[\])]/)
        methods = [] of ::String
        match[1].scan(/[rf]?['"]([A-Za-z]+)['"]/) do |m|
          verb = m[1].upcase
          methods << verb if HTTP_METHODS.any? { |hm| hm.upcase == verb }
        end
        return methods.empty? ? nil : methods
      end

      # `@require_POST` / `@require_GET` — verb embedded in the name.
      if match = decorator.match(/@\s*(?:\w+\.)*require_(GET|POST|HEAD)\b/i)
        return [match[1].upcase]
      end

      # `@require_safe` allows GET + HEAD.
      if decorator.matches?(/@\s*(?:\w+\.)*require_safe\b/)
        return ["GET", "HEAD"]
      end

      # DRF `@api_view([...])` / `@api_view(http_method_names=[...])`:
      # the list is authoritative and a bare `@api_view()` means GET only.
      if match = decorator.match(/@\s*(?:\w+\.)*api_view\b\s*(?:\((.*)\))?/)
        args = match[1]?.to_s.strip
        return ["GET"] if args.empty?
        if list = args.match(/\A(?:http_method_names\s*=\s*)?[\[(]([^\])]*)[\])]/)
          methods = [] of ::String
          list[1].scan(/['"]([A-Za-z]+)['"]/) do |m|
            verb = m[1].upcase
            methods << verb if HTTP_METHODS.any? { |hm| hm.upcase == verb }
          end
          return methods.empty? ? nil : methods
        end
      end

      nil
    end

    # Extract parameters from a line of code
    def extract_params_from_line(line : ::String, endpoint_methods : Array(::String), cleaned_data = true)
      suspicious_params = Array(Param).new

      if line.includes? "request."
        REQUEST_PARAM_FIELD_PATTERNS.each do |field_pattern|
          field_name, field_methods, param_type, bracket_re, get_re, in_re = field_pattern
          # Both shapes: `META.get("HTTP_X", META["REMOTE_ADDR"])` holds two.
          matches = line.scan(bracket_re).concat(line.scan(get_re))
          matches.concat(line.scan(in_re)) if line.includes?(" in ")

          unless matches.empty?
            matches.each do |match|
              next if match.size != 2
              param_name = match[1]
              if field_name == "META"
                header_name = meta_header_name(param_name)
                next unless header_name
                param_name = header_name
              end

              # If a specific parameter is found, allow the corresponding methods
              unless field_methods.nil?
                field_methods.each do |field_method|
                  if !endpoint_methods.includes? field_method
                    endpoint_methods << field_method
                  end
                end
              end

              suspicious_params << Param.new(param_name, "", param_type)
            end
          end
        end
      end

      if cleaned_data && line.includes?("form.cleaned_data")
        matches = line.scan(/form\.cleaned_data\[[rf]?['"]([^'"]*)['"]\]/)
        if matches.empty?
          matches = line.scan(/form\.cleaned_data\.get\([rf]?['"]([^'"]*)['"]/)
        end

        unless matches.empty?
          matches.each do |match|
            next if match.size != 2
            suspicious_params << Param.new(match[1], "", "form")
          end
        end
      end

      suspicious_params
    end

    # A `request.META` key as the header the client sends: the WSGI environ
    # spells `X-Forwarded-For` as `HTTP_X_FORWARDED_FOR`, and Content-Type
    # and Content-Length without the prefix. Any other key (REMOTE_ADDR,
    # SERVER_NAME, ...) is server state, not a request header: nil.
    private def meta_header_name(key : ::String) : ::String?
      return key.downcase.tr("_", "-") if key.in?("CONTENT_TYPE", "CONTENT_LENGTH")
      http_header_name(key)
    end

    # DRF parses the body of a DELETE into `request.data` as it does for
    # POST, so what a DRF view's DELETE handler reads from it is its input.
    private def drf_filter_params(method : ::String, params : Array(Param)) : Array(Param)
      filter_params(method.upcase == "DELETE" ? "POST" : method, params)
    end

    # Filter parameters based on HTTP method
    def filter_params(method : ::String, params : Array(Param))
      filtered_params = Array(Param).new
      upper_method = method.upcase

      params.each do |param|
        is_supported_param = false
        support_methods = REQUEST_PARAM_TYPE_MAP.fetch(param.param_type, nil)
        if support_methods.nil?
          is_supported_param = true
        else
          support_methods.each do |support_method|
            if upper_method == support_method.upcase
              is_supported_param = true
            end
          end
        end

        filtered_params.each do |filtered_param|
          if filtered_param.name == param.name && filtered_param.param_type == param.param_type
            is_supported_param = false
            break
          end
        end

        if is_supported_param
          filtered_params << param
        end
      end

      filtered_params
    end

    module PackageType
      FILE = 0
      CODE = 1
    end

    struct DjangoUrls
      include JSON::Serializable
      property prefix, filepath, basepath
      # The url list read from the file: `urlpatterns`, or a list another
      # urlconf imports by name (`from pretix.urls import common_patterns`).
      property settings_file : ::String?
      property list_name : ::String

      def initialize(@prefix : ::String, @filepath : ::String, @basepath : ::String, @list_name : ::String = "urlpatterns", @settings_file : ::String? = nil)
        if !File.directory? @basepath
          raise "The basepath for DjangoUrls (#{@basepath}) does not exist or is not a directory."
        end
      end
    end

    struct DjangoView
      include JSON::Serializable
      property prefix, filepath, name

      def initialize(@prefix : ::String, @filepath : ::String, @name : ::String)
        if !File.directory? @filepath
          raise "The filepath for DjangoView (#{@filepath}) does not exist."
        end
      end
    end

    struct DjangoDrfRegistration
      property prefix, view_ref, trailing_slash
      getter? prefix_unresolved : Bool
      property extra_routes = [] of Tuple(Bool, ::String, ::String)

      def initialize(@prefix : ::String, @view_ref : ::String, @trailing_slash : Bool = true, @prefix_unresolved = false)
      end
    end

    class DjangoDrfAction
      property name, method, detail, path, params, definition_line, callees, filepath, handler
      property body_params = [] of Param

      @definition_line : Int32?
      @filepath : ::String?
      @handler : ::String?

      def initialize(@name : ::String,
                     @method : ::String,
                     @detail : Bool,
                     @path : ::String,
                     @params = [] of Param,
                     @definition_line = nil,
                     @callees = [] of Callee)
      end
    end
  end
end
