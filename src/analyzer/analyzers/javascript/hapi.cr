require "../../engines/javascript_engine"
require "../../../miniparsers/hapi_extractor_ts"
require "../../../miniparsers/js_route_extractor"
require "../../../miniparsers/js_handler_resolver"
require "../../../utils/url_path"
require "./express/router_mount_scanner"

module Analyzer::Javascript
  class Hapi < JavascriptEngine
    analyzer_for "js_hapi"

    JS_EXTENSIONS = [".js", ".mjs", ".cjs", ".ts"]
    # Precompiled once — a single PCRE2-JIT scan replaces five naive
    # String#includes? substring scans over the whole file content.
    # Regex.union auto-escapes each literal (including the parens in
    # "require('hapi')"), so it is provably equivalent to the
    # OR-of-includes? it replaces.
    HAPI_MARKERS_RE         = Regex.union("@hapi/hapi", "require('hapi')", "require(\"hapi\")", "from 'hapi'", "from \"hapi\"")
    HAUTE_COUTURE_IMPORT_RE = /['"](?:@hapipal\/)?haute-couture['"]/

    def analyze
      # A plugin module (`exports.plugin = { register(server) { server.route(…) } }`)
      # never imports hapi, so inside a project whose package.json depends on
      # hapi every file is in scope; elsewhere the import marker decides.
      project_roots = discover_js_project_roots(["@hapi/hapi", "\"hapi\""], [] of String)
      # `server.register(require('./x'), { routes: { prefix } })` prefixes,
      # keyed per plugin file in `CodeLocator`.
      fastify = js_package_owners(["fastify\""])
      hapi_file = ->(path : String) { hapi_registrations?(path, project_roots, fastify) }
      RouterMountScanner.new(all_files, @base_paths, base_path, logger, :hapi, hapi_file: hapi_file).scan
      include_callee = callees_needed?
      files = get_files_by_extensions(JS_EXTENSIONS)
      # haute-couture registers every module under `routes/` itself, so the
      # module's exported value is the route config. The closest package.json
      # decides; a file with none counts when the scan's code imports it.
      haute_couture = js_package_owners(["haute-couture\""])
      route_files = files.select { |path| base_relative_path(path).includes?("/routes/") }
      unowned_haute_couture = route_files.any? { |path| js_package_dir(path, haute_couture).nil? } &&
                              files.any? { |file| (read_file_content(file).matches?(HAUTE_COUTURE_IMPORT_RE) rescue false) }

      per_file = ordered_scan_files(files) do |path|
        content = read_file_content(path)
        # `server.route(...)` in a lab/mocha suite is driven by `server.inject`,
        # never served. Import-blind: `test_stub_only?` would drop a hapi
        # server that also imports axios.
        next if Noir::JSRouteExtractor.test_file?(path, content)
        route_module = haute_couture_module?(path, haute_couture, unowned_haute_couture)
        in_project = !project_roots.empty? && path_under_project_roots?(path, project_roots)
        next unless in_project || route_module || content.matches?(HAPI_MARKERS_RE)

        mounts = CodeLocator.instance.all(ExpressConstants.file_key(Noir::PathScope.expand(path)))
        mounts = [""] if mounts.empty?
        references = [] of String
        endpoints = Noir::TreeSitterHapiExtractor.extract_routes(content, include_callee, module_exports: route_module, path: path, references: references).flat_map do |route|
          mounts.map { |prefix| build_endpoint(route, prefix, path, include_callee) }
        end
        imported_routes(references, content, path, include_callee).each do |route, target|
          mounts.each { |prefix| endpoints << build_endpoint(route, prefix, target, include_callee) }
        end
        endpoints
      end

      per_file.each { |endpoints| @result.concat(endpoints) }
      @result
    end

    # Whether a `register` without a prefix in `path` is Hapi's. Fastify
    # plugins register the same way, so not where the closest package.json
    # or the file itself names Fastify.
    private def hapi_registrations?(path : String, project_roots : Array(String), fastify : Hash(String, Bool)) : Bool
      return false if js_package_dir(path, fastify).try { |dir| fastify[dir] }
      content = read_file_content(path)
      return false if content.includes?("astify")
      (!project_roots.empty? && path_under_project_roots?(path, project_roots)) || content.matches?(HAPI_MARKERS_RE)
    end

    # `server.route(routes)` with `routes` imported: the route table the
    # imported module exports under that binding, located in that module.
    private def imported_routes(references : Array(String), content : String, path : String, include_callee : Bool) : Array(Tuple(Noir::TreeSitterHapiExtractor::Route, String))
      found = [] of Tuple(Noir::TreeSitterHapiExtractor::Route, String)
      return found if references.empty?
      imports = Noir::JSHandlerResolver.imports_of(content, path)
      references.each do |name|
        specifier, exported = imports[name]? || next
        target = Noir::JSHandlerResolver.resolve_specifier(path, specifier) || next
        Noir::TreeSitterHapiExtractor.extract_exported_routes(read_file_content(target), exported, include_callee, target).each do |route|
          found << {route, target}
        end
      end
      found
    end

    private def haute_couture_module?(path : String, owners : Hash(String, Bool), unowned : Bool) : Bool
      return false unless base_relative_path(path).includes?("/routes/")
      dir = js_package_dir(path, owners)
      dir ? owners[dir] : unowned
    end

    private def build_endpoint(route : Noir::TreeSitterHapiExtractor::Route, prefix : String, path : String, include_callee : Bool) : Endpoint
      params = [] of Param
      route.query_params.each { |name| params << Param.new(name, "", "query") }
      route.header_params.each { |name| params << Param.new(name, "", "header") }
      route.cookie_params.each { |name| params << Param.new(name, "", "cookie") }
      params << Param.new("body", "", "json") if route.has_body?

      # Hapi serves a plugin's `/` route at the bare prefix.
      url = route.path == "/" && !prefix.empty? ? prefix : Noir::URLPath.join(prefix, route.path)
      details = Details.new(PathInfo.new(path, route.line + 1))
      endpoint = Endpoint.new(url, route.verb, params, details)
      attach_route_callees(endpoint, route.callees, path) if include_callee
      Noir::JSMountPrefix.finish(endpoint)
    end

    private def attach_route_callees(endpoint : Endpoint, callees : Array(Noir::JSCalleeExtractor::Entry), path : String)
      callees.each do |name, _callee_path, line|
        endpoint.push_callee(Callee.new(name, path: path, line: line))
      end
    end
  end
end
