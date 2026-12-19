require "../../engines/php_engine"
require "../../../minilexers/php_lexer"
require "../../../utils/char_offsets"
require "../../../utils/http_symbols"
require "./laravel_middleware"
require "./laravel_route_loops"
require "./laravel_values"

module Analyzer::Php
  class Laravel < PhpEngine
    analyzer_for "php_laravel"

    # A controller file parsed once and shared by every route that names it:
    # its `use` imports and each `function name(` signature in source order.
    # Re-deriving these per route was O(routes x controller size).
    private record ControllerSource,
      offsets : Noir::CharOffsets,
      imports : Hash(String, String),
      methods : Array(Regex::MatchData),
      first_methods : Hash(String, Regex::MatchData)

    METHOD_DEF_RE = /(?:public|protected|private)\s+(?:static\s+)?function\s+([A-Za-z_]\w*)\s*\(/
    SIGNATURE_RE  = /\G[^)]*/

    # Filled by the parallel file workers, hence the mutex.
    @controller_sources = {} of String => ControllerSource
    @form_request_params = {} of String => Array(Param)
    @form_request_array_roots = {} of String => Array(String)
    @middleware_request_params = {} of String => Array(Param)
    @route_middleware_request_params = {} of String => Array(Param)
    @source_cache_mutex = Mutex.new

    # `controller` is the class a `Route::controller(X::class)->group(...)`
    # names: routes in the body give only the action, `Route::get('/x', 'show')`.
    # `namespace` (`'namespace' => 'App\\Http\\Controllers'` / `Route::namespace(...)`)
    # qualifies the string actions in the body; `middleware` is the names
    # the group applies.
    # `uses` is the closure's `use ($a, $b)` capture list, `captured` the
    # values the body's variables hold on entry. `prefix` is nil when the
    # group sets one that does not evaluate. `where` is the placeholder
    # constraints the group sets (`Route::whereNumber('id')->group(...)`,
    # `'where' => [...]`).
    private record RouteGroup, prefix : String?, body : String, body_start : Int32, body_end : Int32, controller : String?,
      namespace : String?, middleware : Array(String), uses : Array(String), captured : Hash(String, String?),
      where : Hash(String, String)

    # `chain` is the fluent prelude before the call (`middleware('auth')->`).
    private record ResourceRouteCall, resource : String, statement : String, start_pos : Int32, chain : String

    private record ResourceEndpointTemplate, action : String, path : String, method : String

    # Everything the route scans need that is fixed for the body being
    # analyzed — one route file, or one `Route::…->group(...)` body during the
    # recursive pass. Bundled so the shared scan helpers below take the body
    # once instead of threading eight arguments through every call.
    private record RouteScanContext,
      offsets : Noir::CharOffsets,
      file_path : String,
      include_callee : Bool,
      base_line : Int32,
      lexer : Noir::PhpLexer,
      imports : Hash(String, String),
      route_groups : Array(RouteGroup),
      skip_ranges : Array(Range(Int32, Int32)),
      handler_bodies : Array(Range(Int32, Int32)),
      controller : String?,
      namespace : String?,
      middleware : Array(String),
      arrays : Hash(String, LiteralArray),
      scopes : Array(Range(Int32, Int32)),
      values : ValueScope,
      constraints : Hash(String, String)

    # {body, controller file, body start line, request params, handler,
    # middleware the routed controller's constructor applies to the action,
    # array-valued FormRequest roots for query-string serialization}
    alias ControllerActionBody = Tuple(String, String, Int32, Array(Param), Handler, Array(CtorName), Array(String))
    alias ControllerActionMap = Hash(String, ControllerActionBody)
    EMPTY_RESOURCE_PARAMS = {} of String => String

    # Prefix each route file is loaded under, keyed by its expanded path.
    # Built once before the parallel file scan, so workers only read it.
    @route_file_prefixes = {} of String => String
    # Constraints of the groups that load each route file, same keys as
    # `@route_file_prefixes`. A route's own `->where()` still overrides them.
    @route_file_constraints = {} of String => Hash(String, String)
    # Route files loaded under a group prefix that does not evaluate: their
    # endpoints are marked `resolution["prefix"] = "unresolved"`.
    @route_file_prefix_unresolved = Set(String).new

    # Middleware names (group names, aliases, class names) each route file is
    # loaded under, and the auth guard each project's middleware groups and
    # aliases amount to (see `laravel_middleware.cr`). Same lifetime as
    # `@route_file_prefixes`.
    @route_file_middleware = {} of String => Array(String)
    @middleware_guards = {} of String => MiddlewareGuards

    # Laravel's scan work is confined to route files, route providers,
    # bootstrap routing, and controller files. Let the inherited file scan
    # and the route-wiring prepass share this narrower source set.
    protected def php_source_files : Array(String)
      get_files_by_extension(".php").select do |path|
        laravel_route_file?(path) || laravel_service_provider?(path) ||
          path.ends_with?("/bootstrap/app.php") || path.ends_with?("/app/Http/Kernel.php") ||
          path.includes?("/app/Http/Controllers/")
      end
    end

    def analyze
      @route_file_prefixes = route_file_prefixes
      @middleware_guards = collect_middleware_guards
      super
    end

    def analyze_file(path : String) : Array(Endpoint)
      endpoints = [] of Endpoint

      # Analyze Laravel route files. The framework convention is
      # `routes/web.php` and `routes/api.php`, but real apps routinely
      # split route registrations across additional files in the same
      # directory: `routes/auth.php` (Breeze/Fortify), `routes/admin.php`,
      # `routes/channels.php`, and project-specific names like koel's
      # `routes/api.base.php` / `routes/web.base.php`. Treat any `.php`
      # file living directly under a `routes/` directory as a candidate —
      # the verb scans only emit on `Route::<verb>(...)` calls, so
      # non-routing siblings such as `console.php` (Artisan commands) and
      # `channels.php` (broadcast channels) contribute nothing.
      if laravel_route_file?(path)
        endpoints.concat(analyze_routes_file(path))
      elsif laravel_service_provider?(path)
        endpoints.concat(analyze_provider_routes(path))
      end

      if path.ends_with?("/bootstrap/app.php")
        endpoints.concat(analyze_health_route(path))
        endpoints.concat(analyze_bootstrap_broadcasting(path))
        endpoints.concat(analyze_storage_routes(path))
      end

      # Analyze Laravel controller files
      if path.includes?("app/Http/Controllers/") && path.ends_with?(".php")
        endpoints.concat(analyze_controller_file(path))
      end

      endpoints
    end

    private def laravel_route_file?(path : String) : Bool
      return false unless path.ends_with?(".php")
      # Match any `.php` under a `routes/` directory at any depth. Larger
      # apps group routes in subdirectories — snipe-it keeps per-resource
      # files in `routes/web/hardware.php`, `routes/web/users.php`, etc.
      # Prefer substring checks over allocating a dirname split array.
      # `Routes/` is the nwidart-module (<= v10) and Bagisto package layout.
      path.includes?("/routes/") || path.includes?("\\routes\\") || path.includes?("/Routes/") ||
        File.basename(File.dirname(path)).in?("routes", "Routes")
    end

    # A service provider, by the same test `route_file_prefixes` uses to read
    # route wiring: `*Provider.php`, or any file under a `Providers/`
    # directory (akaunting's is `app/Providers/Route.php`).
    private def laravel_service_provider?(path : String) : Bool
      path.ends_with?(".php") && (path.ends_with?("Provider.php") || path.includes?("/Providers/")) &&
        !PhpEngine.test_path?(base_relative_path(path))
    end

    # A provider's `boot` can register routes itself rather than load a route
    # file: `Route::get('/ping', ...)` in an AppServiceProvider, or a
    # package's `Route::get('/health', ...)` beside its `loadRoutesFrom`.
    # Laravel registers them unprefixed unless the provider wraps them in a
    # group, so they are read like a route file loaded under no prefix.
    private def analyze_provider_routes(path : String) : Array(Endpoint)
      return [] of Endpoint unless provider_registers_routes?(read_file_content(path))
      analyze_routes_file(path)
    end

    # A provider is worth parsing when it can register a route. `Route::` is
    # the common case. An aliased facade and `$router` / `app('router')` are
    # rewritten to `Route::` by `route_facade_calls`, so the literal is absent
    # until then. `Auth::routes`, `Broadcast::routes` and `Mcp::web` are not
    # rewritten at all.
    private def provider_registers_routes?(content : String) : Bool
      content.includes?("Route::") ||
        content.includes?("Broadcast::") ||
        content.includes?("Auth::routes") ||
        content.includes?("Mcp::web") ||
        content.matches?(ROUTE_FACADE_ALIAS_RE) ||
        (content.includes?("router") && content.matches?(ROUTER_RECEIVER_RE))
    end

    private def analyze_routes_file(path : String) : Array(Endpoint)
      endpoints = [] of Endpoint
      include_callee = callees_needed?
      begin
        content = read_file_content(path)
        # `use App\Http\Controllers\...;` imports map the short class
        # names used in route handlers back to their FQCNs so the
        # controller file (params, callees) can be located.
        imports = parse_use_imports(content)
        expanded = Noir::PathScope.expand(path)
        prefix = @route_file_prefixes[expanded]? || default_route_file_prefix(path)
        middleware = @route_file_middleware[expanded]? || default_route_file_middleware(path)
        endpoints = analyze_routes_content(route_facade_calls(php_code(content)), prefix, path, include_callee, imports: imports, middleware: middleware,
          prefix_unresolved: @route_file_prefix_unresolved.includes?(expanded),
          constraints: @route_file_constraints[expanded]? || NO_CONSTRAINTS)
      rescue e
        logger.debug "Error analyzing routes file #{path}: #{e}"
        Noir::SkippedFiles.record(tech, path, e.message.presence || e.class.name)
      end
      endpoints
    end

    HEALTH_ROUTE_RE      = /\bhealth\s*:\s*['"]([^'"]+)['"]/
    WITH_ROUTING_CALL_RE = /->\s*withRouting\s*\(/

    # Laravel 11+ `->withRouting(..., health: '/up')` registers a GET
    # health-check route at the given path.
    private def analyze_health_route(path : String) : Array(Endpoint)
      content = read_file_content(path)
      return [] of Endpoint unless content.includes?("withRouting")
      content = php_code(content)
      lexer = Noir::PhpLexer.new(content)
      endpoints = [] of Endpoint
      content.scan(WITH_ROUTING_CALL_RE) do |routing|
        next unless lexer.in_code?(routing.begin(0))
        open = routing.end(0) - 1
        next unless close = lexer.matching_delimiter(open)
        content[(open + 1)...close].scan(HEALTH_ROUTE_RE) do |health|
          at = open + 1 + health.begin(0)
          next unless lexer.in_code?(at) && top_level_php_argument?(lexer.masked, open + 1, at)
          details = Details.new(PathInfo.new(path, line_number_for_index(content, at)))
          endpoints << Endpoint.new("/#{health[1].lstrip('/')}", "GET", [] of Param, details)
        end
      end
      endpoints
    end

    private def top_level_php_argument?(masked : Array(Char), from : Int32, at : Int32) : Bool
      depth = 0
      (from...at).each do |i|
        case masked[i]
        when '(', '[', '{' then depth += 1
        when ')', ']', '}' then depth -= 1
        end
      end
      depth == 0
    end

    # `->withBroadcasting($channels, [...attributes])`. The attributes array is
    # read by `call_array_argument`: a pattern such as `'[0-9]+'` holds
    # brackets a one-level regex cannot see past.
    WITH_BROADCASTING_RE = /->\s*withBroadcasting\s*\(/i
    # `withRouting(channels: __DIR__.'/../routes/channels.php')` or
    # `channels: base_path('routes/channels.php')`: capture 1 is the path after
    # `__DIR__`, capture 2 the one `base_path` is given.
    WITH_ROUTING_CHANNELS_RE = /\bchannels\s*:\s*(?:__DIR__\s*\.\s*['"]([^'"]+)['"]|\\?base_path\s*\(\s*['"]([^'"]+)['"]\s*\))/i

    # Laravel 11+ registers `Broadcast::routes()` (GET and POST
    # `broadcasting/auth`) for `->withBroadcasting(...)`, under its
    # attributes' prefix, and for `withRouting(channels: ...)` when that is a
    # path to a file that exists (`ApplicationBuilder` checks it with
    # `realpath`). `channels: null`, or a path this does not read, registers
    # nothing here.
    private def analyze_bootstrap_broadcasting(path : String) : Array(Endpoint)
      content = read_file_content(path)
      return [] of Endpoint unless content.includes?("withBroadcasting") || content.includes?("channels")
      content = php_code(content)
      lexer = Noir::PhpLexer.new(content)
      # {prefix (nil: not read), the attributes' `where`, source offset}
      registrations = [] of Tuple(String?, Hash(String, String), Int32)
      content.scan(WITH_BROADCASTING_RE) do |m|
        next unless lexer.in_code?(m.begin(0))
        attributes = call_array_argument(lexer, m.end(0) - 1)
        registrations << {extract_group_prefix(attributes, ValueScope.new(path, EMPTY_IMPORTS)), chain_where_constraints(attributes), m.begin(0)}
      end
      # Only `withRouting`'s own argument list: `withBroadcasting` names its
      # first parameter `channels` too.
      if (routing = content.match(/->\s*withRouting\s*\(/)) && lexer.in_code?(routing.begin(0)) &&
         (close = lexer.matching_delimiter(routing.end(0) - 1)) &&
         (m = content[routing.end(0)...close].match(WITH_ROUTING_CHANNELS_RE))
        file = m[1]?.try { |relative| File.join(File.dirname(path), relative) } ||
               File.join(File.dirname(File.dirname(path)), m[2])
        at = routing.end(0) + m.begin(0)
        registrations << {"", NO_CONSTRAINTS, at} if lexer.in_code?(at) && scanned_file?(file)
      end
      endpoints = [] of Endpoint
      registrations.each do |(prefix, where, at)|
        details = Details.new(PathInfo.new(path, line_number_for_index(content, at)))
        # `Broadcast::routes` groups under the attributes, so their `where`
        # constrains the prefix (`['prefix' => '{team}', 'where' => ...]`).
        url = constrain_placeholders(build_full_path(prefix || "", "broadcasting/auth"), where)
        {"GET", "POST"}.each do |method|
          endpoint = Endpoint.new(url, method, [] of Param, details.dup)
          endpoints << (prefix ? endpoint : endpoint.mark_resolution("prefix"))
        end
      end
      endpoints
    end

    # The first array argument of the call whose `(` is at `open`, brackets
    # included, or "" when the call passes none. The lexer has already blanked
    # strings, so a pattern like `'[0-9]+'` does not end the array. A nested
    # call (`base_path(...)`) is skipped; the array may be a later argument
    # (`withBroadcasting($channels, [...])`).
    private def call_array_argument(lexer : Noir::PhpLexer, open : Int32) : String
      return "" unless close = lexer.matching_delimiter(open)
      masked = lexer.masked
      i = open + 1
      while i < close
        case masked[i]
        when '['
          return "" unless array_close = lexer.matching_delimiter(i)
          return lexer.source(i..array_close)
        when '('
          return "" unless inner = lexer.matching_delimiter(i)
          i = inner
        end
        i += 1
      end
      ""
    end

    # Laravel 11.23+ (`FilesystemServiceProvider::serveFiles`) serves every
    # `local` disk whose config sets `'serve' => true`: `GET <uri>/{path}`,
    # and from 12.52 also `PUT <uri>/{path}` (temporary upload URLs), both
    # with `path` constrained to `.*`. `<uri>` is the path of the disk's
    # `url`, or `/storage` when it sets none. The app's `disks` are merged
    # over the framework's by key, and from 12.0 the framework's own `local`
    # disk is served, so an app whose config has no `local` disk (or no
    # config/filesystems.php) serves `/storage/{path}` too.
    STORAGE_SERVE_SINCE         = {11, 23, 0}
    STORAGE_DEFAULT_LOCAL_SINCE = {12, 0, 0}
    STORAGE_UPLOAD_SINCE        = {12, 52, 0}
    STORAGE_ROUTE_CONSTRAINTS   = {"path" => ".*"}

    private def analyze_storage_routes(bootstrap : String) : Array(Endpoint)
      root = File.dirname(File.dirname(bootstrap))
      bound = laravel_framework_bound(root)
      # An unknown version is taken to be a current release for the disks the
      # app's own config serves, but the framework's own `local` disk is only
      # added when the version is known to serve it.
      return [] of Endpoint unless framework_allows?(bound, STORAGE_SERVE_SINCE)
      upload = framework_allows?(bound, STORAGE_UPLOAD_SINCE)
      default_local = framework_allows?(bound, STORAGE_DEFAULT_LOCAL_SINCE, unknown: false)

      served = [] of Tuple(String, PathInfo)
      config = File.join(root, "config", "filesystems.php")
      disks = scanned_file?(config) ? storage_disks(config) : {} of String => Tuple(String?, Int32)?
      disks.each_value do |disk|
        next unless disk
        uri, line = disk
        served << {uri, PathInfo.new(config, line)} if uri
      end
      served << {"/storage", PathInfo.new(bootstrap)} if default_local && !disks.has_key?("local")

      methods = upload ? ["GET", "PUT"] : ["GET"]
      served.flat_map do |(uri, location)|
        route = "/#{uri.strip('/')}/{path}".gsub(%r{/+}, "/")
        url = constrain_placeholders(route, STORAGE_ROUTE_CONSTRAINTS)
        methods.map { |method| Endpoint.new(url, method, extract_brace_path_params(route), Details.new(location)) }
      end
    rescue e
      logger.debug "Error reading Laravel storage routes for #{bootstrap}: #{e}"
      [] of Endpoint
    end

    # Each disk in config/filesystems.php by name: nil when it is not served,
    # else the URI it is served at (nil when its `url` has a computed path)
    # and the line of its `serve`.
    private def storage_disks(config : String) : Hash(String, Tuple(String?, Int32)?)
      disks = {} of String => Tuple(String?, Int32)?
      content = php_code(read_file_content(config))
      parser = Noir::PhpBlockParser.new(content)
      ret = nil
      content.scan(/\breturn\s*\[/) do |m|
        ret = m if parser.lexer.in_code?(m.begin(0)) && parser.path(m.begin(0)).empty?
      end
      return disks unless ret && (list = keyed_array_value(parser, ret.end(0) - 1, "disks"))
      parser.array_entries(list[0]).try &.each do |disk|
        next unless (key = disk.key) && (name = php_string_key(parser, key))
        disks[name] = nil
        next unless parser.lexer.masked[disk.value.begin]? == '['
        settings = {} of String => Tuple(String, Int32)
        parser.array_entries(disk.value.begin).try &.each do |entry|
          next unless (setting = entry.key) && (setting_name = php_string_key(parser, setting))
          settings[setting_name] = {parser.lexer.source(entry.value).strip, entry.value.begin}
        end
        next unless settings["driver"]?.try(&.[0]).try(&.matches?(/\A(['"])local\1\z/)) &&
                    (serve = settings["serve"]?) && serve[0].downcase == "true"
        uri = settings["url"]?.try { |url| storage_url_path(url[0]) } || (settings.has_key?("url") ? nil : "/storage")
        disks[name] = {uri, line_number_for_index(content, serve[1])}
      end
      disks
    end

    # The path of a disk's `url`, as `parse_url(...)['path']` gives it: a
    # literal URL (`'https://cdn.test/files'`, `'//cdn.test/files'`, `'/files'`),
    # or a literal path appended to the app URL (`env('APP_URL').'/storage'`).
    # The authority, query and fragment are not the path. Nil when the path
    # is computed or `parse_url` would report none.
    private def storage_url_path(value : String) : String?
      raw = if literal = value.match(/\A(['"])([^'"$\\]*)\1\z/)
              literal[2]
            else
              value.match(/\.\s*(['"])(\/[^'"$\\]*)\1\s*\z/).try(&.[2])
            end
      return unless raw
      path = raw.sub(/\A(?:[a-z][\w+.-]*:)?\/\/[^\/]*/i, "").sub(/[?#].*\z/, "")
      return if path.empty?
      path
    end

    alias FrameworkVersion = Tuple(Int32, Int32, Int32)
    # The newest laravel/framework release an app runs, as {version,
    # inclusive}: the installed one from composer.lock, else the highest the
    # `require` constraint in composer.json admits (Composer installs the
    # newest release it allows). An unbounded constraint (`>=11`, `*`) has no
    # bound. Nil when neither file names one, or the constraint is not one
    # this reads.
    UNBOUNDED_FRAMEWORK = { {Int32::MAX, 0, 0}, true }

    private def laravel_framework_bound(root : String) : Tuple(FrameworkVersion, Bool)?
      lock = File.join(root, "composer.lock")
      if scanned_file?(lock)
        JSON.parse(read_file_content(lock))["packages"]?.try(&.as_a?).try &.each do |package|
          next unless package["name"]?.try(&.as_s?) == "laravel/framework"
          version = package["version"]?.try(&.as_s?).try(&.match(/\Av?(\d+)\.(\d+)(?:\.(\d+))?/)) || break
          return { {version[1].to_i, version[2].to_i, version[3]?.try(&.to_i) || 0}, true }
        end
      end
      manifest = File.join(root, "composer.json")
      return unless scanned_file?(manifest)
      constraint = JSON.parse(read_file_content(manifest))["require"]?.try(&.["laravel/framework"]?).try(&.as_s?)
      constraint.try { |text| composer_upper_bound(text) }
    rescue JSON::ParseException
      nil
    end

    # Whether a framework within `bound` can be at least `since`; `unknown`
    # when there is no bound to go by.
    private def framework_allows?(bound : Tuple(FrameworkVersion, Bool)?, since : FrameworkVersion, unknown : Bool = true) : Bool
      return unknown unless bound
      version, inclusive = bound
      inclusive ? version >= since : version > since
    end

    # The highest version a Composer constraint admits: the highest over its
    # `||` alternatives, the lowest over an alternative's space- or
    # comma-separated conditions. Nil when any part is not read.
    private def composer_upper_bound(constraint : String) : Tuple(FrameworkVersion, Bool)?
      best = nil
      constraint.strip.split(/\s*\|\|?\s*/).each do |alternative|
        bound = composer_alternative_bound(alternative) || return
        best = bound if best.nil? || bound_above?(bound, best)
      end
      best
    end

    private def composer_alternative_bound(alternative : String) : Tuple(FrameworkVersion, Bool)?
      if range = alternative.match(/\A(\S+)\s+-\s+(\S+)\z/)
        # `11.0 - 12.5`: a partial upper version is a wildcard (`< 12.6`).
        return composer_condition_bound(range[2].count('.') >= 2 ? "<=#{range[2]}" : "#{range[2]}.*")
      end
      lowest = nil
      excluded = [] of FrameworkVersion
      # `>= 11.0 <12` is two conditions: an operator may be spaced from its version.
      alternative.gsub(/(<=|>=|!=|==?|<|>|\^|~)\s+/, "\\1").split(/\s*,\s*|\s+/).reject(&.empty?).each do |condition|
        if condition.starts_with?("!=")
          # `!=` names no ceiling (`!=12.0` still installs the newest release).
          # An exact release it names is remembered so an inclusive ceiling on
          # that same release can be made exclusive below.
          if version = composer_excluded_version(condition)
            excluded << version
          end
          bound = UNBOUNDED_FRAMEWORK
        else
          bound = composer_condition_bound(condition) || return
        end
        lowest = bound if lowest.nil? || bound_above?(lowest, bound)
      end
      return unless lowest
      version, inclusive = lowest
      # `<=12.52.0 !=12.52.0` admits nothing at 12.52.0, so the features that
      # release added are not present. A `!=` of any other release leaves the
      # ceiling where the other conditions put it.
      inclusive && excluded.includes?(version) ? {version, false} : lowest
    end

    # The release a `!=` excludes when it names exactly one (`!=12.52.0`,
    # `!=v12.52`). A wildcard or a stability suffix is not one release.
    private def composer_excluded_version(condition : String) : FrameworkVersion?
      return unless m = condition.match(/\A!=\s*v?(\d+)(?:\.(\d+))?(?:\.(\d+))?\z/i)
      {m[1].to_i, m[2]?.try(&.to_i) || 0, m[3]?.try(&.to_i) || 0}
    end

    COMPOSER_CONDITION_RE = /\A(\^|~|<=|<|>=|>|!=|==?)?\s*v?(\d+)(?:\.(\d+|\*|x))?(?:\.(\d+|\*|x))?(?:\.\d+)?(?:-[\w.]+)?(?:@\w+)?\z/i

    # One condition's upper bound, as Composer's VersionParser reads it.
    private def composer_condition_bound(condition : String) : Tuple(FrameworkVersion, Bool)?
      condition = condition.sub(/@\w+\z/, "")
      return UNBOUNDED_FRAMEWORK if condition.in?("*", "x", "X")
      return unless m = condition.match(COMPOSER_CONDITION_RE)
      op = m[1]? || ""
      major = m[2].to_i
      minor_text, patch_text = m[3]?, m[4]?
      return UNBOUNDED_FRAMEWORK if op.in?(">=", ">", "!=")
      wildcard = ->(text : String?) { text.nil? || text == "*" || text.downcase == "x" }
      minor = minor_text.try(&.to_i?) || 0
      patch = patch_text.try(&.to_i?) || 0
      case op
      when "^"
        major > 0 || minor_text.nil? ? { {major + 1, 0, 0}, false } : { {0, minor + 1, 0}, false }
      when "~"
        patch_text.nil? || minor_text.nil? ? { {major + 1, 0, 0}, false } : { {major, minor + 1, 0}, false }
      when "<"  then { {major, minor, patch}, false }
      when "<=" then { {major, minor, patch}, true }
      else
        # A wildcard in the minor or patch place (`11.*`, `12.51.*`), else an
        # exact version; a partial one (`12.51`) means its `.0` release.
        if minor_text && wildcard.call(minor_text)
          { {major + 1, 0, 0}, false }
        elsif minor_text && patch_text && wildcard.call(patch_text)
          { {major, minor + 1, 0}, false }
        else
          { {major, minor, patch}, true }
        end
      end
    end

    # Whether bound `a` admits a newer version than bound `b`.
    private def bound_above?(a : Tuple(FrameworkVersion, Bool), b : Tuple(FrameworkVersion, Bool)) : Bool
      a[0] > b[0] || (a[0] == b[0] && a[1] && !b[1])
    end

    # A custom middleware can read request inputs before the controller does
    # (for example, a tenant header on every route in a middleware group).
    # Resolve only app aliases/classes present on this route and cache the
    # result per class; framework middleware is outside the app PSR-4 map.
    private def route_middleware_request_params(path : String, names : Array(String)) : Array(Param)
      return [] of Param if names.empty?
      cache_key = "#{path}\0#{names.join("\0")}"
      if cached = @source_cache_mutex.synchronize { @route_middleware_request_params[cache_key]? }
        return cached
      end

      root = composer_project_root(path)
      aliases = @middleware_aliases[root]? || NO_ALIASES
      params = [] of Param
      names.each do |name|
        middleware_name = name.split(':', 2).first
        fqcn = aliases[middleware_name]? || (middleware_name.includes?('\\') ? middleware_name : nil)
        next unless fqcn
        next unless middleware_path = app_class_path(fqcn, root)
        params.concat(cached_middleware_request_params(middleware_path))
      end
      params = dedup_params(params)
      @source_cache_mutex.synchronize { @route_middleware_request_params[cache_key] ||= params }
    end

    private def cached_middleware_request_params(path : String) : Array(Param)
      return [] of Param unless File.file?(path)
      if cached = @source_cache_mutex.synchronize { @middleware_request_params[path]? }
        return cached
      end

      content = php_code(read_file_content(path))
      parser = Noir::PhpBlockParser.new(content)
      params = [] of Param
      if handle = declared_method(parser, "handle").presence
        params.concat(illuminate_request_params(handle))
        handle.scan(THIS_CALL_RE).map(&.[1]).uniq!.each do |name|
          declared_method(parser, name).presence.try { |body| params.concat(illuminate_request_params(body)) }
        end
      end
      # `Authorization` is a security credential, not an ordinary route
      # input; Laravel's bearer-token auth middleware reads it by design.
      params = dedup_params(params).reject do |param|
        param.param_type == "header" && param.name.downcase == "authorization"
      end
      @source_cache_mutex.synchronize { @middleware_request_params[path] ||= params }
    end

    # A route file's URL prefix comes from where the app loads it, not from
    # the file: `Route::prefix('api')->group(base_path('routes/api.php'))` in
    # a RouteServiceProvider (Laravel <= 10, including the older
    # `Route::group(['prefix' => 'api'], function () { require ... })`), or
    # `->withRouting(api: __DIR__.'/../routes/api.php', apiPrefix: 'v2')` in
    # `bootstrap/app.php` (Laravel 11+, `apiPrefix` defaulting to `api`),
    # whose `then:` closure registers further groups the same way.
    ROUTE_FILE_REF_RE   = /(['"])([^'"\n]*[Rr]outes\/[^'"\n]*\.php)\1/
    WITH_ROUTING_API_RE = /\bapi\s*:\s*(?:\[[^\]]*\]|[^,)]*)/
    WITH_ROUTING_WEB_RE = /\bweb\s*:\s*(?:\[[^\]]*\]|[^,)]*)/
    API_PREFIX_RE       = /\bapiPrefix\s*:\s*['"]([^'"]*)['"]/

    private def route_file_prefixes : Hash(String, String)
      prefixes = {} of String => String
      # Route files another route file loads (`Route::prefix('v1')->group(base_path('routes/api/v1.php'))`,
      # `require __DIR__.'/admin.php'` inside a group): loaded file => {includer,
      # prefix, middleware, prefix unresolved, group constraints} relative to
      # the includer, resolved once every provider has been read.
      included = {} of String => Tuple(String, String, Array(String), Bool, Hash(String, String))
      php_source_files.each do |path|
        bootstrap = path.ends_with?("/bootstrap/app.php")
        route_file = !bootstrap && laravel_route_file?(path)
        # A provider need not be named `*Provider.php` (akaunting's is
        # `app/Providers/Route.php`).
        next unless bootstrap || route_file || path.ends_with?("Provider.php") || path.includes?("/Providers/")
        next if PhpEngine.test_path?(base_relative_path(path))
        begin
          content = read_file_content(path)
          if route_file
            next unless content.includes?(".php")
            base = composer_project_root(path).presence || laravel_project_root(path) || ""
            local, names = {} of String => String, {} of String => Array(String)
            local_constraints = {} of String => Hash(String, String)
            unread = Set(String).new
            collect_route_wiring(php_code(content), path, base, local, names, unread, local_constraints, sibling_refs: true)
            includer = Noir::PathScope.expand(path)
            local.each do |file, prefix|
              next if file == includer
              included[file] ||= {includer, prefix, names[file], unread.includes?(file), local_constraints[file]? || NO_CONSTRAINTS}
            end
            next
          end
          next unless content.includes?("routes/") || content.includes?("Routes/")
          base = bootstrap ? File.dirname(File.dirname(path)) : composer_project_root(path)
          collect_route_wiring(php_code(content), path, base, prefixes, @route_file_middleware, @route_file_prefix_unresolved, @route_file_constraints) unless base.empty?
        rescue e
          logger.debug "Error reading Laravel route wiring #{path}: #{e}"
        end
      end
      included.each_key do |file|
        next if prefixes.has_key?(file)
        prefixes[file], @route_file_middleware[file], unread, constraints = included_route_wiring(file, included, prefixes)
        @route_file_prefix_unresolved << file if unread
        @route_file_constraints[file] = constraints unless constraints.empty?
      end
      prefixes
    end

    # {prefix, middleware, prefix unresolved, group constraints} a route file
    # is loaded under: its provider wiring, else its includer's plus the
    # groups around the include, else the default. Constraints merge outer
    # group, then inner; a route's own `->where()` overrides them later.
    private def included_route_wiring(file : String, included : Hash(String, Tuple(String, String, Array(String), Bool, Hash(String, String))),
                                      prefixes : Hash(String, String), depth : Int32 = 0) : Tuple(String, Array(String), Bool, Hash(String, String))
      if prefix = prefixes[file]?
        return {prefix, @route_file_middleware[file]? || default_route_file_middleware(file), @route_file_prefix_unresolved.includes?(file), @route_file_constraints[file]? || NO_CONSTRAINTS}
      end
      if depth < 8 && (edge = included[file]?)
        includer, prefix, names, unread, constraints = edge
        outer_prefix, outer_names, outer_unread, outer_constraints = included_route_wiring(includer, included, prefixes, depth + 1)
        return {build_full_path(outer_prefix, prefix), outer_names + names, unread || outer_unread, merged_constraints(outer_constraints, NO_CONSTRAINTS, constraints)}
      end
      {default_route_file_prefix(file), default_route_file_middleware(file), false, NO_CONSTRAINTS}
    end

    # Route files can include siblings relative to __DIR__ or files in the
    # application's own app directory via app_path().
    PHP_FILE_REF_RE        = /(['"])([^'"\n]*\.php)\1/
    APP_ROUTE_INCLUDE_RE   = /\b(?:require|include)(?:_once)?\s*\(?\s*\\?app_path\s*\(\s*\z/
    APP_ROUTE_GROUP_ARG_RE = /\G\s*(?:,\s*)?\\?app_path\s*\(\s*(['"])[^'"\n]*\.php\1\s*,?\s*\)\s*,?\s*\)/i

    ROUTE_FACADE_ALIAS_RE = /\buse\s+\\?Illuminate\\Support\\Facades\\Route\s+as\s+(\w+)\s*;/
    # The router itself: the `$router` a route file is loaded with
    # (`RouteFileRegistrar` requires the file with it in scope), the one a
    # group callback is handed (`Router::group` calls it with the router),
    # and `app('router')`.
    ROUTER_RECEIVER_RE = /(?<![\w$>:])(?:\$router|\bapp\s*\(\s*['"]router['"]\s*\))\s*->\s*(?=\w+\s*\()/

    # `content` with every other way of reaching the router written as the
    # `Route::` facade the route scans read: an aliased facade
    # (`use …\Facades\Route as R;`, then `R::get(...)`), `$router->get(...)`
    # and `app('router')->get(...)` register what `Route::get(...)` does. A
    # receiver is padded in front to keep its length, and keeps its
    # newlines, so line numbers stay put. Only code is rewritten: the same
    # text in a string literal or a comment is left as written.
    private def route_facade_calls(content : String) : String
      aliased = content.match(ROUTE_FACADE_ALIAS_RE)
      receivers = content.includes?("router")
      return content unless aliased || receivers
      lexer = Noir::PhpLexer.new(content)
      if receivers
        # Same length out as in, so `lexer` still maps the result.
        content = content.gsub(ROUTER_RECEIVER_RE) do |receiver, m|
          next receiver unless lexer.in_code?(m.begin(0))
          newlines = receiver.count('\n')
          "\n" * newlines + "Route::".rjust(receiver.size - newlines)
        end
      end
      if aliased
        content = content.gsub(/(?<![\w$\\])#{aliased[1]}::/) do |call, m|
          lexer.in_code?(m.begin(0)) ? "Route::" : call
        end
      end
      content
    end

    private def collect_route_wiring(content : String, source_path : String, base : String, prefixes : Hash(String, String), middleware : Hash(String, Array(String)),
                                     unresolved : Set(String), route_constraints : Hash(String, Hash(String, String)), sibling_refs : Bool = false) : Nil
      content = route_facade_calls(content)
      parser = Noir::PhpBlockParser.new(content)
      lexer = parser.lexer
      # {open paren, close paren, prefix (nil: not read), middleware, where}
      # of every `Route::…->group(` call, outermost first. A `Route::group([...], …)`
      # carries its prefix and `where` in the leading options array rather than the chain.
      groups = [] of Tuple(Int32, Int32, String?, Array(String), Hash(String, String))
      app_path_offsets = Set(Int32).new
      imports = parse_use_imports(content)
      namespace = content.match(NAMESPACE_DECL_RE).try(&.[1])
      values = ValueScope.new(source_path, imports, namespace, vars: variable_table(content, parser), parser: parser)
      each_group_call(parser) do |start, open, close|
        prelude = lexer.source(start..open)
        argument_start = open + 1
        if (options = content.match(/\G\s*(?:\[|array\s*\()/i, argument_start)) && (options_end = parser.close_of(options.end(0) - 1))
          prelude += lexer.source(options.begin(0)..options_end)
          argument_start = options_end + 1
        end
        if (argument = content.match(APP_ROUTE_GROUP_ARG_RE, argument_start)) && argument.end(0) == close + 1
          app_path_offsets << argument.begin(1)
        end
        groups << {open, close, extract_group_prefix(prelude, values.copy_with(at: start, klass: enclosing_class(parser, start, namespace))), middleware_names(prelude.includes?("config") ? resolve_config_calls(prelude, source_path) : prelude, imports), chain_where_constraints(prelude)}
        open + 1
      end

      api_spans = content.scan(WITH_ROUTING_API_RE).map { |m| m.begin(0)...m.end(0) }
      web_spans = content.scan(WITH_ROUTING_WEB_RE).map { |m| m.begin(0)...m.end(0) }
      api_prefix = content.match(API_PREFIX_RE).try(&.[1]) || "api"

      content.scan(sibling_refs ? PHP_FILE_REF_RE : ROUTE_FILE_REF_RE) do |ref|
        at = ref.begin(0)
        before_path = content[Math.max(0, at - 64)...at]
        dir_relative = before_path.matches?(/__DIR__\s*\.\s*\z/)
        app_relative = !base.empty? && (app_path_offsets.includes?(at) || (sibling_refs && before_path.matches?(APP_ROUTE_INCLUDE_RE)))
        next if sibling_refs && !dir_relative && !app_relative && !ref[2].matches?(/[Rr]outes\//)
        relative_to = if dir_relative
                        File.dirname(source_path)
                      elsif app_relative
                        File.join(base, "app")
                      else
                        base
                      end
        enclosing = groups.select { |(open, close, _, _, _)| open < at && at < close }
        prefix = enclosing.reduce("") { |acc, group| build_full_path(acc, group[2] || "") }
        names = enclosing.flat_map(&.[3])
        file_constraints = enclosing.reduce(NO_CONSTRAINTS) { |acc, group| merged_constraints(acc, NO_CONSTRAINTS, group[4]) }
        if api_spans.any?(&.includes?(at))
          prefix = build_full_path(api_prefix, prefix)
          names = ["api"] + names + ["#{ACCESS_ENTRY}api"]
        elsif web_spans.any?(&.includes?(at))
          names = ["web"] + names + ["#{ACCESS_ENTRY}web"]
        end
        file = Noir::PathScope.expand(File.join(relative_to, ref[2]))
        unless prefixes.has_key?(file)
          prefixes[file] = prefix
          unresolved << file if enclosing.any?(&.[2].nil?)
          route_constraints[file] = file_constraints unless file_constraints.empty?
        end
        middleware[file] ||= names
      end
    end

    # No wiring found for the file: fall back to the skeleton's own, which
    # serves `routes/api.php` under `/api` and every other file unprefixed.
    # Only for an app root (`artisan` / `bootstrap/app.php`): a package's
    # `routes/api.php` is loaded however its provider says. (Lumen, which has
    # no implicit API group, never gets here: `php_lumen` supersedes us.)
    private def default_route_file_prefix(path : String) : String
      return "" unless path.ends_with?("/routes/api.php")
      root = path[0...-"/routes/api.php".size]
      return "" unless File.exists?(File.join(root, "artisan")) || File.exists?(File.join(root, "bootstrap", "app.php"))
      "api"
    end

    EMPTY_IMPORTS = {} of String => String

    private def analyze_controller_file(path : String) : Array(Endpoint)
      endpoints = [] of Endpoint
      content = read_file_content(path)

      # Look for Laravel Route attributes on controller methods
      # e.g., #[Route('/users', methods: ['GET'])]
      method_matches = content.scan(/#\[Route\s*\((.*?)\)\]\s*(?:public\s+)?function\s+(\w+)/m)
      method_matches.each do |match|
        attribute_content = match[1] # This is the content of the attribute

        path_match = attribute_content.match(/['"]([^'"]+)['"]/)
        next unless path_match

        route_path = strip_binding_fields(path_match[1])
        params = extract_brace_path_params(route_path)
        details = Details.new(PathInfo.new(path))

        methods = [] of String
        methods_match = attribute_content.match(/methods:\s*\[([^\]]*)\]/i)
        if methods_match
          methods = extract_methods_from_array(methods_match[1])
        else
          # also check for single method: methods: 'POST' or methods: "POST"
          method_match = attribute_content.match(/methods:\s*['"]([^'"]+)['"]/)
          if method_match
            methods << method_match[1].upcase
          end
        end

        if methods.empty?
          methods << "GET"
        end

        methods.each do |http_method|
          endpoints << Endpoint.new(route_path, http_method, params, details.dup)
        end
      end

      endpoints
    end

    # A route's path argument, quotes included (`laravel_path_arg` folds it):
    # a string literal, or literals and simple expressions joined with `.`
    # (`'/a/' . config('x.y')`, `'/c/' . $prefix`). One capture.
    PATH_LITERAL     = %q(['"][^'"]*['"])
    PATH_TAIL        = %q((?:\s*\.\s*(?:['"][^'"]*['"]|\$\w+(?:->\w+)*|[\w\\]+(?:::\w+)?\s*\((?:[^()'"]++|['"][^'"]*['"])*+\)))*)
    LITERAL_PATH_ARG = "(" + PATH_LITERAL + PATH_TAIL + ")"
    # It may also open with a class constant or a backed enum case
    # (`Paths::HOME`, `Ver::V1->value`), which `eval_php_string` reads; the
    # route is skipped when that does not resolve. Named `path`.
    PATH_CONST = %q(\\?[A-Za-z_][\w\\]*::(?!class\b)\w++(?:\s*->\s*value\b)?(?!\s*(?:[\x28\[]|::|->)))
    # Or with a variable (`Route::get($base . '/x', …)`), read the same way.
    PATH_VAR = %q(\$\w++(?!\s*(?:[\x28\[]|::|->)))
    PATH_ARG = "(?<path>(?:" + PATH_LITERAL + "|" + PATH_CONST + "|" + PATH_VAR + ")" + PATH_TAIL + ")"

    # `Route::get('/x', …)` and friends: the verb is capture 1, the path
    # capture 2.
    VERB_REGEX = /Route::(get|post|put|patch|delete|options|head|query)\s*\(\s*#{PATH_ARG}\s*,/mi
    # The same, behind a fluent prelude — `Route::middleware('auth')->prefix('v1')->get('/x', …)`.
    # Capture 1 is the whole prelude (a `->`-separated chain of calls; the
    # inner `[^;]*?` keeps each call's argument list inside one statement),
    # capture 2 the verb, capture 3 the path.
    CHAINED_VERB_REGEX = /Route::((?:\w+\s*\([^;]*?\)\s*->\s*)+)(get|post|put|patch|delete|options|head|query|any)\s*\(\s*#{PATH_ARG}\s*,/mi
    # `Route::match(['get', 'post'], '/x', …)` or `Route::addRoute('QUERY', '/x', …)`:
    # capture 1 is the verb specification (array literal or string literal), capture 2 the path.
    MATCH_REGEX = /Route::(?:match|addRoute)\s*\(\s*(\[[^\]]+\]|['"][^'"]+['"])\s*,\s*#{PATH_ARG}\s*,/mi
    # The match/addRoute routes behind a fluent prelude. Capture 1 is the prelude,
    # capture 2 the verb specification, capture 3 the path.
    CHAINED_MATCH_REGEX = /Route::((?:\w+\s*\([^;]*?\)\s*->\s*)+)(?:match|addRoute)\s*\(\s*(\[[^\]]+\]|['"][^'"]+['"])\s*,\s*#{PATH_ARG}\s*,/mi
    # `Route::any('/x', …)`: capture 1 is the path; the verbs are implied.
    ANY_REGEX = /Route::any\s*\(\s*#{PATH_ARG}\s*,/mi
    # `Route::view` / `redirect` / `permanentRedirect`, and the Inertia and
    # Livewire 4 page macros `Route::inertia` / `Route::livewire`: capture 1
    # is the kind and capture 2 the path. Laravel registers a view with
    # `match(['GET', 'HEAD'])` and a redirect with `any`.
    STATIC_ROUTE_REGEX = /Route::(view|redirect|permanentRedirect|inertia|livewire)\s*\(\s*#{PATH_ARG}\s*,/mi
    # The static routes behind a fluent prelude. Capture 1 is the prelude,
    # capture 2 the kind, capture 3 the path.
    CHAINED_STATIC_ROUTE_REGEX = /Route::((?:\w+\s*\([^;]*?\)\s*->\s*)+)(view|redirect|permanentRedirect|inertia|livewire)\s*\(\s*#{PATH_ARG}\s*,/mi

    # Livewire Volt full-page components: `Volt::route('/users', 'users.index')`
    # registers a GET route. Capture 1 is the path.
    VOLT_ROUTE_REGEX = /\bVolt::route\s*\(\s*['"]([^'"]+)['"]\s*,/mi

    # `Route::fallback(…)`: the match ends where the action argument starts.
    FALLBACK_REGEX = /Route::fallback\s*\(\s*/mi
    # Router::fallback registers `{fallbackPlaceholder}` with this constraint.
    FALLBACK_CONSTRAINTS = {"fallbackPlaceholder" => ".*"}

    # laravel/ui's `Auth::routes([...options])`: capture 1 is the options
    # array, if any. The array patterns here allow one level of nesting.
    AUTH_ROUTES_REGEX = /\bAuth::routes\s*\(\s*(\[(?:[^\[\]]|\[[^\[\]]*\])*\])?\s*\)/mi
    # `Broadcast::routes([...attributes])`, its alias `channelRoutes` and
    # `userRoutes`: capture 1 is the method. The attributes array is read by
    # `call_array_argument`, so a `where` pattern may contain brackets.
    BROADCAST_ROUTES_REGEX = /\bBroadcast::(routes|channelRoutes|userRoutes)\s*\(/mi
    # laravel/mcp's `Mcp::web('/mcp', Server::class)`. Named capture `path`.
    MCP_WEB_REGEX = /\bMcp::web\s*\(\s*#{PATH_ARG}\s*,/mi

    # Any `Route::…(path, …` registration, whatever verb or chain precedes
    # it. Used only to locate handler-closure bodies up front; the scans
    # above are what actually decide which registrations become endpoints.
    # The path is the same shape `PATH_ARG` accepts, so a closure on a
    # variable or constant path is skipped too. `Route::fallback` has no
    # path; `collect_handler_bodies` reads it with `FALLBACK_REGEX`.
    ROUTE_REGISTRATION_RE = /Route::(?:\w+\s*\([^;]*?\)\s*->\s*)*\w+\s*\(\s*(?:(?:\[[^\]]*\]|['"][^'"]*['"])\s*,\s*)?#{PATH_ARG}\s*,/mi

    private def analyze_routes_content(content : String,
                                       prefix : String,
                                       file_path : String,
                                       include_callee : Bool,
                                       base_line : Int32 = 1,
                                       imports : Hash(String, String) = EMPTY_IMPORTS,
                                       php_mode : Bool = false,
                                       controller : String? = nil,
                                       namespace : String? = nil,
                                       middleware : Array(String) = [] of String,
                                       arrays : Hash(String, LiteralArray)? = nil,
                                       budget : LoopBudget = LoopBudget.new,
                                       loop_body : Bool = false,
                                       prefix_unresolved : Bool = false,
                                       captured : Hash(String, String?) = NO_CAPTURES,
                                       constraints : Hash(String, String) = NO_CONSTRAINTS) : Array(Endpoint)
      endpoints = [] of Endpoint
      # One structural pass over this file/body. `PhpLexer` masks strings,
      # comments and heredoc/nowdoc bodies a single time; every
      # balanced-delimiter, statement-end and skip-range query below reuses
      # the same lexer instead of re-scanning the raw text per route. A whole
      # file starts outside `<?php`; a group body handed back by the recursive
      # pass below was already carved out of a PHP region.
      parser = Noir::PhpBlockParser.new(content, php_mode: php_mode)
      lexer = parser.lexer
      offsets = Noir::CharOffsets.new(content)
      # The constant literal arrays the file assigns, read once from the whole
      # file: a group closure iterates one it captured with `use ($map)`.
      arrays ||= literal_array_assignments(content, lexer)
      # Function bodies in this content: a file-scope variable is not seen there.
      scopes = arrays.empty? ? [] of Range(Int32, Int32) : function_scopes(content, lexer)
      values = ValueScope.new(file_path, imports, vars: variable_table(content, parser), parser: parser, captured: captured)
      route_groups = extract_route_groups(content, parser, imports, arrays, values, scopes)
      # `foreach` loops over a constant literal array register one route per
      # entry: their bodies are scanned once per entry instead of once as
      # written, which would emit `{$name}` as a placeholder and no handler.
      expanded_loops = expand_route_loops(content, lexer, arrays, budget) do |body, body_start, visible|
        analyze_routes_content(body, prefix, file_path, include_callee, base_line + offsets.line(body_start) - 1, imports, php_mode: true,
          controller: controller, namespace: namespace, middleware: middleware, arrays: visible, budget: budget, loop_body: true,
          prefix_unresolved: prefix_unresolved, constraints: constraints)
      end
      loop_bodies = expanded_loops.map(&.[0])
      route_groups.reject! { |group| loop_bodies.any?(&.includes?(group.body_start)) }
      resource_controller_cache = {} of String => ControllerActionMap?
      # Character ranges that are inside PHP comments (`//`, `#`, `/* */`),
      # string literals (`'...'`, `"..."`) or heredoc/nowdoc bodies. The
      # verb scans below check each match against this set so a route-shaped
      # pattern that lives in a docstring, a `// Route::get(...)` comment, a
      # `"Try Route::get(...)"` string, or a `<<<SQL … SQL` heredoc doesn't
      # surface as a real endpoint.
      skip_ranges = lexer.skip_ranges
      handler_bodies = collect_handler_bodies(offsets, base_line, lexer)
      flag_unresolved_route_args(content, lexer, handler_bodies + loop_bodies, budget) if loop_body
      handler_bodies.concat(loop_bodies)
      ctx = RouteScanContext.new(offsets, file_path, include_callee, base_line, lexer, imports, route_groups, skip_ranges, handler_bodies, controller, namespace, middleware, arrays, scopes, values, constraints)

      # 1. Verb routes. Every scan below walks the body the same way, with the
      # same guards — `each_laravel_route` holds that walk once. What differs
      # is the pattern and what its numbered captures mean, so each scan names
      # its captures on entry rather than leaving bare indices at the use site.
      # The scans run in the order written and append in match order: dedup
      # downstream is first-wins, so both are observable.

      # Simple routes: Route::get, Route::post, etc.
      each_laravel_route(ctx, VERB_REGEX) do |route_match|
        verb, route_path = route_match[1], laravel_path_arg(route_match[2], route_scope(ctx, route_match))
        emit_handler_route(endpoints, ctx, route_match, [verb.upcase], build_full_path(prefix, route_path))
      end

      # The same verbs behind a fluent chain, which may carry a `->prefix(...)`.
      each_laravel_route(ctx, CHAINED_VERB_REGEX) do |route_match|
        chain, verb, route_path = route_match[1], route_match[2], laravel_path_arg(route_match[3], route_scope(ctx, route_match))
        full_path, unread = chained_full_path(prefix, chain, route_path, route_scope(ctx, route_match))
        method = verb.upcase
        methods = method == "ANY" ? ANY_ROUTE_HTTP_METHODS : [method]
        marking_unread_prefix(endpoints, unread) { emit_handler_route(endpoints, ctx, route_match, methods, full_path) }
      end

      # Route::match(['get', 'post'], ...) / Route::addRoute('QUERY', ...) — the verbs come from the array or string literal.
      each_laravel_route(ctx, MATCH_REGEX) do |route_match|
        verb_array, route_path = route_match[1], laravel_path_arg(route_match[2], route_scope(ctx, route_match))
        emit_handler_route(endpoints, ctx, route_match, extract_methods_from_array(verb_array), build_full_path(prefix, route_path))
      end

      # Chained Route::match / Route::addRoute
      each_laravel_route(ctx, CHAINED_MATCH_REGEX) do |route_match|
        chain, verb_array, route_path = route_match[1], route_match[2], laravel_path_arg(route_match[3], route_scope(ctx, route_match))
        full_path, unread = chained_full_path(prefix, chain, route_path, route_scope(ctx, route_match))
        marking_unread_prefix(endpoints, unread) { emit_handler_route(endpoints, ctx, route_match, extract_methods_from_array(verb_array), full_path) }
      end

      # Route::any(...) — one registration standing for every verb.
      each_laravel_route(ctx, ANY_REGEX) do |route_match|
        route_path = laravel_path_arg(route_match[1], route_scope(ctx, route_match))
        emit_handler_route(endpoints, ctx, route_match, ANY_ROUTE_HTTP_METHODS, build_full_path(prefix, route_path))
      end

      # Static routes: no handler to walk into.
      each_laravel_route(ctx, STATIC_ROUTE_REGEX) do |route_match|
        kind, route_path = route_match[1], laravel_path_arg(route_match[2], route_scope(ctx, route_match))
        emit_static_route(endpoints, ctx, route_match, build_full_path(prefix, route_path), static_route_methods(kind))
      end

      # Static routes behind a fluent chain.
      each_laravel_route(ctx, CHAINED_STATIC_ROUTE_REGEX) do |route_match|
        chain, kind, route_path = route_match[1], route_match[2], laravel_path_arg(route_match[3], route_scope(ctx, route_match))
        full_path, unread = chained_full_path(prefix, chain, route_path, route_scope(ctx, route_match))
        marking_unread_prefix(endpoints, unread) { emit_static_route(endpoints, ctx, route_match, full_path, static_route_methods(kind)) }
      end

      each_laravel_route(ctx, VOLT_ROUTE_REGEX) do |route_match|
        emit_static_route(endpoints, ctx, route_match, build_full_path(prefix, route_match[1]), ["GET"])
      end

      # Route::fallback(...): GET `{fallbackPlaceholder}` under the current
      # prefix, matching any remaining path.
      each_laravel_route(ctx, FALLBACK_REGEX) do |route_match|
        emit_handler_route(endpoints, ctx, route_match, ["GET"], build_full_path(prefix, "{fallbackPlaceholder}"), FALLBACK_CONSTRAINTS)
      end

      # Auth::routes(): laravel/ui's authentication routes, as its options select.
      each_laravel_route(ctx, AUTH_ROUTES_REGEX) do |route_match|
        routes = laravel_ui_auth_routes(route_match[1]? || "", namespace, file_path)
        emit_registered_routes(endpoints, ctx, route_match, routes.map { |(method, uri)| {method, build_full_path(prefix, uri)} })
      end

      # Broadcast::routes() / userRoutes(): GET and POST on the auth endpoint,
      # in a group with the given attributes (`['middleware' => ['web']]` when
      # none are given).
      each_laravel_route(ctx, BROADCAST_ROUTES_REGEX) do |route_match|
        uri = route_match[1] == "userRoutes" ? "broadcasting/user-auth" : "broadcasting/auth"
        attributes = call_array_argument(ctx.lexer, ctx.offsets.end(route_match) - 1)
        attribute_prefix = extract_group_prefix(attributes, ctx.values.copy_with(at: offsets.begin(route_match)))
        full_path = build_full_path(build_full_path(prefix, attribute_prefix || ""), uri)
        # `Broadcast::routes($attributes)` groups under those attributes, so
        # their `where` constrains the routes (`['prefix' => '{team}', 'where' => ...]`).
        own = chain_where_constraints(attributes)
        marking_unread_prefix(endpoints, attribute_prefix.nil?) do
          emit_registered_routes(endpoints, ctx, route_match, [{"GET", full_path}, {"POST", full_path}], own: own)
        end
      end

      # laravel/mcp's Mcp::web(): GET and DELETE, which the package answers
      # with 405, and the POST that runs the server. A chain on the call
      # (`->middleware(...)`, `->whereNumber(...)`) applies only to the POST,
      # the route `web()` returns (laravel/mcp 1.4).
      each_laravel_route(ctx, MCP_WEB_REGEX) do |route_match|
        full_path = build_full_path(prefix, laravel_path_arg(route_match["path"], route_scope(ctx, route_match)))
        emit_registered_routes(endpoints, ctx, route_match, [{"GET", full_path}, {"DELETE", full_path}], statement: "")
        # The chain sits after `web(...)` returns. A `->where` inside an
        # argument is not that chain.
        match_end = ctx.offsets.end(route_match)
        head = ctx.offsets.slice(ctx.offsets.begin(route_match), match_end)
        paren = head.index('(') || 0
        close = ctx.lexer.matching_delimiter(ctx.offsets.begin(route_match) + paren)
        tail_from = close ? close + 1 : match_end
        own = route_where_constraints(ctx, tail_from, ctx.offsets.slice(tail_from, ctx.lexer.statement_end(tail_from)))
        emit_registered_routes(endpoints, ctx, route_match, [{"POST", full_path}], own: own)
      end

      # 2. Resource routes: `resource`/`apiResource`, their plural array forms
      # (one resource per `'name' => Controller` entry, sharing the call's
      # options) and the id-less `singleton`/`apiSingleton`.
      RESOURCE_CALL_RES.each_key do |kind|
        extract_resource_route_calls(offsets, kind, skip_ranges, lexer).each do |call|
          next if inside_laravel_group_body?(call.start_pos, route_groups) ||
                  inside_php_skip_range?(call.start_pos, skip_ranges) ||
                  loop_bodies.any?(&.includes?(call.start_pos))

          actions = resource_actions_for_statement(call.statement, default_resource_actions(kind, call.statement))
          parameter_overrides = resource_parameter_overrides_for_statement(call.statement)
          call_line = base_line + offsets.line(call.start_pos) - 1
          chain_prefix = call.chain.empty? ? "" : extract_group_prefix("Route::#{call.chain}", values.copy_with(at: call.start_pos))
          resource_prefix = build_full_path(prefix, chain_prefix || "")
          resource_entries(kind, call, lexer, call_line).each do |name, statement, line|
            templates = resource_route_templates(resource_prefix, name, parameter_overrides, kind, statement.matches?(SHALLOW_RE))
            marking_unread_prefix(endpoints, chain_prefix.nil?) do
              endpoints.concat(create_resource_endpoints(templates, file_path, line, actions, statement, include_callee, imports, resource_controller_cache, middleware, scoped_arrays(arrays, scopes, call.start_pos), call.start_pos, namespace, constraints))
            end
          end
        end
      end

      # 3. Group routes (recursive). Extract group bodies before scanning nested
      # routes so prefixed groups do not also emit unprefixed endpoints.
      route_groups.each do |group|
        group_prefix = group.prefix || ""
        new_prefix = group_prefix.empty? ? prefix : build_full_path(prefix, group_prefix)
        group_base_line = base_line + offsets.line(group.body_start) - 1
        endpoints.concat(analyze_routes_content(group.body, new_prefix, file_path, include_callee, group_base_line, imports, php_mode: true,
          controller: group.controller || controller, namespace: nested_namespace(namespace, group.namespace), middleware: middleware + group.middleware,
          arrays: arrays_captured_by(arrays, group.uses, group.body_start), budget: budget, loop_body: loop_body,
          prefix_unresolved: prefix_unresolved || group.prefix.nil?, captured: group.captured,
          constraints: group.where.empty? ? constraints : constraints.merge(group.where)))
      end

      # 4. The expanded loops' routes.
      expanded_loops.each { |(_, loop_endpoints)| endpoints.concat(loop_endpoints) }

      # Under a prefix that does not evaluate, a route keeps the path it adds
      # but is marked: the URL it is served at is not known.
      endpoints.map!(&.mark_resolution("prefix")) if prefix_unresolved
      endpoints
    end

    # Marks the endpoints the block appends when `unread` (a fluent chain's
    # prefix that does not evaluate). Returns what the block returns.
    private def marking_unread_prefix(endpoints : Array(Endpoint), unread : Bool, &)
      from = endpoints.size
      result = yield
      (from...endpoints.size).each { |i| endpoints[i] = endpoints[i].mark_resolution("prefix") } if unread
      result
    end

    # Walk `regex` over the body and yield every match that is a real
    # top-level route registration, skipping two kinds of match:
    #
    #   * inside (or running into) a `Route::…->group(...)` body — the
    #     recursive group pass at
    #     the end of `analyze_routes_content` re-scans those bodies with the
    #     group prefix applied, so emitting here too would also emit them
    #     unprefixed;
    #   * inside a PHP comment, string literal or heredoc/nowdoc body — those
    #     are not code (see `skip_ranges`).
    #
    # The block emits the endpoints for one match and returns the position to
    # resume scanning from, which is how far a match consumes: past an inline
    # closure body for handler routes, past the match itself otherwise.
    private def each_laravel_route(ctx : RouteScanContext, regex : Regex, &) : Nil
      offsets = ctx.offsets
      pos = 0

      while route_match = offsets.match(regex, pos)
        start = offsets.begin(route_match)
        pos = if inside_laravel_group_body?(start, ctx.route_groups) ||
                 enters_laravel_group_body?(start, offsets.end(route_match), ctx.route_groups) ||
                 inside_php_skip_range?(start, ctx.skip_ranges) ||
                 inside_handler_body?(start, ctx.handler_bodies) ||
                 unresolved_constant_path?(route_match, ctx.values.copy_with(at: start))
                offsets.end(route_match)
              else
                yield route_match
              end
      end
    end

    # A path argument that opens with a constant or a variable the evaluator
    # cannot read.
    private def unresolved_constant_path?(route_match : Regex::MatchData, values : ValueScope) : Bool
      raw = route_match["path"]? || return false
      !raw.starts_with?('\'') && !raw.starts_with?('"') && eval_php_string(raw, values).nil?
    end

    # Where a route's own arguments are evaluated: at its registration, so a
    # variable reads the last value assigned before it.
    private def route_scope(ctx : RouteScanContext, route_match : Regex::MatchData) : ValueScope
      ctx.values.copy_with(at: ctx.offsets.begin(route_match))
    end

    # Whether `offset` falls inside some route handler's closure body.
    private def inside_handler_body?(offset : Int32, bodies : Array(Range(Int32, Int32))) : Bool
      bodies.any?(&.includes?(offset))
    end

    # Byte ranges of every inline route-handler closure body in `content`.
    #
    # A `Route::…` call inside a handler body is not a route registration:
    # the closure runs when a request hits the outer route, not at boot, so
    # nothing it registers is part of the attack surface.
    #
    # The scan that *owns* the outer route already skipped its body —
    # `emit_handler_route` returns a position past it. But each of the six
    # scans starts at 0 and knew nothing about the others' skips, so whether a
    # nested call leaked out depended on which scan shape happened to find it:
    #
    #   Route::get('/a', function () { Route::get('/nested', …); });
    #     -> suppressed (both found by the same verb scan)
    #
    #   Route::any('/a', function () { Route::get('/nested', …); });
    #   Route::middleware('x')->prefix('p')->post('/a', function () { Route::get('/nested', …); });
    #     -> `/nested` emitted, at top level and WITHOUT the enclosing prefix,
    #        because the verb scan reached it before/independently of the scan
    #        that owns the outer route
    #
    # Collecting the ranges once, up front, makes the skip a property of the
    # content rather than of scan ordering — the same shape `skip_ranges`
    # already uses for strings, comments and heredocs.
    private def collect_handler_bodies(offsets : Noir::CharOffsets, base_line : Int32, lexer : Noir::PhpLexer) : Array(Range(Int32, Int32))
      bodies = [] of Range(Int32, Int32)
      append_handler_bodies(bodies, offsets, base_line, lexer, ROUTE_REGISTRATION_RE)
      append_handler_bodies(bodies, offsets, base_line, lexer, FALLBACK_REGEX)
      bodies
    end

    private def append_handler_bodies(bodies : Array(Range(Int32, Int32)), offsets : Noir::CharOffsets, base_line : Int32, lexer : Noir::PhpLexer, regex : Regex) : Nil
      pos = 0
      while route_match = offsets.match(regex, pos)
        action_pos = offsets.end(route_match)
        if lexer.in_code?(offsets.begin(route_match))
          _body, next_pos, _line = extract_inline_closure_body(offsets, action_pos, base_line, lexer)
          bodies << (action_pos...next_pos) if next_pos > action_pos
        end
        # A match that ends where it started would rescan forever.
        pos = action_pos > offsets.begin(route_match) ? action_pos : action_pos + 1
      end
    end

    # Append one endpoint per HTTP method for a route that has a handler — an
    # inline closure or a controller action. Returns the position to resume
    # scanning from: past an inline closure body, so a `Route::…` call nested
    # inside a handler is not registered as a route of its own.
    private def emit_handler_route(endpoints : Array(Endpoint),
                                   ctx : RouteScanContext,
                                   route_match : Regex::MatchData,
                                   methods : Array(String),
                                   full_path : String,
                                   constraints : Hash(String, String)? = nil) : Int32
      full_path = laravel_uri(full_path)
      offsets = ctx.offsets
      action_pos = offsets.end(route_match)
      route_line = ctx.base_line + offsets.line(offsets.begin(route_match)) - 1
      handler_body, next_pos, body_start_line = extract_inline_closure_body(offsets, action_pos, ctx.base_line, ctx.lexer)
      action = handler_body ? nil : resolve_route_action(offsets, action_pos, ctx.file_path, ctx.imports, ctx.controller, ctx.namespace)
      input_params = if handler_body
                       illuminate_request_params(handler_body)
                     else
                       action.try(&.[3]) || [] of Param
                     end

      # An inline closure is its own handler: name it by where it starts.
      handler = action.try(&.[4]) || body_start_line.try { |line| Handler.new("closure", ctx.file_path, line) }
      # The registration up to its handler (a `Route::middleware(...)->` chain)
      # and the statement past a closure body (for a controller action, from
      # the action on: `'middleware' =>` in the action array, `->middleware(...)`)
      # are what the route itself adds to its group's middleware.
      prelude = ctx.offsets.slice(offsets.begin(route_match), action_pos)
      tail = ctx.offsets.slice(next_pos, ctx.lexer.statement_end(next_pos))
      middleware_params = route_middleware_request_params(ctx.file_path, ctx.middleware + middleware_names(prelude + tail, ctx.imports))
      # Laravel applies the group's constraints and the registrar chain's when
      # it creates the route, then the registration's own (a fallback's
      # `.*`), then the route's own `->where()`; a later one wins.
      chain = chain_where_constraints(prelude)
      chain = chain.merge(constraints) if constraints
      url = constrain_placeholders(full_path, merged_constraints(ctx.constraints, chain, route_where_constraints(ctx, next_pos, tail)))
      controller_names = action.try(&.[5]) || NO_CTOR_NAMES
      check = (handler_body || action.try(&.[0])).try { |body| handler_user_check(body) }

      methods.each do |http_method|
        details = Details.new(PathInfo.new(ctx.file_path, route_line))
        array_roots = action.try(&.[6]) || [] of String
        params = extract_brace_path_params(full_path) + params_for_method(input_params, http_method, array_roots) + middleware_params
        endpoint = Endpoint.new(url, http_method, dedup_params(params), details.dup)
        endpoint.handler = handler
        tag_route_guard(endpoint, ctx.file_path, ctx.middleware, prelude + tail, ctx.imports, scoped_arrays(ctx.arrays, ctx.scopes, offsets.begin(route_match)), offsets.begin(route_match), check, controller_names)
        attach_route_callees(endpoint, handler_body, body_start_line, action, ctx.file_path) if ctx.include_callee
        endpoints << endpoint
      end

      next_pos
    end

    # `->where('path', '.*')` and its shorthands, chained after the route.
    # Laravel matches the placeholder against the regex, so `.*` lets one
    # placeholder span slashes and `[0-9]+` makes `/x/new` fall through to the
    # next route; the URL keeps the constraint as `{path:.*}` (Laravel is in
    # `URLPath::REGEX_PLACEHOLDER_TECHS`).
    WHERE_CALL_RE = /->\s*(where|whereNumber|whereAlpha|whereAlphaNumeric|whereUuid|whereUlid|whereIn)\s*\(/
    # The shorthands' patterns, as `CreatesRegularExpressionRouteConstraints`
    # spells them.
    WHERE_FIXED = {
      "whereNumber"       => "[0-9]+",
      "whereAlpha"        => "[a-zA-Z]+",
      "whereAlphaNumeric" => "[a-zA-Z0-9]+",
      "whereUuid"         => "[\\da-fA-F]{8}-[\\da-fA-F]{4}-[\\da-fA-F]{4}-[\\da-fA-F]{4}-[\\da-fA-F]{12}",
      "whereUlid"         => "[0-7][0-9a-hjkmnp-tv-zA-HJKMNP-TV-Z]{25}",
    }
    NO_CONSTRAINTS = {} of String => String

    # Constraints the route statement continuing at `from` (past its handler,
    # so a query builder `->where(...)` inside a closure body is not read)
    # puts on its placeholders. Only literal names and patterns.
    private def route_where_constraints(ctx : RouteScanContext, from : Int32, tail : String) : Hash(String, String)
      constraints = {} of String => String
      return constraints unless tail.includes?("->where")
      to = from + tail.size
      pos = from
      while (m = ctx.offsets.match(WHERE_CALL_RE, pos)) && (open = ctx.offsets.end(m) - 1) < to
        pos = open + 1
        next unless ctx.lexer.in_code?(open) && (close = ctx.lexer.matching_delimiter(open))
        collect_where_args(m[1], ctx.offsets.slice(open + 1, close), constraints)
      end
      constraints
    end

    # A `whereIn` value Laravel can implode: a string literal or a number.
    # An enum case or a variable has no value here, and drops the constraint.
    WHERE_IN_VALUE_RE = /(['"])([^'"]*)\1|(-?\d+(?:\.\d+)?)/

    # One `where`-family call's arguments into `constraints`: a shorthand's
    # fixed pattern for each name it lists, `whereIn`'s literal values joined
    # with `|` (as Laravel implodes them), a `(name, pattern)` pair or a
    # `[name => pattern]` array. `pair: false` reads a route registrar's
    # `where`, which takes only the array.

    private def collect_where_args(kind : String, args : String, constraints : Hash(String, String), pair : Bool = true) : Nil
      if kind == "whereIn"
        return unless m = args.match(/\A\s*(\[[^\[\]]*\]|['"]\w+['"])\s*,\s*\[([^\[\]]*)\]\s*\z/m)
        values = [] of String
        m[2].scan(WHERE_IN_VALUE_RE) do |token|
          if quoted = token[2]?
            values << quoted
          elsif number = token[3]?
            values << number
          end
        end
        # Only those literals: anything else (an enum case, a variable) has no value here.
        return if values.empty? || !m[2].gsub(WHERE_IN_VALUE_RE, "").delete(", \n\t\r").empty?
        m[1].scan(/['"](\w+)['"]/) { |name| constraints[name[1]] = values.join('|') }
      elsif fixed = WHERE_FIXED[kind]?
        args.scan(/['"](\w+)['"]/) { |name| constraints[name[1]] = fixed }
      elsif pair && (match = args.match(/\A\s*['"](\w+)['"]\s*,\s*(['"])(.+?)\2\s*\z/m))
        constraints[match[1]] = match[3]
      elsif args.lstrip.starts_with?('[')
        args.scan(/['"](\w+)['"]\s*=>\s*(['"])(.+?)\2/) { |entry| constraints[entry[1]] = entry[3] }
      end
    end

    # A route registrar's constraints: `Route::whereNumber('id')->group(...)`,
    # `Route::where(['id' => '[0-9]+'])->get(...)`, or a group's
    # `'where' => [...]` option. The registrar keeps a single `where`
    # attribute, so the last call of a chain replaces the earlier ones.
    REGISTRAR_WHERE_CALL_RE = /(?:->|::)\s*(where|whereNumber|whereAlpha|whereAlphaNumeric|whereUuid|whereUlid|whereIn)\s*\(/
    GROUP_WHERE_KEY_RE      = /['"]where['"]\s*=>\s*\[/

    private def chain_where_constraints(prelude : String) : Hash(String, String)
      return NO_CONSTRAINTS unless prelude.includes?("where")
      last = nil
      prelude.scan(REGISTRAR_WHERE_CALL_RE) do |m|
        stop = php_scan(prelude, m.end(0), "")
        last = {m[1], prelude[m.end(0)...stop]} if prelude[stop]? == ')'
      end
      if last
        constraints = {} of String => String
        collect_where_args(last[0], last[1], constraints, pair: false)
        return constraints
      end
      if key = prelude.match(GROUP_WHERE_KEY_RE)
        open = key.end(0) - 1
        stop = php_scan(prelude, open + 1, "")
        if prelude[stop]? == ']'
          constraints = {} of String => String
          collect_where_args("where", prelude[open..stop], constraints, pair: false)
          return constraints
        end
      end
      NO_CONSTRAINTS
    end

    # Laravel merges a group's constraints (outer, then inner), then the
    # registrar chain's on the route, then the route's own `->where()`;
    # a later one wins for the same parameter.
    private def merged_constraints(group : Hash(String, String), chain : Hash(String, String), own : Hash(String, String)) : Hash(String, String)
      return own if group.empty? && chain.empty?
      group.merge(chain).merge(own)
    end

    # The URI Laravel registers for a joined path: `Router::prefix` trims
    # the slashes off both ends of the group prefix and of the URI before
    # joining them, so `prefix('/pp/')` with `get('/')` is `/pp` and
    # `get('x/')` is `/x`. `Route::get('', …)` outside any prefix is `/`.
    # A binding field is dropped too (`strip_binding_fields`).
    private def laravel_uri(path : String) : String
      "/#{strip_binding_fields(path).strip('/')}"
    end

    # `{post:slug}` names the Eloquent column a model is bound by; the URL
    # segment is still `{post}` (or `{post?}` when optional), and any
    # `->where()` constraint is applied on top of that name afterwards.
    private def strip_binding_fields(path : String) : String
      return path unless path.includes?(':')
      path.gsub(/\{(\w+):\w+(\??)\}/, "{\\1\\2}")
    end

    # `{name}` -> `{name:regex}`. Laravel (via Symfony) drops a leading `^`
    # and trailing `$` from the requirement; a pattern the placeholder syntax
    # cannot carry is left off.
    #
    # An optional parameter keeps its marker before the constraint:
    # `{page?}` with `where('page', '.*')` is `{page?:.*}`.
    private def constrain_placeholders(path : String, constraints : Hash(String, String)) : String
      return path if constraints.empty?
      path.gsub(/\{(\w+)(\?)?\}/) do |whole, m|
        next whole unless regex = constraints[m[1]]?
        placeholder = "{#{m[1]}#{m[2]?}:#{regex.lchop('^').rchop('$')}}"
        Noir::URLPath::REGEX_PLACEHOLDER_RE.match(placeholder).try(&.[0]) == placeholder ? placeholder : whole
      end
    end

    # Append the single GET endpoint a `Route::view` / `redirect` /
    # `permanentRedirect` registers. These take a view name or a target URL
    # rather than a handler, so there is no closure body to skip and no callee
    # to resolve. Returns the position to resume scanning from.
    private def emit_static_route(endpoints : Array(Endpoint),
                                  ctx : RouteScanContext,
                                  route_match : Regex::MatchData,
                                  full_path : String,
                                  methods : Array(String)) : Int32
      match_end = ctx.offsets.end(route_match)
      statement_end = ctx.lexer.statement_end(match_end)
      # The route's own `->where(...)`: these return a `Route` like any other
      # registration.
      own = route_where_constraints(ctx, match_end, ctx.offsets.slice(match_end, statement_end))
      emit_registered_routes(endpoints, ctx, route_match, methods.map { |method| {method, full_path} }, own: own)
    end

    # Append one endpoint per `{method, path}` a statement registers with no
    # handler in the application to walk into: a static route, or the routes
    # a framework or package macro adds (`Auth::routes()`). Middleware and
    # guards come from the group and from `statement` (by default the whole
    # statement, so `Broadcast::routes(['middleware' => ...])` counts). The
    # group's constraints apply to every route the group creates; `own` adds
    # the statement's `->where()`.
    # Returns the position to resume scanning from.
    private def emit_registered_routes(endpoints : Array(Endpoint),
                                       ctx : RouteScanContext,
                                       route_match : Regex::MatchData,
                                       routes : Array(Tuple(String, String)),
                                       statement : String? = nil,
                                       own : Hash(String, String) = NO_CONSTRAINTS) : Int32
      start = ctx.offsets.begin(route_match)
      route_line = ctx.base_line + ctx.offsets.line(start) - 1
      match_end = ctx.offsets.end(route_match)
      statement ||= ctx.offsets.slice(start, ctx.lexer.statement_end(match_end))
      middleware_params = route_middleware_request_params(ctx.file_path, ctx.middleware + middleware_names(statement, ctx.imports))
      constraints = merged_constraints(ctx.constraints, NO_CONSTRAINTS, own)
      routes.each do |(http_method, path)|
        full_path = laravel_uri(path)
        params = extract_brace_path_params(full_path) + middleware_params
        endpoint = Endpoint.new(constrain_placeholders(full_path, constraints), http_method, dedup_params(params), Details.new(PathInfo.new(ctx.file_path, route_line)))
        tag_route_guard(endpoint, ctx.file_path, ctx.middleware, statement, ctx.imports, scoped_arrays(ctx.arrays, ctx.scopes, start), start)
        endpoints << endpoint
      end
      match_end
    end

    # The routes laravel/ui's `Auth::routes()` registers, as `{method, uri}`.
    # `login`, `logout`, `register` and `reset` default to on, `verify` to
    # off, and `confirm` to whether `Auth\ConfirmPasswordController` exists
    # in the namespace the macro's group sets: the enclosing one when
    # `Auth\LoginController` exists there, else `App\Http\Controllers`
    # nested in it.
    private def laravel_ui_auth_routes(options : String, namespace : String?, file_path : String) : Array(Tuple(String, String))
      flags = {} of String => Bool
      options.scan(/['"](\w+)['"]\s*=>\s*(true|false)\b/i) { |m| flags[m[1].downcase] = m[2].downcase == "true" }
      routes = [] of Tuple(String, String)
      routes.concat([{"GET", "login"}, {"POST", "login"}]) if flags.fetch("login", true)
      routes << {"POST", "logout"} if flags.fetch("logout", true)
      routes.concat([{"GET", "register"}, {"POST", "register"}]) if flags.fetch("register", true)
      if flags.fetch("reset", true)
        routes.concat([{"GET", "password/reset"}, {"POST", "password/email"}, {"GET", "password/reset/{token}"}, {"POST", "password/reset"}])
      end
      confirm = flags.fetch("confirm") do
        group = namespace && app_class_exists?("#{namespace}\\Auth\\LoginController", file_path) ? namespace : nested_namespace(namespace, "App\\Http\\Controllers")
        app_class_exists?("#{group}\\Auth\\ConfirmPasswordController", file_path)
      end
      routes.concat([{"GET", "password/confirm"}, {"POST", "password/confirm"}]) if confirm
      if flags.fetch("verify", false)
        routes.concat([{"GET", "email/verify"}, {"GET", "email/verify/{id}/{hash}"}, {"POST", "email/resend"}])
      end
      routes
    end

    # Whether the project's PSR-4 map puts a file at `fqcn`.
    private def app_class_exists?(fqcn : String, file_path : String) : Bool
      root = composer_project_root(file_path)
      return false if root.empty?
      app_class_path(fqcn, root).try { |file| scanned_file?(file) } || false
    end

    # Whether the scan has `path`: an excluded or unregistered file counts as
    # missing, as `CodeLocator#source_path?` decides.
    private def scanned_file?(path : String) : Bool
      !CodeLocator.instance.source_path?(path).nil?
    end

    # `Route::view` (and the page macros) is GET (and HEAD); a redirect is
    # registered with `any`.
    private def static_route_methods(kind : String) : Array(String)
      kind.downcase.in?("view", "inertia", "livewire") ? ["GET"] : ANY_ROUTE_HTTP_METHODS
    end

    # One piece of a `PATH_ARG`: a literal, a variable or a call.
    PATH_PIECE_RE = /\G\s*\.?\s*(?:(['"])([^'"]*)\1|\$(?:\w+->)*(\w+)|(?:[\w\\]+::|\\?(?:\w+\\)*)?(\w+)\s*\((?:[^()'"]++|['"][^'"]*['"])*+\))/

    # The path a `PATH_ARG` capture stands for: literals concatenated, a
    # `config('x.y')` with a literal default resolved, a variable the file
    # assigns a string (`$base = 'docs'`, also interpolated in a
    # double-quoted literal) read as its value, and any other expression
    # kept as a `{name}` placeholder (`'/c/' . $prefix` -> `/c/{prefix}`).
    # `values.at` is where the route is registered.
    private def laravel_path_arg(raw : String, values : ValueScope) : String
      if raw.size >= 2 && raw.index(raw[0], 1) == raw.size - 1
        return raw[0] == '"' ? interpolate_php_string(raw[1...-1], values) : raw[1...-1]
      end
      return eval_php_string(raw, values) || "" unless raw.starts_with?('\'') || raw.starts_with?('"')
      raw = resolve_config_calls(raw, values.file) if raw.includes?("config")
      path = String::Builder.new
      pos = 0
      while pos < raw.size && (m = raw.match(PATH_PIECE_RE, pos))
        if literal = m[2]?
          path << (m[1] == "\"" ? interpolate_php_string(literal, values) : literal)
        elsif (name = m[3]?) && m[0].matches?(/\A\s*\.?\s*\$\w+\z/) && (value = php_variable(name, values, 0))
          path << value
        else
          path << '{' << (m[3]? || m[4]) << '}'
        end
        pos = m.end(0)
      end
      path.to_s
    end

    INTERPOLATED_VAR_RE = /\{\$(\w+)\}|\$\{(\w+)\}|\$(\w++)(?!->|\[)/

    # A double-quoted literal's text with each variable it interpolates
    # (`$base`, `{$base}`, `${base}`) replaced by the string `values` says it
    # holds. One that does not evaluate is left as written.
    private def interpolate_php_string(text : String, values : ValueScope) : String
      return text unless text.includes?('$')
      text.gsub(INTERPOLATED_VAR_RE) do |whole, m|
        php_variable(m[1]? || m[2]? || m[3], values, 0) || whole
      end
    end

    # Path for a route registered behind a fluent chain. The chain is fed back
    # to `extract_group_prefix` as the `Route::…` text it would have seen ahead
    # of a `group(`, so `Route::prefix('v1')->get('/x')` picks its prefix up
    # exactly like a `Route::prefix('v1')->group(...)` body does.
    # Also whether the chain's prefix is unresolved.
    private def chained_full_path(prefix : String, chain : String, route_path : String, values : ValueScope) : Tuple(String, Bool)
      chain_prefix = extract_group_prefix("Route::#{chain}", values)
      # Router::createRoute applies the group prefix to the URI before the
      # Route constructor prepends the registrar's prefix from the action.
      {build_full_path(chain_prefix || "", build_full_path(prefix, route_path)), chain_prefix.nil?}
    end

    # Attach callees for a route handler. Inline `function`/`fn` closures
    # are extracted directly. For the dominant Laravel shape —
    # `[Controller::class, 'method']`, `'Controller@method'`, or an
    # single-action `Controller::class` — resolve the controller file from the
    # route file's `use` imports and pull callees from the action body so
    # controller-based routes are no longer callee/ai-context blind spots.
    private def attach_route_callees(endpoint : Endpoint,
                                     body : String?,
                                     start_line : Int32?,
                                     action : ControllerActionBody?,
                                     routes_file_path : String)
      if body && start_line
        callees = Noir::PhpCalleeExtractor.callees_for_body(body, routes_file_path, start_line)
        attach_php_callees(endpoint, callees)
        return
      end
      return unless action

      callees = Noir::PhpCalleeExtractor.callees_for_body(action[0], action[1], action[2])
      attach_php_callees(endpoint, callees)
    end

    # The controller action a route's handler argument names, resolved to
    # its body, file, line and request params.
    private def resolve_route_action(offsets : Noir::CharOffsets,
                                     action_pos : Int32,
                                     routes_file_path : String,
                                     imports : Hash(String, String),
                                     controller : String?,
                                     namespace : String?) : ControllerActionBody?
      action = extract_route_action(offsets, action_pos, controller, namespace)
      return unless action
      resolve_controller_action_body(action[0], action[1], routes_file_path, imports)
    end

    # A GET (or HEAD) request carries its input in the query string.
    private def params_for_method(params : Array(Param), http_method : String, array_roots : Array(String) = [] of String) : Array(Param)
      return params unless http_method.in?("GET", "HEAD")
      params.map do |param|
        next param unless param.param_type == "form"
        name = array_roots.includes?(param.name) ? "#{param.name}[]" : param.name
        Param.new(name, param.value, "query")
      end
    end

    # `get()` reads the query string or the body, whichever has the key, so
    # it follows the method like `input()` does (`params_for_method` makes it
    # query on GET) instead of claiming the query string on a POST.
    protected def illuminate_read_type(accessor : String) : String
      accessor == "get" ? "form" : super
    end

    # Any class type hint: a FormRequest need not be named `*Request`
    # (`login(LoginUser $request)`), `form_request_hint?` decides.
    FORM_REQUEST_HINT_RE = /([A-Za-z_\\][\w\\]*)\s+\$/
    THIS_CALL_RE         = /\$this->(\w+)\s*\(/
    RULES_METHOD_RE      = /(?:public|protected|private)\s+function\s+rules\s*\(/

    # Request params of the controller action whose `(` ends at `sig_pos` in
    # `content`: reads in its body plus the `rules()` keys of every
    # FormRequest it type-hints (`store(StorePostRequest $request)`).
    private def controller_action_params(source : ControllerSource,
                                         signature_match : Regex::MatchData,
                                         body : String,
                                         routes_file_path : String) : Array(Param)
      klass = source.offsets.content
      params = illuminate_request_params(body, klass)
      # Input read by the class's own helpers the action calls
      # (`$this->validateLogin($request)`), one level deep.
      helpers = body.scan(THIS_CALL_RE).map(&.[1]).uniq!
      helpers.each do |name|
        next if name == signature_match[1]
        next unless (helper = source.first_methods[name]?) && (helper_body = method_body(source, helper))
        params.concat(illuminate_request_params(helper_body[0], klass))
      end
      params.concat(static_helper_request_params(body, source, routes_file_path)) if body.includes?("$request")
      signature = source.offsets.match(SIGNATURE_RE, source.offsets.char(signature_match.byte_end(0))).try(&.[0]) || ""

      signature.scan(FORM_REQUEST_HINT_RE) do |m|
        short = m[1].split('\\').last
        next unless short[0].uppercase?
        # `use App\Http\Requests\Common\Item as Request;` names an app
        # FormRequest `Request`; only the framework's own `Request` is skipped.
        aliased = short == "Request"
        if aliased
          imported = source.imports["Request"]?
          next if imported.nil? || imported.lstrip('\\').starts_with?("Illuminate\\") || imported.lstrip('\\').starts_with?("Symfony\\")
        end
        request_path = resolve_controller_path(m[1], routes_file_path, source.imports)
        next unless request_path && File.exists?(request_path)
        next if (aliased || !short.ends_with?("Request")) && !form_request_class?(request_path, routes_file_path)
        params.concat(form_request_params(request_path, routes_file_path))
      end
      dedup_params(params)
    end

    FORM_REQUEST_ARRAY_ROOT_RE = /(['"])([\w-]+)\.\*[^'"]*\1\s*=>/

    private def controller_action_array_roots(source : ControllerSource,
                                              signature_match : Regex::MatchData,
                                              routes_file_path : String) : Array(String)
      signature = source.offsets.match(SIGNATURE_RE, source.offsets.char(signature_match.byte_end(0))).try(&.[0]) || ""
      roots = [] of String
      signature.scan(FORM_REQUEST_HINT_RE) do |m|
        short = m[1].split('\\').last
        next unless short[0].uppercase?
        aliased = short == "Request"
        if aliased
          imported = source.imports["Request"]?
          next if imported.nil? || imported.lstrip('\\').starts_with?("Illuminate\\") || imported.lstrip('\\').starts_with?("Symfony\\")
        end
        request_path = resolve_controller_path(m[1], routes_file_path, source.imports)
        next unless request_path && File.exists?(request_path)
        next if (aliased || !short.ends_with?("Request")) && !form_request_class?(request_path, routes_file_path)
        roots.concat(form_request_array_roots(request_path, routes_file_path))
      end
      roots.uniq!
    end

    # A wildcard FormRequest rule such as `settings.*` means the top-level
    # input is an array. Preserve Laravel's bracketed query notation when a
    # GET action reads that array (`settings[]`), while POST bodies retain the
    # field name `settings`.
    private def form_request_array_roots(path : String, routes_file_path : String, depth : Int32 = 0) : Array(String)
      return [] of String if depth >= 4
      if cached = @source_cache_mutex.synchronize { @form_request_array_roots[path]? }
        return cached
      end

      content = php_code(read_file_content(path))
      roots = [] of String
      if (method = content.match(RULES_METHOD_RE)) && (rules_body = extract_php_method_body_after(content, method.begin(0)))
        body = rules_body[0]
        lexer = Noir::PhpLexer.new(body, php_mode: true)
        body.scan(FORM_REQUEST_ARRAY_ROOT_RE) do |m|
          roots << m[2] if lexer.literal?(m.begin(0))
        end
      end
      if parent = parent_class_file(path, routes_file_path)
        roots.concat(form_request_array_roots(parent, routes_file_path, depth + 1))
      end
      roots.uniq!
      @source_cache_mutex.synchronize { @form_request_array_roots[path] ||= roots }
    end

    @form_request_class = {} of String => Bool

    # Whether the class in `path` extends `FormRequest`, directly or through
    # base classes of the app (a few levels up).
    private def form_request_class?(path : String, routes_file_path : String, depth : Int32 = 0) : Bool
      cached = @source_cache_mutex.synchronize { @form_request_class[path]? }
      return cached unless cached.nil?
      content = php_code(controller_source(path).offsets.content)
      parent = content.match(CLASS_EXTENDS_RE).try(&.[1])
      found = if parent.nil?
                false
              elsif parent.split('\\').last == "FormRequest"
                true
              else
                depth < 3 && (file = parent_class_file(path, routes_file_path)) ? form_request_class?(file, routes_file_path, depth + 1) : false
              end
      @source_cache_mutex.synchronize { @form_request_class[path] = found }
    end

    # `Resolver::resolve($request)`: a static method of an app class (one
    # the project's PSR-4 autoload maps, never a vendor class) handed the
    # request as its first argument reads it under its own parameter name.
    STATIC_REQUEST_CALL_RE = /(?<![\w\\$>])(\\?[A-Z][\w\\]*)::(\w+)\s*\(\s*\$request\s*[,)]/
    NAMESPACE_DECL_RE      = /\bnamespace\s+([\w\\]+)\s*;/

    private def static_helper_request_params(body : String, source : ControllerSource, routes_file_path : String) : Array(Param)
      params = [] of Param
      namespace = source.offsets.match(NAMESPACE_DECL_RE, 0).try(&.[1])
      root = composer_project_root(routes_file_path)
      body.scan(STATIC_REQUEST_CALL_RE) do |call|
        fqcn = qualify_class(call[1], source.imports, namespace)
        next unless (path = app_class_path(fqcn, root)) && File.exists?(path)
        content = php_code(read_file_content(path))
        # The first parameter takes the request: untyped or a `Request`.
        next unless sig = content.match(/(?:public|protected|private)\s+static\s+function\s+#{call[2]}\s*\(\s*(?:\??([\w\\]+)\s+)?\$(\w+)/)
        next if (type = sig[1]?) && !type.ends_with?("Request")
        next unless helper = extract_php_method_body_after(content, sig.begin(0)).try(&.[0])
        # Only the first parameter is the request this route received.
        helper = helper.gsub(/\$request\b/, "$__noir_other").gsub(/\$#{sig[2]}\b/, "$request") unless sig[2] == "request"
        params.concat(illuminate_request_params(helper))
      end
      params
    end

    # A FormRequest is the request: `$this->input('x')` in its own methods
    # reads input, and so does `$this->helper('x')` when the helper (on the
    # class or a trait it uses) hands its first parameter to such a read.
    THIS_READ_RE         = /\$this\s*->\s*(#{ILLUMINATE_ACCESSORS})\s*\(\s*(['"])([^'"]+)\2/
    THIS_LITERAL_CALL_RE = /\$this\s*->\s*(\w+)\s*\(\s*['"]([\w-]+)['"]/
    ACCESSOR_NAME_RE     = /\A(?:#{ILLUMINATE_ACCESSORS})\z/
    CLASS_DECL_RE        = /\b(?:abstract\s+|final\s+)*class\s+\w+[^{]*\{/
    TRAIT_USE_RE         = /(?:^|[;{}])\s*use\s+([\w\\]+(?:\s*,\s*[\w\\]+)*)\s*[;{]/m

    # Input one FormRequest file reads, read once per scan: its `rules()` keys
    # and the reads above. A rules key also read through an explicit
    # `query`/`header`/`cookie` accessor takes that location: the rules only
    # say the field exists, the accessor says where it comes from.
    private def form_request_params(path : String, routes_file_path : String) : Array(Param)
      if cached = @source_cache_mutex.synchronize { @form_request_params[path]? }
        return cached
      end

      content = php_code(read_file_content(path))
      rules = [] of Param
      if (m = content.match(RULES_METHOD_RE)) && (rules_body = extract_php_method_body_after(content, m.begin(0)))
        rules = form_request_rule_params(path, content, rules_body[0], routes_file_path)
      end
      reads = form_request_reads(content, routes_file_path)
      located = reads.reject { |r| r.param_type == "form" }.map(&.name).to_set
      params = dedup_params(reads + rules.reject { |r| located.includes?(r.name) })
      @source_cache_mutex.synchronize { @form_request_params[path] ||= params }
    end

    private def form_request_rule_params(path : String, content : String, rules : String,
                                         routes_file_path : String) : Array(Param)
      params = rule_key_params(rules) + composed_rule_params(content, rules, routes_file_path)
      params.concat(returned_rule_expression_params(content, rules))
      params.concat(rule_provider_params(path, content, rules, routes_file_path))
      params.concat(form_request_loop_rule_params(content, rules))
      dedup_params(params)
    end

    # Resolve literal rules returned directly or through a local variable / a
    # `$this->rulesArray()` method. `resolve_rules` deliberately reads source;
    # it never evaluates application code or guesses a runtime branch.
    private def returned_rule_expression_params(content : String, body : String) : Array(Param)
      lexer = Noir::PhpLexer.new(body, php_mode: true)
      params = [] of Param
      body.scan(/\breturn\b/) do |ret|
        next unless lexer.in_code?(ret.begin(0))
        expression = body[ret.end(0)...lexer.expression_end(ret.end(0))].strip
        resolve_rules(expression, body, lexer, content, 0).try { |found| params.concat(found) }
      end
      params
    end

    RULE_PROVIDER_CALL_RE     = /(?<![\w\\$>])(?:(self|static|parent)|(\\?[A-Za-z_][\w\\]*))::(rules|rulesFor|answerRules)\s*\(/
    APP_RULE_PROVIDER_CALL_RE = /\bapp\s*\(\s*(\\?[A-Za-z_][\w\\]*)::class\s*\)\s*->\s*(validationRules)\s*\(/

    # Follow only methods whose names identify validation rules. The
    # `validationRules()` service case keeps only its common local array when
    # a runtime branch chooses extra rules.
    private def rule_provider_params(path : String, content : String, body : String, routes_file_path : String,
                                     seen : Set(String) = Set(String).new, depth : Int32 = 0) : Array(Param)
      return [] of Param if depth >= 5
      params = [] of Param
      lexer = Noir::PhpLexer.new(body, php_mode: true)
      imports = parse_use_imports(content)
      namespace = content.match(NAMESPACE_DECL_RE).try(&.[1])
      root = composer_project_root(routes_file_path)

      body.scan(RULE_PROVIDER_CALL_RE) do |call|
        next unless lexer.in_code?(call.begin(0))
        class_name = call[1]?.presence || call[2]
        method_name = call[3]
        helper_path = case class_name
                      when "self", "static" then path
                      when "parent"         then parent_class_file(path, routes_file_path)
                      else
                        app_class_path(qualify_class(class_name, imports, namespace), root)
                      end
        next unless helper_path && File.file?(helper_path)
        key = "#{helper_path}\0#{method_name}"
        next if seen.includes?(key)
        seen << key
        found = rule_provider_method_params(
          helper_path, method_name, routes_file_path, seen, depth + 1, call, body, lexer
        )
        removed = unconditionally_removed_rule_keys(body, lexer, call.end(0))
        params.concat(found.reject { |param| removed.includes?(param.name) })
      end

      body.scan(APP_RULE_PROVIDER_CALL_RE) do |call|
        next unless lexer.in_code?(call.begin(0))
        fqcn = qualify_class(call[1], imports, namespace)
        next unless helper_path = app_class_path(fqcn, root)
        next unless File.file?(helper_path)
        key = "#{helper_path}\0#{call[2]}"
        next if seen.includes?(key)
        seen << key
        found = rule_provider_method_params(
          helper_path, call[2], routes_file_path, seen, depth + 1, call, body, lexer
        )
        removed = unconditionally_removed_rule_keys(body, lexer, call.end(0))
        params.concat(found.reject { |param| removed.includes?(param.name) })
      end

      dedup_params(params)
    end

    private def rule_provider_method_params(path : String, method_name : String, routes_file_path : String,
                                            seen : Set(String), depth : Int32,
                                            call : Regex::MatchData? = nil, caller_body : String? = nil,
                                            caller_lexer : Noir::PhpLexer? = nil) : Array(Param)
      content = php_code(controller_source(path).offsets.content)
      parser = Noir::PhpBlockParser.new(content)
      return [] of Param unless body = declared_method(parser, method_name).presence
      params = [] of Param
      if method_name == "validationRules"
        params.concat(validation_rule_provider_params(content, body))
      else
        params.concat(returned_rule_expression_params(content, body))
        params.concat(composed_rule_params(content, body, routes_file_path))
        params.concat(rule_key_params(body))
        if call && caller_body && caller_lexer
          open = call.end(0) - 1
          caller_lexer.matching_delimiter(open).try do |close|
            args = top_level_args(caller_lexer, caller_body, open + 1, close)
            params.concat(default_rule_key_params(content, body, method_name, args.size))
          end
        else
          params.concat(default_rule_key_params(content, body, method_name, 0))
        end
      end
      params.concat(rule_provider_params(path, content, body, routes_file_path, seen, depth))
      dedup_params(params)
    end

    private def unconditionally_removed_rule_keys(body : String, lexer : Noir::PhpLexer,
                                                  from : Int32 = 0) : Set(String)
      parser = Noir::PhpBlockParser.new(lexer)
      removed = Set(String).new
      body.scan(/\bunset\s*\(/) do |unset|
        next if unset.begin(0) < from
        next unless lexer.in_code?(unset.begin(0)) && parser.path(unset.begin(0)).empty?
        next unless close = lexer.matching_delimiter(unset.end(0) - 1)
        top_level_args(lexer, body, unset.end(0), close).each do |arg|
          arg.scan(/\$rules\s*\[\s*['"]([\w.-]+)['"]\s*\]/) { |key| removed << key[1] }
        end
      end
      removed
    end

    private def validation_rule_provider_params(content : String, body : String) : Array(Param)
      lexer = Noir::PhpLexer.new(body, php_mode: true)
      has_runtime_branch = body.scan(/\b(?:if|switch|match)\b/).any? { |branch| lexer.in_code?(branch.begin(0)) }
      return returned_rule_expression_params(content, body) unless has_runtime_branch

      params = [] of Param
      body.scan(/\breturn\s+array_merge\s*\(/) do |ret|
        next unless lexer.in_code?(ret.begin(0)) && (close = lexer.matching_delimiter(ret.end(0) - 1))
        args = top_level_args(lexer, body, ret.end(0), close)
        next unless local = args.first?.try(&.match(/\A\$(\w+)\z/))
        variable = local[1]
        body.scan(/\$#{Regex.escape(variable)}\s*=(?![=>])\s*\[/) do |assignment|
          next unless lexer.in_code?(assignment.begin(0)) && open_brackets(lexer, assignment.begin(0)).empty?
          open = assignment.end(0) - 1
          next unless array_close = lexer.matching_delimiter(open)
          params.concat(rule_key_params(body[open..array_close]))
        end
      end
      dedup_params(params)
    end

    # Some reusable rule providers build a key from a default string
    # argument (`$key => ...`, `"{$key}.*" => ...`). Include its root only
    # when the caller did not pass that argument explicitly.
    private def default_rule_key_params(content : String, body : String, method_name : String,
                                        supplied_args : Int32) : Array(Param)
      sig = content.match(/function\s+#{Regex.escape(method_name)}\s*\(/) || return [] of Param
      lexer = Noir::PhpLexer.new(content, php_mode: true)
      open = sig.end(0) - 1
      close = lexer.matching_delimiter(open) || return [] of Param
      args = top_level_args(lexer, content, open + 1, close)
      body_lexer = Noir::PhpLexer.new(body, php_mode: true)
      args.each_with_index do |arg, index|
        next if index < supplied_args
        next unless default = arg.match(/\$(\w+)\s*=\s*['"]([\w.-]+)['"]\s*\z/)
        variable = default[1]
        key_pattern = /(?:"[^"]*(?:\{\$#{variable}\}|\$#{variable})[^"]*"\s*=>|\$#{variable}\s*=>)/
        key_used = false
        body.scan(key_pattern) do |use|
          key_used = true if body_lexer.in_code?(use.begin(0)) || body_lexer.literal?(use.begin(0))
        end
        return [Param.new(default[2].split('.').first, "", "form")] if key_used
      end
      [] of Param
    end

    RULES_FOREACH_RE    = /\bforeach\s*\(\s*(\[[^\]]*\]|(?:self|static)::[A-Z_][A-Z0-9_]*)\s+as\s+\$(\w+)\s*\)\s*\{/
    RULE_STRING_LIST_RE = /\A\s*(?:(['"])[\w.-]+\1\s*(?:,\s*|\z))+\z/

    # A literal or constant string list assigned into `$rules[$field]` names
    # a finite set of body fields. A dotted use such as `$rules[$block.'.name']`
    # contributes the block root (`billing`), not each nested property.
    private def form_request_loop_rule_params(content : String, body : String) : Array(Param)
      lexer = Noir::PhpLexer.new(body, php_mode: true)
      params = [] of Param
      body.scan(RULES_FOREACH_RE) do |loop|
        next unless lexer.in_code?(loop.begin(0)) && (close = lexer.matching_delimiter(loop.end(0) - 1))
        variable = loop[2]
        loop_body = body[loop.end(0)...close]
        next unless loop_body.matches?(/\$rules\s*\[\s*\$#{variable}\s*(?:\]|\.)/)
        rule_list_values(content, loop[1]).each { |name| params << Param.new(name, "", "form") }
      end
      dedup_params(params)
    end

    private def rule_list_values(content : String, list : String) : Array(String)
      values = if constant = list.match(/\A(?:self|static)::([A-Z_][A-Z0-9_]*)\z/)
                 declaration = content.match(/\bconst\s+#{Regex.escape(constant[1])}\s*=\s*\[/) || return [] of String
                 lexer = Noir::PhpLexer.new(content, php_mode: true)
                 open = declaration.end(0) - 1
                 close = lexer.matching_delimiter(open) || return [] of String
                 content[open + 1...close]
               elsif bracketed = list.match(/\A\[(.*)\]\z/m)
                 bracketed[1]
               else
                 return [] of String
               end
      return [] of String unless values.matches?(RULE_STRING_LIST_RE)
      values.scan(/['"]([\w.-]+)['"]/).map(&.[1])
    end

    # `rules()` composed from a helper's array, `...$this->folderRules()` or
    # `array_merge([...], $this->folderRules())`: the helper's keys, from the
    # class or a trait it uses.
    SPREAD_RULES_RE           = /\.\.\.\s*\$this\s*->\s*(\w+)\s*\(\s*\)\s*(?=[,\]])/
    ARRAY_MERGE_RE            = /\barray_merge\s*\(/
    WHOLE_THIS_CALL_RE        = /\A\$this\s*->\s*(\w+)\s*\(\s*\)\z/
    WHOLE_RETURN_THIS_CALL_RE = /\A\s*return\s+\$this\s*->\s*(\w+)\s*\(\s*\)\s*;?\s*\z/m
    RETURN_THIS_CALL_RE       = /\breturn\s+\$this\s*->\s*(\w+)\s*\(\s*\)\s*;?/

    private def composed_rule_params(content : String, rules : String, routes_file_path : String) : Array(Param)
      names = composed_rule_helpers(rules)
      return [] of Param if names.empty?
      sources = [content] + used_trait_sources(content, routes_file_path)
      names.flat_map do |name|
        sig_re = /(?:public|protected|private)\s+(?:static\s+)?function\s+#{name}\s*\(\s*\)\s*(?::\s*[^{;]+)?\{/
        sources.compact_map do |source|
          next unless sig = source.match(sig_re)
          extract_php_method_body_after(source, sig.begin(0)).try { |body| rule_key_params(body[0]) }
        end.first? || [] of Param
      end
    end

    # Helpers whose array is one of the rules: a `...$this->x()` element of
    # the returned array itself, or a whole `$this->x()` argument of a
    # statement-level `array_merge(...)` (`return array_merge(...)`). A call inside an entry's value (a
    # closure rule, `Rule::when(...)`) is not.
    private def composed_rule_helpers(rules : String) : Array(String)
      return [] of String unless rules.includes?("$this")
      lexer = Noir::PhpLexer.new(rules, php_mode: true)
      names = [] of String
      rules.match(WHOLE_RETURN_THIS_CALL_RE).try { |call| names << call[1] }
      rules.scan(RETURN_THIS_CALL_RE) do |call|
        name = call[1]
        next unless name.ends_with?("Rules") || name == "rules"
        next unless lexer.in_code?(call.begin(0))
        next if open_brackets(lexer, call.begin(0)).includes?('[')
        names << name
      end
      rules.scan(SPREAD_RULES_RE) do |m|
        names << m[1] if lexer.in_code?(m.begin(0)) && open_brackets(lexer, m.begin(0)) == ['[']
      end
      rules.scan(ARRAY_MERGE_RE) do |m|
        open = m.end(0) - 1
        next unless lexer.in_code?(open) && open_brackets(lexer, m.begin(0)).empty?
        next unless close = lexer.matching_delimiter(open)
        top_level_args(lexer, rules, open + 1, close).each { |arg| arg.match(WHOLE_THIS_CALL_RE).try { |call| names << call[1] } }
      end
      names.uniq
    end

    # The brackets still open at `pos`, outermost first.
    private def open_brackets(lexer : Noir::PhpLexer, pos : Int32) : Array(Char)
      stack = [] of Char
      lexer.masked.each_with_index do |c, i|
        break if i >= pos
        case c
        when '(', '[', '{' then stack << c
        when ')', ']', '}' then stack.pop?
        end
      end
      stack
    end

    private def form_request_reads(content : String, routes_file_path : String) : Array(Param)
      params = [] of Param
      content.scan(THIS_READ_RE) do |m|
        params << Param.new(m[3], "", illuminate_read_type(m[1])) if static_php_input_name?(m[3], m[2])
      end
      calls = content.scan(THIS_LITERAL_CALL_RE).reject(&.[1].matches?(ACCESSOR_NAME_RE))
      return params if calls.empty?

      sources = [content] + used_trait_sources(content, routes_file_path)
      read_types = {} of String => String?
      calls.each do |call|
        type = read_types.fetch(call[1]) { read_types[call[1]] = helper_read_type(sources, call[1]) }
        params << Param.new(call[2], "", type) if type
      end
      params
    end

    # Sources of the traits the class in `content` uses, found by PSR-4.
    private def used_trait_sources(content : String, routes_file_path : String) : Array(String)
      class_members(content, routes_file_path).traits.map { |(_, file)| php_code(read_file_content(file)) }
    end

    CLASS_EXTENDS_RE   = /\bclass\s+\w+\s+extends\s+(\\?[A-Za-z_][\w\\]*)/
    TRAIT_INSTEADOF_RE = /(?:([\w\\]+)::)?(\w+)\s+insteadof\s+[\w\\\s,]+;/
    TRAIT_ALIAS_RE     = /(?:([\w\\]+)::)?(\w+)\s+as\s+(?:(?:public|protected|private)\s+)?(\w+)\s*;/
    VISIBILITY_WORDS   = {"public", "protected", "private"}

    # What a class takes its methods from besides itself: the traits it uses
    # ({short name, file}), the `insteadof` choices and `as` aliases of its
    # trait block, and the class it extends.
    private record ClassMembers, traits : Array(Tuple(String, String)), insteadof : Hash(String, String),
      aliases : Hash(String, Tuple(String?, String)), parent : String?

    private def class_members(content : String, routes_file_path : String) : ClassMembers
      traits = [] of Tuple(String, String)
      insteadof = {} of String => String
      aliases = {} of String => Tuple(String?, String)
      return ClassMembers.new(traits, insteadof, aliases, nil) unless decl = content.match(CLASS_DECL_RE)
      header = content[0...decl.begin(0)]
      imports = parse_use_imports(header)
      namespace = header.match(/\bnamespace\s+([\w\\]+)\s*;/).try(&.[1])
      resolve = ->(ref : String) do
        file = resolve_controller_path("\\#{qualify_class(ref, imports, namespace)}", routes_file_path, EMPTY_IMPORTS)
        file if file && File.exists?(file)
      end
      body = content[decl.end(0)..]
      body.scan(TRAIT_USE_RE) do |m|
        m[1].split(',').each { |ref| resolve.call(ref.strip).try { |file| traits << {ref.strip.split('\\').last, file} } }
        next unless m[0].ends_with?('{') && (close = body.index('}', m.end(0)))
        rules = body[m.end(0)...close]
        rules.scan(TRAIT_INSTEADOF_RE) { |r| r[1]?.try { |trait| insteadof[r[2]] = trait.split('\\').last } }
        rules.scan(TRAIT_ALIAS_RE) do |r|
          aliases[r[3]] = {r[1]?.try(&.split('\\').last), r[2]} unless VISIBILITY_WORDS.includes?(r[3])
        end
      end
      parent = content[decl.begin(0)..decl.end(0)].match(CLASS_EXTENDS_RE).try { |m| resolve.call(m[1]) }
      ClassMembers.new(traits, insteadof, aliases, parent)
    end

    @class_members = {} of String => ClassMembers

    private def cached_class_members(path : String, routes_file_path : String) : ClassMembers
      @source_cache_mutex.synchronize { @class_members[path]? } || begin
        found = class_members(php_code(controller_source(path).offsets.content), routes_file_path)
        @source_cache_mutex.synchronize { @class_members[path] = found }
      end
    end

    # The class the class in `path` extends, when it is the app's.
    private def parent_class_file(path : String, routes_file_path : String) : String?
      cached_class_members(path, routes_file_path).parent.try { |parent| parent unless parent == path }
    end

    # {source, signature, file} of `method_name` as PHP resolves it on the
    # class in `path`: its own method, else an `as` alias or one a used
    # trait provides (the `insteadof` choice when traits conflict), else
    # the parent class's (and theirs, a few levels up).
    private def find_action(path : String, method_name : String, routes_file_path : String, depth : Int32 = 0) : Tuple(ControllerSource, Regex::MatchData, String)?
      source = controller_source(path)
      if method_match = source.first_methods[method_name]?
        return {source, method_match, path}
      end
      return if depth > 3
      members = cached_class_members(path, routes_file_path)
      traits = members.traits.reject { |(_, file)| file == path }
      if target = members.aliases[method_name]?
        trait, original = target
        traits.each do |(name, file)|
          next if trait && name != trait
          find_action(file, original, routes_file_path, depth + 1).try { |hit| return hit }
        end
      end
      if chosen = members.insteadof[method_name]?
        traits = traits.select { |(name, _)| name == chosen }
      end
      traits.each { |(_, file)| find_action(file, method_name, routes_file_path, depth + 1).try { |hit| return hit } }
      members.parent.try { |parent| find_action(parent, method_name, routes_file_path, depth + 1) unless parent == path }
    end

    # The read type of the accessor helper `name` hands its first parameter
    # to (`function convertString(string $field) { $this->get($field) … }`).
    private def helper_read_type(sources : Array(String), name : String) : String?
      sig_re = /(?:public|protected|private)\s+(?:static\s+)?function\s+#{name}\s*\(\s*(?:\??[\w\\|]+\s+)?\$(\w+)/
      sources.each do |source|
        next unless sig = source.match(sig_re)
        next unless body = extract_php_method_body_after(source, sig.begin(0)).try(&.[0])
        next unless read = body.match(/\$this\s*->\s*(#{ILLUMINATE_ACCESSORS})\s*\(\s*\$#{sig[1]}\b/)
        return illuminate_read_type(read[1])
      end
      nil
    end

    private def controller_source(path : String) : ControllerSource
      if cached = @source_cache_mutex.synchronize { @controller_sources[path]? }
        return cached
      end

      content = read_file_content(path)
      methods = [] of Regex::MatchData
      first_methods = {} of String => Regex::MatchData
      content.scan(METHOD_DEF_RE) do |m|
        methods << m
        first_methods[m[1]] ||= m
      end
      source = ControllerSource.new(Noir::CharOffsets.new(content), parse_use_imports(content), methods, first_methods)
      @source_cache_mutex.synchronize { @controller_sources[path] ||= source }
    end

    # The action whose signature is `signature_match`, as
    # `extract_php_method_body_after` would cut it, but in O(body): no copy of
    # the rest of the file and no newline count from the top.
    private def controller_action(source : ControllerSource,
                                  signature_match : Regex::MatchData,
                                  controller_path : String,
                                  routes_file_path : String,
                                  middleware : Array(CtorName)) : ControllerActionBody?
      body, brace = method_body(source, signature_match) || return
      start_line = source.offsets.line(source.offsets.char(brace))
      signature_line = source.offsets.line(source.offsets.char(signature_match.byte_begin(1)))
      handler = Handler.new("#{File.basename(controller_path, ".php")}@#{signature_match[1]}", controller_path, signature_line)
      {body, controller_path, start_line, controller_action_params(source, signature_match, body, routes_file_path), handler, middleware,
       controller_action_array_roots(source, signature_match, routes_file_path)}
    end

    # {body, byte offset of its `{`} of the method whose signature is
    # `signature_match`.
    private def method_body(source : ControllerSource, signature_match : Regex::MatchData) : Tuple(String, Int32)?
      content = source.offsets.content
      brace = content.byte_index('{'.ord.to_u8, signature_match.byte_end(0))
      return unless brace
      close = find_matching_php_close_brace_at_byte(content, brace)
      return unless close && close > brace + 1
      {content.byte_slice(brace + 1, close - brace - 1), brace}
    end

    # Parse the controller reference that follows a route's path argument.
    # Returns {class, method} where `class` may be a short name (resolved
    # later via `use` imports) or a fully-qualified `\App\...` name.
    private def extract_route_action(offsets : Noir::CharOffsets, pos : Int32, controller : String?, namespace : String?) : Tuple(String, String)?
      scan_pos = pos
      while offsets.ascii_whitespace?(scan_pos)
        scan_pos += 1
      end
      return unless scan_pos < offsets.content.size

      # [Controller::class, 'method']
      if m = offsets.match(/\G\[\s*([A-Za-z_\\][\w\\]*)::class\s*,\s*['"]([A-Za-z_]\w*)['"]/, scan_pos)
        return {m[1], m[2]}
      end

      # 'Controller@method' / "App\\...\\Controller@method", bare or as the
      # `uses` of an action array (`['uses' => 'Controller@method', 'as' => …]`).
      # Laravel prefixes the group namespace to these string actions only.
      if m = offsets.match(/\G['"]([\w\\]+)@([A-Za-z_]\w*)['"]/, scan_pos) ||
             offsets.match(USES_ACTION_RE, scan_pos)
        return {namespaced_action(namespace, m[1]), m[2]}
      end

      # Single-action (`__invoke`) controller: Controller::class
      if m = offsets.match(/\G([A-Za-z_\\][\w\\]*)::class\s*\)/, scan_pos)
        return {m[1], "__invoke"}
      end

      # A bare 'method' inside a `Route::controller(X::class)->group(...)`
      if controller && (m = offsets.match(/\G['"]([A-Za-z_]\w*)['"]/, scan_pos))
        return {controller, m[1]}
      end

      nil
    end

    USES_ACTION_RE = /\G(?:\[|array\s*\()[^\[\];]*?['"]uses['"]\s*=>\s*['"]([\w\\]+)@([A-Za-z_]\w*)['"]/i

    # A string action in a namespaced group, as Laravel's `Router` resolves it:
    # the group namespace is prepended unless the action starts with `\`. The
    # result is fully qualified (leading `\`), so the route file's imports
    # no longer apply to it.
    private def namespaced_action(namespace : String?, class_ref : String) : String
      return class_ref if namespace.nil? || class_ref.starts_with?('\\')
      "\\#{namespace}\\#{class_ref}"
    end

    # Laravel's `RouteGroup::formatNamespace`: a nested group's namespace is
    # relative to its parent's unless it starts with `\`.
    private def nested_namespace(outer : String?, inner : String?) : String?
      return outer unless inner
      return inner.strip('\\') if outer.nil? || inner.starts_with?('\\')
      "#{outer.strip('\\')}\\#{inner.strip('\\')}"
    end

    private def resolve_controller_action_body(class_ref : String,
                                               method_name : String,
                                               routes_file_path : String,
                                               imports : Hash(String, String)) : ControllerActionBody?
      controller_path = resolve_controller_path(class_ref, routes_file_path, imports)
      return unless controller_path && File.exists?(controller_path)

      found = find_action(controller_path, method_name, routes_file_path)
      return framework_reset_trait_action(controller_path, method_name, routes_file_path) unless found
      controller_action(found[0], found[1], found[2], routes_file_path, constructor_middleware(controller_path, method_name, routes_file_path))
    rescue e
      logger.debug "Error resolving Laravel handler #{class_ref}::#{method_name}: #{e}"
      nil
    end

    # Laravel's framework ResetsPasswords trait owns the reset() action and
    # validates these four fixed fields. The framework source is outside the
    # app's PSR-4 tree, so synthesize its known inputs when a controller uses
    # the trait and the routed method has no app-defined body.
    private def framework_reset_trait_action(controller_path : String, method_name : String,
                                             routes_file_path : String) : ControllerActionBody?
      return unless method_name == "reset"
      source = controller_source(controller_path)
      content = php_code(source.offsets.content)
      declaration = content.match(CLASS_DECL_RE) || return
      header = content[0...declaration.begin(0)]
      imports = parse_use_imports(header)
      namespace = header.match(NAMESPACE_DECL_RE).try(&.[1])
      body = content[declaration.end(0)..]
      uses_reset_trait = body.scan(TRAIT_USE_RE).any? do |usage|
        usage[1].split(',').any? do |reference|
          qualified = qualify_class(reference.strip, imports, namespace).lstrip('\\')
          qualified == "Illuminate\\Foundation\\Auth\\ResetsPasswords"
        end
      end
      return unless uses_reset_trait

      line = source.offsets.line(source.offsets.char(declaration.begin(0)))
      params = %w[token email password password_confirmation].map { |name| Param.new(name, "", "form") }
      handler = Handler.new("#{File.basename(controller_path, ".php")}@#{method_name}", controller_path, line)
      {"", controller_path, line, params, handler, constructor_middleware(controller_path, method_name, routes_file_path), [] of String}
    end

    # Map a (possibly short or aliased) class reference to a controller file
    # path. The route file's `use` imports resolve the leading segment —
    # both `use App\...\FooController;` (short name) and
    # `use BookStack\Settings as SettingControllers;` (namespace alias) — and
    # Laravel's PSR-4 root namespace maps to `app/`. The root namespace is not
    # always `App\`: BookStack uses `BookStack\ => app/`, so the first segment
    # is dropped generically rather than matched against a literal `App`.
    private def resolve_controller_path(class_ref : String,
                                        routes_file_path : String,
                                        imports : Hash(String, String)) : String?
      segments = class_ref.lstrip('\\').split('\\').reject(&.empty?)
      return if segments.empty?

      # A leading `\` is fully qualified: no import applies.
      if !class_ref.starts_with?('\\') && (mapped = imports[segments[0]]?)
        segments = mapped.lstrip('\\').split('\\').reject(&.empty?) + segments[1..]
      end
      # A bare `UsersController` (RouteServiceProvider's `$namespace` is
      # applied at runtime) is looked up in `app/Http/Controllers` below.
      root = laravel_project_root(routes_file_path)
      return unless root
      # The runtime namespace may be a subnamespace (`Admin`) or live outside
      # `app/` (psr-4 `Api\\` => `src/Api/`): a bare name that more than one
      # file of the project answers to is not decided.
      return if segments.size == 1 && get_files_by_basename("#{segments[0]}.php").size > 1

      # A module or package class (`Modules\Shop\...`, `Acme\Billing\...`)
      # lives where a PSR-4 map puts it, outside `app/`: the nearest
      # `composer.json`, then the scan base's.
      if segments.size >= 2
        fqcn = segments.join('\\')
        {composer_project_root(routes_file_path), php_base_path_for(routes_file_path)}.each do |psr4_root|
          next if psr4_root.empty?
          path = app_class_path(fqcn, psr4_root)
          return path if path && File.exists?(path)
        end
      end

      candidates = [] of String
      candidates << File.join(root, "app", "#{segments[1..].join("/")}.php") if segments.size >= 2
      candidates << File.join(root, "app", "Http", "Controllers", "#{segments.join("/")}.php")
      candidates << File.join(root, "app", "Http", "Controllers", "#{segments.last}.php") if segments.size == 1
      candidates.find { |candidate| File.exists?(candidate) } || candidates.first?
    end

    private def laravel_project_root(routes_file_path : String) : String?
      idx = [routes_file_path.rindex("/routes/"), routes_file_path.rindex("/Routes/")].compact.max?
      return unless idx
      routes_file_path[0...idx]
    end

    private def extract_inline_closure_body(offsets : Noir::CharOffsets, pos : Int32, base_line : Int32, lexer : Noir::PhpLexer) : Tuple(String?, Int32, Int32?)
      size = offsets.content.size
      return {nil, pos, nil} unless pos < size

      scan_pos = pos
      while offsets.ascii_whitespace?(scan_pos)
        scan_pos += 1
      end
      return {nil, pos, nil} unless scan_pos < size

      closure_regex = /\G(?:static\s+)?function\s*\([^)]*\)\s*(?:use\s*\([^)]*\)\s*)?(?::\s*[^{=]+)?\{/i
      match = offsets.match(closure_regex, scan_pos)
      return extract_arrow_closure_body(offsets, scan_pos, pos, base_line, lexer) unless match

      brace_pos = offsets.end(match) - 1
      body_end = lexer.matching_delimiter(brace_pos)
      return {nil, pos, nil} unless body_end

      body_start_line = base_line + offsets.line(brace_pos) - 1
      {offsets.slice(brace_pos + 1, body_end), body_end + 1, body_start_line}
    end

    private def extract_arrow_closure_body(offsets : Noir::CharOffsets,
                                           scan_pos : Int32,
                                           fallback_pos : Int32,
                                           base_line : Int32,
                                           lexer : Noir::PhpLexer) : Tuple(String?, Int32, Int32?)
      arrow_regex = /\G(?:static\s+)?fn\s*\([^)]*\)\s*(?::\s*[^=]+)?=>/i
      match = offsets.match(arrow_regex, scan_pos)
      return {nil, fallback_pos, nil} unless match

      body_start = offsets.end(match)
      body_end = lexer.expression_end(body_start)
      return {nil, fallback_pos, nil} unless body_end > body_start

      body_start_line = base_line + offsets.line(body_start) - 1
      {offsets.slice(body_start, body_end), body_end, body_start_line}
    end

    # True when `pos` falls inside any skip range (PHP comment, string
    # literal or heredoc/nowdoc body — see `PhpLexer#skip_ranges`). Cheap on
    # the ~few-hundred-range count seen in real Laravel routes files.
    private def inside_php_skip_range?(pos : Int32, ranges : Array(Range(Int32, Int32))) : Bool
      # The lexer records its ranges in one left-to-right pass, so they are
      # sorted and disjoint: the only candidate is the first ending at/after `pos`.
      range = ranges.bsearch { |r| r.end >= pos }
      !range.nil? && range.covers?(pos)
    end

    # `Route::controller(X::class)` in a group's chain, or the
    # `'controller' => X::class` group attribute.
    GROUP_CONTROLLER_RE = /(?:(?:->|::)controller\s*\(\s*|['"]controller['"]\s*=>\s*)([A-Za-z_\\][\w\\]*)::class/i
    # `Route::namespace('X')` in a group's chain, or the `'namespace' => 'X'` attribute.
    GROUP_NAMESPACE_RE = /(?:(?:->|::)namespace\s*\(\s*|['"]namespace['"]\s*=>\s*)['"]([\w\\]+)['"]/i

    private def extract_route_groups(content : String, parser : Noir::PhpBlockParser, imports : Hash(String, String), arrays : Hash(String, LiteralArray), values : ValueScope, scopes : Array(Range(Int32, Int32))) : Array(RouteGroup)
      groups = [] of RouteGroup
      lexer = parser.lexer
      each_group_call(parser) do |group_start, open, close|
        # The group's routes: the closure (or arrow function) it is handed.
        holder = parser.path(open).last? || parser.root
        # The last one: an arrow function in a leading options array is not it.
        closure = holder.children.reverse_each.find { |node| (node.kind.closure? || node.kind.arrow_fn?) && open < node.start && node.start < close }
        next open + 1 unless closure && (closure.braced? || closure.kind.arrow_fn?)
        body_start, body_end = closure.body.begin, closure.body.end
        prelude = lexer.source(group_start...body_start)
        controller = prelude.match(GROUP_CONTROLLER_RE).try(&.[1])
        namespace = prelude.match(GROUP_NAMESPACE_RE).try(&.[1])
        uses = closure.uses.try { |list| lexer.source(list).scan(/\$(\w+)/).map(&.[1]) } || [] of String
        body = lexer.source(closure.body)
        groups << RouteGroup.new(extract_group_prefix(prelude, values.copy_with(at: group_start)), body, body_start, body_end, controller, namespace,
          middleware_names(expand_middleware_vars(prelude, scoped_arrays(arrays, scopes, group_start), group_start), imports), uses,
          closure_captures(body, values.copy_with(at: body_start)), chain_where_constraints(prelude))
        body_end + 1
      end
      groups
    end

    # Every `Route::a(...)->b(...)->group(...)` call in code: yields the
    # chain's start and the `group(`'s parentheses, and resumes the scan
    # where the block says. The chain is walked call by call over matched
    # delimiters, so a `;` or a parenthesis inside an argument
    # (`->name('a;b.')`, `prefix(config('x', env('Y')))`) cannot cut it.
    # Reads the masked characters directly: a char-offset regex match per
    # `Route::` would cost O(file) each on multi-byte content.
    private def each_group_call(parser : Noir::PhpBlockParser, & : Int32, Int32, Int32 -> Int32) : Nil
      masked = parser.lexer.masked
      pos = 0
      while start = facade_call_at(masked, pos)
        pos = start + 7
        p = pos
        loop do
          while p < masked.size && masked[p].whitespace?
            p += 1
          end
          name_end = p
          while name_end < masked.size && (masked[name_end].alphanumeric? || masked[name_end] == '_')
            name_end += 1
          end
          break if name_end == p
          open = name_end
          while open < masked.size && masked[open].whitespace?
            open += 1
          end
          break unless masked[open]? == '(' && (close = parser.close_of(open))
          if masked[p...name_end].join.compare("group", case_insensitive: true) == 0
            pos = Math.max(pos, yield(start, open, close))
            break
          end
          p = close + 1
          while p < masked.size && masked[p].whitespace?
            p += 1
          end
          break unless masked[p]? == '-' && masked[p + 1]? == '>'
          p += 2
        end
      end
    end

    # Index of the next `Route::` (any case, not part of a longer name) at or
    # after `pos` in the masked text, or nil.
    private def facade_call_at(masked : Array(Char), pos : Int32) : Int32?
      while pos + 7 <= masked.size
        if masked[pos].downcase == 'r' && masked[pos + 5] == ':' && masked[pos + 6] == ':' &&
           masked[pos + 1].downcase == 'o' && masked[pos + 2].downcase == 'u' && masked[pos + 3].downcase == 't' && masked[pos + 4].downcase == 'e' &&
           (pos == 0 || !(masked[pos - 1].alphanumeric? || masked[pos - 1] == '_'))
          return pos
        end
        pos += 1
      end
      nil
    end

    # `config('portfolio.path')` / `config('x.y', 'default')`.
    CONFIG_CALL_RE = /\bconfig\s*\(\s*['"]([\w-]+(?:\.[\w-]+)+)['"]\s*(?:,\s*(['"])([^'"]*)\2\s*)?\)/
    # A config value the scan can read: a literal, or `env('X', 'literal')`
    # (what the app serves when the variable is unset).
    # `explode(',', env('X', 'api'))` (a one-name list's default) reads as that name.
    # A default containing commas stays unresolved because middleware names such as `throttle:60,1`
    # can contain them.
    CONFIG_VALUE_RE = /\G\s*(?:(['"])([^'"\\$]*)\1|env\s*\(\s*['"][\w.-]+['"]\s*,\s*(['"])([^'"\\$]*)\3\s*\)|explode\s*\(\s*['"],['"]\s*,\s*env\s*\(\s*['"][\w.-]+['"]\s*,\s*(['"])([^'"\\$,]*)\5\s*\)\s*\))\s*[,\]]/

    # `text` with each `config('file.key')` call replaced by the string the
    # app's `config/file.php` gives it by default, where that is a literal.
    # A value the file computes stays a call, so it is not read as a prefix.
    private def resolve_config_calls(text : String, path : String) : String
      text.gsub(CONFIG_CALL_RE) do |whole, m|
        config_default(path, m[1], m[3]?).try { |value| "'#{value}'" } || whole
      end
    end

    # The default of `config(key)`: the literal at that key of the
    # `config/<file>.php` array (nil when the file computes it), or
    # `fallback` when the file does not define the key.
    private def config_default(path : String, key : String, fallback : String?) : String?
      return unless root = composer_project_root(path).presence || laravel_project_root(path)
      file, *keys = key.split('.')
      config = File.join(root, "config", "#{file}.php")
      return fallback unless File.exists?(config)
      content = php_code(read_file_content(config))
      # The file's own `return [`, not one inside a closure or block it defines.
      parser = Noir::PhpBlockParser.new(content)
      ret = nil
      content.scan(/\breturn\s*\[/) do |m|
        ret = m if parser.lexer.in_code?(m.begin(0)) && parser.path(m.begin(0)).empty?
      end
      return unless ret
      open = ret.end(0) - 1
      keys[0...-1].each do |name|
        found = keyed_array_value(parser, open, name) || return
        open = found[0]
      end
      parser.array_entries(open).try &.each do |entry|
        next unless (k = entry.key) && php_string_key(parser, k) == keys.last
        return content.match(CONFIG_VALUE_RE, entry.value.begin).try { |v| v[2]? || v[4]? || v[6]? }
      end
      fallback
    end

    private def inside_laravel_group_body?(pos : Int32, groups : Array(RouteGroup)) : Bool
      groups.any? { |group| pos >= group.body_start && pos < group.body_end }
    end

    # A fluent-chain match that opens at a group call and runs into its body
    # (`Route::group([...], function () { Route::prefix(X)->get(...)`): the
    # route it ends on belongs to the body, which the group pass scans.
    private def enters_laravel_group_body?(start : Int32, stop : Int32, groups : Array(RouteGroup)) : Bool
      groups.any? { |group| start < group.body_start && group.body_start < stop }
    end

    private def create_resource_endpoints(templates : Array(ResourceEndpointTemplate),
                                          file_path : String,
                                          line : Int32,
                                          actions : Array(String),
                                          statement : String,
                                          include_callee : Bool,
                                          imports : Hash(String, String),
                                          controller_cache : Hash(String, ControllerActionMap?),
                                          middleware : Array(String),
                                          arrays : Hash(String, LiteralArray),
                                          at : Int32,
                                          namespace : String?,
                                          constraints : Hash(String, String) = NO_CONSTRAINTS) : Array(Endpoint)
      endpoints = [] of Endpoint
      details = Details.new(PathInfo.new(file_path, line))

      templates.each do |route_info|
        action = route_info.action
        path = strip_binding_fields(route_info.path)
        method = route_info.method
        next unless actions.includes?(action)

        resolved = resource_action_body(statement, action, file_path, imports, controller_cache, namespace)
        params = extract_brace_path_params(path)
        params.concat(params_for_method(resolved[3], method, resolved[6])) if resolved
        params.concat(route_middleware_request_params(file_path, middleware + middleware_names(statement, imports)))
        # The enclosing groups' constraints reach resource routes too.
        endpoint = Endpoint.new(constrain_placeholders(path, constraints), method, dedup_params(params), details)
        endpoint.handler = resolved[4] if resolved
        tag_route_guard(endpoint, file_path, middleware, statement, imports, arrays, at, resolved.try { |hit| handler_user_check(hit[0]) }, resolved.try(&.[5]) || NO_CTOR_NAMES)
        if include_callee && resolved
          attach_php_callees(endpoint, Noir::PhpCalleeExtractor.callees_for_body(resolved[0], resolved[1], resolved[2]))
        end
        endpoints << endpoint
      end

      endpoints
    end

    RESOURCE_ACTIONS     = ["index", "create", "store", "show", "edit", "update", "destroy"]
    API_RESOURCE_ACTIONS = ["index", "store", "show", "update", "destroy"]

    private def singleton_kind?(kind : String) : Bool
      kind.ends_with?("ingleton")
    end

    # Actions a call registers before `only`/`except`. A singleton has no
    # index; `->creatable()` adds create/store/destroy (no create form for
    # the API variant) and `->destroyable()` adds destroy.
    private def default_resource_actions(kind : String, statement : String) : Array(String)
      api = kind.starts_with?("api")
      return api ? API_RESOURCE_ACTIONS : RESOURCE_ACTIONS unless singleton_kind?(kind)

      actions = api ? ["show", "update"] : ["show", "edit", "update"]
      if statement.matches?(/->\s*creatable\s*\(/)
        actions.concat(api ? ["store", "destroy"] : ["create", "store", "destroy"])
      elsif statement.matches?(/->\s*destroyable\s*\(/)
        actions << "destroy"
      end
      actions
    end

    SHALLOW_RE = /->\s*shallow\s*\(/

    # A singleton acts on the resource path itself; it has no `{id}` member.
    # A `->shallow()` nested resource (`photos.comments`) keeps its member
    # routes off the parent: `/comments/{comment}`, not
    # `/photos/{photo}/comments/{comment}`.
    private def resource_route_templates(prefix : String, resource : String, parameter_overrides : Hash(String, String), kind : String, shallow : Bool) : Array(ResourceEndpointTemplate)
      collection_path = resource_collection_path(prefix, resource, parameter_overrides)
      member_path = if singleton_kind?(kind)
                      collection_path
                    else
                      last = resource_segments(resource).last
                      member_base = collection_path
                      if shallow && (dot = resource.rindex('.'))
                        parent = resource[0...dot]
                        slash = parent.rindex('/')
                        member_base = resource_collection_path(prefix, slash ? "#{parent[0..slash]}#{last}" : last, parameter_overrides)
                      end
                      "#{member_base}/{#{resource_param_name_for_segment(last, parameter_overrides)}}"
                    end
      [
        ResourceEndpointTemplate.new("index", collection_path, "GET"),
        ResourceEndpointTemplate.new("create", "#{collection_path}/create", "GET"),
        ResourceEndpointTemplate.new("store", collection_path, "POST"),
        ResourceEndpointTemplate.new("show", member_path, "GET"),
        ResourceEndpointTemplate.new("edit", "#{member_path}/edit", "GET"),
        ResourceEndpointTemplate.new("update", member_path, "PUT"),
        ResourceEndpointTemplate.new("update", member_path, "PATCH"),
        ResourceEndpointTemplate.new("destroy", member_path, "DELETE"),
      ]
    end

    RESOURCES_ENTRY_RE = /['"]([^'"]+)['"]\s*=>\s*(\\?[A-Za-z_][\w\\]*::class|['"][^'"]*['"])/

    # `{name, statement, line}` for each resource a call registers. The
    # plural forms take a `['photos' => PhotoController::class, ...]` array;
    # each entry gets a one-resource statement so callee lookup finds its
    # controller.
    private def resource_entries(kind : String, call : ResourceRouteCall, lexer : Noir::PhpLexer, call_line : Int32) : Array(Tuple(String, String, Int32))
      return [{call.resource, call.statement, call_line}] unless kind.ends_with?("esources")

      entries = [] of Tuple(String, String, Int32)
      head = call.statement.match(RESOURCE_CALL_RES[kind])
      return entries unless head
      open = call.start_pos + head.end(0) - 1
      close = lexer.matching_delimiter(open)
      return entries unless close

      # Lines counted incrementally over the lexer's char array: per-entry
      # `newline_count_before` would rescan from the file start each time.
      line = call_line
      last = call.start_pos
      call.statement[head.end(0)...(close - call.start_pos)].scan(RESOURCES_ENTRY_RE) do |m|
        pos = open + 1 + m.begin(0)
        (last...pos).each { |i| line += 1 if lexer.masked[i] == '\n' }
        last = pos
        entries << {m[1], "Route::#{call.chain}resource('#{m[1]}', #{m[2]})", line}
      end
      entries
    end

    private def resource_collection_path(prefix : String, resource : String, parameter_overrides : Hash(String, String)) : String
      expanded = [] of String

      resource.split('/').reject(&.empty?).each do |part|
        nested = part.split('.').reject(&.empty?)
        next if nested.empty?

        nested.each_with_index do |segment, index|
          expanded << segment
          expanded << "{#{resource_param_name_for_segment(segment, parameter_overrides)}}" if index < nested.size - 1
        end
      end

      build_full_path(prefix, expanded.join("/"))
    end

    # The resolved body of resource `action` on the statement's controller.
    private def resource_action_body(statement : String?,
                                     action : String,
                                     routes_file_path : String,
                                     imports : Hash(String, String),
                                     controller_cache : Hash(String, ControllerActionMap?),
                                     namespace : String?) : ControllerActionBody?
      return unless statement
      class_ref = extract_resource_controller(statement, namespace)
      return unless class_ref

      action_map = if controller_cache.has_key?(class_ref)
                     controller_cache[class_ref]
                   else
                     resolved_actions = resolve_controller_action_bodies(class_ref, routes_file_path, imports)
                     controller_cache[class_ref] = resolved_actions
                     resolved_actions
                   end
      action_map.try(&.[action]?)
    end

    # `Route::resource('photos', 'PhotoController')`: the quoted controller
    # second argument, a string action like `'PhotoController@index'`.
    RESOURCE_STRING_CONTROLLER_RE = /\A\w+::\w+\s*\(\s*['"][^'"]*['"]\s*,\s*['"]([A-Za-z_\\][\w\\]*)['"]/

    private def extract_resource_controller(statement : String, namespace : String?) : String?
      # The controller is the call's own argument, not a class in its prelude.
      statement = statement.sub(RESOURCE_PRELUDE_RE, "Route::") if statement.includes?("->")
      if match = statement.match(/,\s*([A-Za-z_\\][\w\\]*)::class\b/)
        return match[1]
      end

      # Laravel qualifies it with the group namespace, as it does `'X@y'`.
      statement.match(RESOURCE_STRING_CONTROLLER_RE).try { |m| namespaced_action(namespace, m[1]) }
    end

    private def resolve_controller_action_bodies(class_ref : String,
                                                 routes_file_path : String,
                                                 imports : Hash(String, String)) : ControllerActionMap?
      controller_path = resolve_controller_path(class_ref, routes_file_path, imports)
      return unless controller_path && File.exists?(controller_path)

      actions = ControllerActionMap.new
      RESOURCE_ACTIONS.each do |method_name|
        next unless found = find_action(controller_path, method_name, routes_file_path)
        next unless action = controller_action(found[0], found[1], found[2], routes_file_path, constructor_middleware(controller_path, method_name, routes_file_path))
        actions[method_name] = action
      end

      actions
    rescue e
      logger.debug "Error resolving Laravel resource handler #{class_ref}: #{e}"
      nil
    end

    # A fluent prelude (`Route::middleware('auth')->prefix('v1')->resource(...)`),
    # one call per iteration with its arguments balanced two levels deep, so it
    # cannot run on into a group closure's body. Capture 1 of every pattern
    # below is the prelude, capture 2 the resource name.
    RESOURCE_CHAIN = %q(((?:\w+\s*\((?:[^()'"]++|'[^']*'|"[^"]*"|\((?:[^()'"]++|'[^']*'|"[^"]*")*+\))*+\)\s*->\s*)*))

    # Hoisted patterns for `extract_resource_route_calls` /
    # `extract_resource_action_filter` — both call sites pass literal
    # names ("resource"/"apiResource", "only"/"except"), and the previous
    # `Regex.new` interpolation recompiled the pattern on every call
    # (per file, and per resource statement respectively).
    RESOURCE_CALL_RES = {
      "resource"    => /Route::#{RESOURCE_CHAIN}resource\s*\(\s*['"]([^'"]+)['"]/im,
      "apiResource" => /Route::#{RESOURCE_CHAIN}apiResource\s*\(\s*['"]([^'"]+)['"]/im,
      # The plural forms end on the array's opening delimiter, which
      # `resource_entries` walks from.
      "resources"    => /Route::#{RESOURCE_CHAIN}(resources)\s*\(\s*(?:\[|array\s*\()/i,
      "apiResources" => /Route::#{RESOURCE_CHAIN}(apiResources)\s*\(\s*(?:\[|array\s*\()/i,
      "singleton"    => /Route::#{RESOURCE_CHAIN}singleton\s*\(\s*['"]([^'"]+)['"]/i,
      "apiSingleton" => /Route::#{RESOURCE_CHAIN}apiSingleton\s*\(\s*['"]([^'"]+)['"]/i,
    }
    ACTION_FILTER_RES = {
      "only"   => Regex.new("->\\s*only\\s*\\((.*?)\\)", Regex::Options::IGNORE_CASE | Regex::Options::MULTILINE),
      "except" => Regex.new("->\\s*except\\s*\\((.*?)\\)", Regex::Options::IGNORE_CASE | Regex::Options::MULTILINE),
    }
    # The prelude in front of a resource call, for `extract_resource_controller`.
    RESOURCE_PRELUDE_RE = /\ARoute::#{RESOURCE_CHAIN}(?=(?:api)?(?:resources?|singleton)\s*\()/i

    private def extract_resource_route_calls(offsets : Noir::CharOffsets,
                                             method_name : String,
                                             skip_ranges : Array(Range(Int32, Int32)),
                                             lexer : Noir::PhpLexer) : Array(ResourceRouteCall)
      calls = [] of ResourceRouteCall
      regex = RESOURCE_CALL_RES[method_name]
      pos = 0

      while route_match = offsets.match(regex, pos)
        start = offsets.begin(route_match)
        match_end = offsets.end(route_match)
        if inside_php_skip_range?(start, skip_ranges)
          pos = match_end
        else
          statement_end = lexer.statement_end(start)
          statement = offsets.slice(start, statement_end)
          calls << ResourceRouteCall.new(route_match[2], statement, start, route_match[1])
          pos = statement_end > match_end ? statement_end : match_end
        end
      end

      calls
    end

    # `defaults` filtered by a chained `->only([...])`/`->except([...])`, or by
    # the `['only' => [...]]` options argument the plural forms share.
    private def resource_actions_for_statement(statement : String, defaults : Array(String)) : Array(String)
      if only = extract_resource_action_filter(statement, "only")
        return defaults.select { |action| only.includes?(action) }
      end

      if except = extract_resource_action_filter(statement, "except")
        return defaults.reject { |action| except.includes?(action) }
      end

      defaults.select { |action| resource_action_allowed?(statement, action) }
    end

    private def extract_resource_action_filter(statement : String, filter_name : String) : Array(String)?
      match = statement.match(ACTION_FILTER_RES[filter_name])
      return unless match

      actions = [] of String
      match[1].scan(/['"]([^'"]+)['"]/).each do |action_match|
        actions << action_match[1].downcase
      end
      actions.empty? ? nil : actions
    end

    PARAMETERS_RE = /(?:->\s*parameters\s*\(\s*|['"]parameters['"]\s*=>\s*)\[([^\]]+)\]/mi

    private def resource_parameter_overrides_for_statement(statement : String) : Hash(String, String)
      overrides = {} of String => String
      # `->parameters([...])`, or the `['parameters' => [...]]` options argument
      # the plural forms share.
      if match = statement.match(PARAMETERS_RE)
        match[1].scan(/['"]([^'"]+)['"]\s*=>\s*['"]([^'"]+)['"]/).each do |param_match|
          overrides[param_match[1]] = param_match[2]
        end
      end

      overrides
    end

    private def resource_segments(resource : String) : Array(String)
      resource.split(/[\/.]/).reject(&.empty?)
    end

    private def resource_param_name_for_segment(segment : String, parameter_overrides : Hash(String, String) = EMPTY_RESOURCE_PARAMS) : String
      if override = parameter_overrides[segment]?
        return override
      end

      singularize_resource_segment(segment).gsub('-', '_')
    end

    private def extract_methods_from_array(methods_str : String) : Array(String)
      methods = [] of String
      method_matches = methods_str.scan(/['"]([^'"]+)['"]/)
      method_matches.each do |match|
        methods << match[1].upcase
      end
      methods
    end
  end
end
