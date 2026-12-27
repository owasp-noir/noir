require "../../engines/javascript_engine"
require "../../engines/serverless_function_support"
require "../../../miniparsers/middy_http_router"

module Analyzer::Javascript
  class MiddyHttpRouter < JavascriptEngine
    include ServerlessFunctionSupport
    analyzer_for "js_middy_http_router"

    def analyze
      include_callee = callees_needed?
      ordered_scan_files(get_files_by_extensions(DEFAULT_EXTENSIONS)) do |path|
        source = read_file_content(path)
        next unless source.includes?(Noir::MiddyHttpRouter::PACKAGE)
        next if Noir::JSRouteExtractor.test_stub_only?(path, source)
        Noir::MiddyHttpRouter.extract(source, path, include_callee).map do |route|
          endpoint = serverless_endpoint(route.path, route.method, path, route.handler, :lambda, include_callee)
          endpoint.details = Details.new(PathInfo.new(path, route.line)) unless route.handler
          route.path.scan(/\/\{([^\/{}+]+)\+\}\z/) do |match|
            endpoint.push_param(Param.new(match[1], "", "path"))
          end
          endpoint
        end
      end.each { |endpoints| @result.concat(endpoints) }
      @result
    end
  end
end
