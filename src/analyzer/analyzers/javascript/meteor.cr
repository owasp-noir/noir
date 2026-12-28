require "../../engines/javascript_engine"
require "../../engines/serverless_function_support"
require "../../../miniparsers/meteor"

module Analyzer::Javascript
  class Meteor < JavascriptEngine
    include ServerlessFunctionSupport
    analyzer_for "js_meteor"

    def analyze
      include_callee = callees_needed?
      ordered_scan_files(get_files_by_extensions(DEFAULT_EXTENSIONS)) do |path|
        next if js_test_file?(path) || base_relative_path(path).includes?("/client/")
        source = read_file_content(path)
        next unless source.includes?("Meteor") || source.includes?("WebApp")
        Noir::Meteor.new(source).extract(path, include_callee).map do |route|
          if route.verb == "SEND"
            # DDP methods and publications occupy separate namespaces.
            params = route.arguments.map { |name| Param.new(name, "", "json") }
            details = Details.new(PathInfo.new(path, route.handler.line))
            endpoint = Endpoint.new(route.path, "SEND", params, details)
            endpoint.protocol = "ws"
            attach_js_callees(endpoint, route.handler.callees) if include_callee
            endpoint
          else
            serverless_endpoint(route.path, route.verb, path, route.handler, :request, include_callee)
          end
        end
      end.each { |endpoints| @result.concat(endpoints) }
      @result
    end
  end
end
