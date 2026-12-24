require "../../engines/python_engine"

module Analyzer::Python
  # Reference: https://docs.masoniteproject.com/features/routing
  #
  # Masonite (current v4/v5 API) routes live in `routes/web.py` (and
  # sibling `routes/*.py` modules such as `routes/api.py`) as a plain
  # list assigned to `ROUTES`, built from classmethods on
  # `masonite.routes.Route`:
  #
  #   Route.get/post/put/patch/delete/options(url, controller, **opts)
  #   Route.any(url, controller)                    -> all six verbs
  #   Route.match([methods], url, controller)
  #   Route.group([...routes...], prefix=, middleware=, name=, domain=)
  #   Route.resource(base_url, controller)           -> 7 REST routes
  #   Route.api(base_url, controller)                -> 5 REST-API routes
  #   Route.view(url, template, data)                -> GET, no controller
  #   Route.redirect/permanent_redirect(url, new)    -> GET, no controller
  #
  # `controller` is either the documented string binding
  # (`'WelcomeController@show'`, defaulting to `__call__` with no `@`)
  # or a direct class/method reference (`WelcomeController.show`) — both
  # are handled. `Route.fallback(...)` (a catch-all with no concrete
  # path) and route `.name(...)`/`.domain(...)` are intentionally not
  # modeled — they carry no attack-surface information Noir tracks.
  #
  # NOTE — Masonite ≤3 used a different, now-legacy routing API: bare
  # `Get`/`Post`/`RouteGroup` classes imported directly from
  # `masonite.routes` (e.g. `Get('/x', 'C@m')`,
  # `RouteGroup([...], prefix=...)`) with controllers resolved under
  # `app/http/controllers`. That shape is NOT handled here; this
  # analyzer targets the current `Route.*` DSL used by the official
  # project skeleton (MasoniteFramework/cookie-cutter, `app/controllers`)
  # and current docs. A legacy-style project still gets detected as
  # Masonite (the detector only looks for `masonite` imports) but yields
  # no routes from this analyzer.
  class Masonite < PythonEngine
    analyzer_for "python_masonite"

    HTTP_VERB_METHODS = {
      "get"     => ["GET"],
      "post"    => ["POST"],
      "put"     => ["PUT"],
      "patch"   => ["PATCH"],
      "delete"  => ["DELETE"],
      "options" => ["OPTIONS"],
    }
    ANY_METHODS = ["GET", "POST", "PUT", "PATCH", "DELETE", "OPTIONS"]

    # Verbs recognized while scanning `Route.<verb>(...)` call sites.
    # Anything else (`.compile`, `.set_controller_locations`,
    # `.fallback`, `.default`, ...) is deliberately left unmatched.
    ROUTE_CALL_VERBS = Set{
      "get", "post", "put", "patch", "delete", "options",
      "any", "match", "group", "resource", "api", "view",
      "redirect", "permanent_redirect",
    }

    # `Route.resource(base_url, controller)` — see
    # `masonite.routes.Route.resource`: seven conventional REST routes.
    RESOURCE_ACTIONS = [
      {["GET"], "", "index"},
      {["GET"], "/create", "create"},
      {["POST"], "", "store"},
      {["GET"], "/@id", "show"},
      {["GET"], "/@id/edit", "edit"},
      {["PUT", "PATCH"], "/@id", "update"},
      {["DELETE"], "/@id", "destroy"},
    ]

    # `Route.api(base_url, controller)` — API-style subset (no
    # create/edit HTML forms).
    API_RESOURCE_ACTIONS = [
      {["GET"], "", "index"},
      {["POST"], "", "store"},
      {["GET"], "/@id", "show"},
      {["PUT", "PATCH"], "/@id", "update"},
      {["DELETE"], "/@id", "destroy"},
    ]

    @masonite_base_path : ::String = ""
    @controller_file_cache = Hash(::String, ::String?).new

    def analyze
      endpoints = [] of Endpoint

      masonite_route_files.each do |file, base_path|
        @masonite_base_path = base_path
        content = read_file_content(file)
        extract_route_endpoints(content, file).each { |endpoint| endpoints << endpoint }
      end

      extract_static_endpoints.each { |endpoint| endpoints << endpoint }

      endpoints
    end

    # `routes/*.py` files that actually pull in Masonite's routing DSL —
    # scoped this way (directory convention + a genuine import signal +
    # actual `Route.` usage) so a same-named `routes/web.py` belonging to
    # a different framework in the same repo/monorepo is never touched.
    private def masonite_route_files : Array({::String, ::String})
      files = [] of {::String, ::String}

      python_source_files.each do |file|
        relative = base_relative_path(file)
        next unless relative.includes?("/routes/") || relative.starts_with?("routes/")

        content = read_file_content(file)
        next unless content.matches?(/\bfrom\s+masonite(\.routes)?\s+import\b/) || content.matches?(/\bimport\s+masonite\.routes\b/)
        next unless content.includes?("Route.")

        files << {file, python_base_path_for(file)}
      end

      files
    end

    private def extract_route_endpoints(content : ::String, route_file : ::String) : Array(Endpoint)
      endpoints = [] of Endpoint
      calls = Noir::PythonSourceIndex.parse(content).calls
      calls.each do |call|
        next unless call.receiver == "Route" && ROUTE_CALL_VERBS.includes?(call.name)
        next if call.name == "group"
        prefix = accumulated_prefix(call, calls)
        line = call.row + 1
        case call.name
        when "resource", "api"
          base = call.argument(0, "base_url").try(&.literal) || next
          controller = call.argument(1, "controller").try(&.literal) || next
          actions = call.name == "api" ? API_RESOURCE_ACTIONS : RESOURCE_ACTIONS
          actions.each do |methods, suffix, action|
            endpoints.concat build_endpoints_for_route(prefix, "#{base}#{suffix}", methods, "#{controller}@#{action}", route_file, line)
          end
        when "view", "redirect", "permanent_redirect"
          url = call.argument(0, "url").try(&.literal) || next
          endpoints.concat build_endpoints_for_route(prefix, url, ["GET"], nil, route_file, line)
        else
          position = call.name == "match" ? 1 : 0
          methods = case call.name
                    when "match"
                      call.argument(0, "methods").try(&.strings).try(&.map(&.upcase))
                    when "any" then ANY_METHODS
                    else            HTTP_VERB_METHODS[call.name]?
                    end
          next if methods.nil? || methods.empty?
          url = call.argument(position, "url").try(&.literal) || next
          controller = call.argument(position + 1, "controller") || next
          endpoints.concat build_endpoints_for_route(prefix, url, methods, controller.value, route_file, line)
        end
      end
      endpoints
    end

    # Follow enclosing calls through nested Route.group lists.
    private def accumulated_prefix(call : Noir::PythonSourceIndex::Call, calls : Array(Noir::PythonSourceIndex::Call)) : ::String
      chain = [] of ::String
      while parent = call.parent
        call = calls[parent]
        next unless call.receiver == "Route" && call.name == "group"
        call.args.find(&.keyword.==("prefix")).try(&.literal).try { |prefix| chain << prefix }
      end
      chain.reverse.reduce("") { |acc, part| Helper.normalized_join(acc, part) }
    end

    private def build_endpoints_for_route(prefix : ::String,
                                          url : ::String,
                                          methods : Array(::String),
                                          controller_raw : ::String?,
                                          route_file : ::String,
                                          line : Int32) : Array(Endpoint)
      endpoints = [] of Endpoint
      full_url = Noir::URLPath.normalize(Helper.normalized_join(prefix, url), Noir::URLPath::SIGIL_SEGMENT, collapse: true, trim: true)
      path_params = Noir::URLPath.names(url, Noir::URLPath::SIGIL_SEGMENT).reject!(&.empty?).map { |name| Param.new(name, "", "path") }
      resolved = controller_raw ? parse_controller_ref(controller_raw) : nil

      methods.each do |http_method|
        if resolved
          class_name, method_name = resolved
          if endpoint = build_endpoint_from_controller(full_url, http_method, class_name, method_name, path_params)
            endpoints << endpoint
            next
          end
        end

        details = Details.new(PathInfo.new(route_file, line))
        endpoint = Endpoint.new(full_url, http_method, [] of Param, details)
        path_params.each { |param| endpoint.push_param(param) }
        endpoints << endpoint
      end

      endpoints
    end

    private def build_endpoint_from_controller(url : ::String,
                                               http_method : ::String,
                                               class_name : ::String,
                                               method_name : ::String,
                                               path_params : Array(Param)) : Endpoint?
      filepath = find_controller_class_file(class_name, @masonite_base_path)
      return unless filepath

      content = read_file_content(filepath)
      syntax = Noir::PythonSourceIndex.parse(content)
      klass = syntax.classes.find(&.name.==(class_name)) || return
      function = syntax.functions.find { |decl| decl.scope == klass.row && decl.name == method_name } || return
      method_block = content.lines[function.row..function.end_row].join('\n')
      definition_line = function.row + 1

      details = Details.new(PathInfo.new(filepath, definition_line))
      endpoint = Endpoint.new(url, http_method, [] of Param, details)
      path_params.each { |param| endpoint.push_param(param) }
      extract_masonite_params(method_block).each { |param| endpoint.push_param(param) }

      build_callees_from(
        method_block,
        function.row,
        filepath,
        definition_base_path: @masonite_base_path,
        source: content
      ).each { |callee| endpoint.push_callee(callee) }

      endpoint
    end

    # Resolve `'ControllerName@method'` / `'ns.ControllerName@method'`
    # (string binding, defaulting to `__call__` with no `@method`) or a
    # bare `ControllerName.method` / `ControllerName` reference (class
    # binding) into `{class_name, method_name}`.
    #
    # `raw` is either real Python source text (a quoted string literal or
    # a bare dotted expression) or the synthetic `"Name@action"` text
    # `extract_route_endpoints` builds for `Route.resource`/`Route.api`
    # expansion — already unquoted, so it's accepted as-is when it has
    # the same `Name@method` shape a quoted string would decode to.
    private def parse_controller_ref(raw : ::String) : Tuple(::String, ::String)?
      expr = raw.strip
      synthetic = expr.matches?(/\A[A-Za-z_][A-Za-z0-9_.]*@[A-Za-z_][A-Za-z0-9_]*\z/) ? expr : nil

      if str = Helper.extract_python_string(expr) || synthetic
        left, _, right = str.partition("@")
        class_name = left.split(".").last?
        return unless class_name
        return if class_name.empty?
        return {class_name, right.empty? ? "__call__" : right}
      end

      if m = expr.match(/\A([A-Za-z_][A-Za-z0-9_]*)(?:\.([A-Za-z_][A-Za-z0-9_]*))?\z/)
        return {m[1], m[2]? || "__call__"}
      end

      nil
    end

    # Find the file defining `class <class_name>` — Masonite's own
    # resolution walks a configurable `controllers.location` (default
    # `app/controllers`), which Noir doesn't model as project
    # configuration; a project-wide class-name search is the practical
    # equivalent given every real Masonite project (including the
    # official skeleton) names the file after the class.
    #
    # `preferred_base` (the calling route file's own configured base
    # path) is ranked first so a multi-base scan of several independent
    # services never resolves service B's route to service A's
    # same-named controller — only falling back to a cross-base match
    # when nothing in the route's own base defines the class.
    private def find_controller_class_file(class_name : ::String, preferred_base : ::String) : ::String?
      cache_key = "#{preferred_base}::#{class_name}"
      return @controller_file_cache[cache_key] if @controller_file_cache.has_key?(cache_key)

      target_basename = "#{class_name}.py"

      candidates = python_source_files.select do |file|
        File.basename(file) == target_basename || base_relative_path(file).includes?("/controllers/")
      end
      candidates = python_source_files if candidates.empty?

      candidates.sort_by! do |file|
        {
          python_base_path_for(file) == preferred_base ? 0 : 1,
          File.basename(file) == target_basename ? 0 : 1,
          base_relative_path(file).includes?("/controllers/") ? 0 : 1,
          file,
        }
      end

      found = candidates.find do |file|
        Noir::PythonSourceIndex.parse(read_file_content(file)).classes.any?(&.name.==(class_name))
      rescue
        false
      end

      @controller_file_cache[cache_key] = found
      found
    end

    # `request.param(...)` -> path, `request.input(...)`/`request.only(...)`
    # -> query (Masonite's `InputBag` merges the query string and the
    # POST/JSON body behind a single accessor, same ambiguity as Flask's
    # `request.values` — mirrored here with the same "query" bucket),
    # `request.cookie(...)` -> cookie, `request.header(...)` -> header.
    private def extract_masonite_params(body : ::String) : Array(Param)
      params = [] of Param
      seen = Set(::String).new
      record = ->(name : ::String, type : ::String) do
        key = "#{type}:#{name}"
        params << Param.new(name, "", type) if seen.add?(key)
      end

      types = {"input" => "query", "param" => "path", "cookie" => "cookie", "header" => "header"}
      Noir::PythonSourceIndex.parse(body).calls.each do |call|
        next unless call.receiver == "request" || call.receiver.ends_with?(".request")
        if call.name == "only"
          call.args.each do |arg|
            arg.literal.try { |key| record.call(key, "query") }
            arg.strings.try(&.each { |key| record.call(key, "query") })
          end
        elsif type = types[call.name]?
          call.argument(0, "key").try(&.literal).try { |key| record.call(key, type) }
        end
      end
      params
    end

    # Static assets — Masonite maps local directories to URL prefixes via
    # `STATICFILES` in `config/filesystem.py` (default skeleton ships
    # `"storage/static": "static/"`, `"storage/public": "/"`, ...).
    private def extract_static_endpoints : Array(Endpoint)
      endpoints = [] of Endpoint

      config_files = python_source_files.select do |file|
        File.basename(file) == "filesystem.py" && base_relative_path(file).includes?("config/")
      end

      config_files.each do |file|
        content = read_file_content(file)
        mappings = static_asset_mappings(content)
        next if mappings.empty?

        base = python_base_path_for(file)
        mappings.each do |local_dir, url_prefix|
          prefix = File.join(base, local_dir)
          prefix = "#{prefix}/" unless prefix.ends_with?("/")

          begin
            get_files_by_prefix(prefix).each do |asset_file|
              relative_path = asset_file.sub(prefix, "")
              endpoints << Endpoint.new(Helper.normalized_join(url_prefix, relative_path), "GET")
            end
          rescue e
            logger.debug e
          end
        end
      end

      endpoints
    end

    private def static_asset_mappings(content : ::String) : Array(Tuple(::String, ::String))
      Noir::PythonSourceIndex.string_mapping(content, "STATICFILES")
    end
  end
end
