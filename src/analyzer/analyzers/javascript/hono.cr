require "../../engines/javascript_engine"
require "../../../miniparsers/js_callee_extractor"
require "../../../miniparsers/js_route_extractor"
require "../../../miniparsers/ts_contract_extractor"
require "./express/router_mount_scanner"

module Analyzer::Javascript
  class Hono < JavascriptEngine
    analyzer_for "js_hono"

    def analyze
      scan_for_router_mounts
      # HonoX mounts a route module's `new Hono()` app at the module's file
      # path (js_honox); read here, its routes would lose that prefix.
      honox = js_package_owners(["\"honox\""])

      # Per-file results merged below in input order, not appended to a
      # shared array from the workers: worker completion order varies run
      # to run (see `Analyzer#ordered_scan_files`), and the static-dir
      # merge is first-wins.
      per_file = ordered_scan_files(get_files_by_extensions(DEFAULT_EXTENSIONS)) do |path|
        next if base_relative_path(path).includes?("/app/routes/") && owned_by_js_package?(path, honox)
        result = [] of Endpoint
        static_dirs = [] of Hash(String, String)
        source = read_file_content(path)
        route_candidate = Noir::JSRouteExtractor.route_call_candidate?(source, on_routes: true)
        contract_candidate = Noir::TSContractExtractor.hono_candidate?(source)
        next {result, static_dirs, nil} unless route_candidate || contract_candidate

        content = Noir::JSRouteExtractor.strip_js_comments(source)
        next if Noir::JSRouteExtractor.other_shared_extractor_framework?(content, :hono)
        include_callee = callees_needed?
        route_candidate = Noir::JSRouteExtractor.route_call_candidate?(content, on_routes: true)
        callees_by_route = if include_callee && route_candidate
                             Noir::JSCalleeExtractor.callees_for_routes(content, path)
                           else
                             {} of String => Array(Noir::JSCalleeExtractor::Entry)
                           end
        parser_endpoints = Noir::JSRouteExtractor.extract_routes(path, content, @is_debug,
          include_callees: include_callee, comments_stripped: true,
          route_callees: callees_by_route, on_routes: true)
        parser_endpoints.each do |endpoint|
          Noir::URLPath.add_params(endpoint, endpoint.url, Noir::URLPath::COLON_WORD)
          result << endpoint
        end

        contracts = if Noir::TSContractExtractor.hono_candidate?(content) &&
                       !Noir::JSRouteExtractor.test_stub_only?(path, content) &&
                       !Noir::JSRouteExtractor.minified_content?(content)
                      Noir::TSContractExtractor.hono_file(source, path, descriptors: content.includes?("@hono/zod-openapi"))
                    end
        collect_static_paths(path, content, static_dirs, :hono)
        {result, static_dirs, contracts}
      rescue e
        logger.debug "Parser failed for #{path}: #{e.message}"
        {result || [] of Endpoint, static_dirs || [] of Hash(String, String), nil}
      end

      result = per_file.flat_map(&.[0])
      static_dirs = per_file.flat_map(&.[1]).uniq! { |dir| {dir["static_path"], dir["file_path"]} }

      result.concat(openapi_endpoints(per_file.compact_map(&.[2])))
      process_js_static_dirs(static_dirs, result)

      result
    end

    private def openapi_endpoints(files : Array(Noir::TSContractExtractor::HonoFile)) : Array(Endpoint)
      files.each do |file|
        file.file_prefixes = CodeLocator.instance.all(ExpressConstants.file_key(Noir::PathScope.expand(file.path)))
      end
      registrations = Noir::TSContractExtractor.hono_endpoints(files) do |path, specifier|
        Noir::ImportGraph.resolve_relative_import(path, specifier, boundary: configured_base_for(path))
      end
      registrations.map do |registration|
        route = registration.route
        url = Noir::URLPath.join(registration.prefix, route.path)
        location = PathInfo.new(registration.file, registration.line)
        location.route_middleware = registration.middleware.try { |source| [RouteMiddleware.new(source, registration.file)] }
        endpoint = Endpoint.new(url, route.method, Details.new(location))
        endpoint.resolution = {"registration" => Endpoint::RESOLUTION_UNRESOLVED} if registration.unresolved
        Noir::URLPath.add_params(endpoint, url, Noir::URLPath::BRACE_WORD)
        route.params.each { |name, type| endpoint.push_param(Param.new(name, "", type)) }
        Noir::JSMountPrefix.finish(endpoint)
      end
    end

    private def scan_for_router_mounts
      scanner = RouterMountScanner.new(all_files, @base_paths, base_path, logger, :hono)
      scanner.scan
    end
  end
end
