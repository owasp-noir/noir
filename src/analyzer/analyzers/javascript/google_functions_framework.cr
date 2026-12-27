require "../../engines/javascript_engine"
require "../../engines/serverless_function_support"
require "../../../miniparsers/google_functions_framework"

module Analyzer::Javascript
  class GoogleFunctionsFramework < JavascriptEngine
    include ServerlessFunctionSupport
    analyzer_for "js_google_functions_framework"

    # The deployed URL is external to this module. As with Firebase
    # onRequest, represent the HTTP target by its public function name.
    def analyze
      include_callee = callees_needed?
      ordered_scan_files(get_files_by_extensions(DEFAULT_EXTENSIONS)) do |path|
        source = read_file_content(path)
        next unless source.includes?(Noir::GoogleFunctionsFramework::PACKAGE)
        next if Noir::JSRouteExtractor.test_stub_only?(path, source)
        Noir::GoogleFunctionsFramework.extract(source, path, include_callee).map do |target|
          endpoint = serverless_endpoint("/#{target.name}", ANY_METHOD, path, target.handler, :request, include_callee)
          endpoint.details = Details.new(PathInfo.new(path, target.line)) unless target.handler
          endpoint
        end
      end.each { |endpoints| @result.concat(endpoints) }
      @result
    end
  end
end
