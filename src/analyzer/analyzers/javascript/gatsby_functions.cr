require "../../engines/javascript_engine"
require "../../engines/serverless_function_support"

module Analyzer::Javascript
  # https://www.gatsbyjs.com/docs/reference/functions/routing/
  class GatsbyFunctions < JavascriptEngine
    include ServerlessFunctionSupport

    analyzer_for "js_gatsby_functions"

    def analyze
      include_callee = callees_needed?
      ordered_scan_files(get_files_by_extensions(Noir::ServerlessLayout::GATSBY_EXTENSIONS)) do |path|
        segments = Noir::ServerlessLayout.gatsby_route(path, base_relative_path(path)) || next
        content = Noir::JSRouteExtractor.strip_js_comments(read_file_content(path))
        handler = Noir::JSServerlessFunctionExtractor.default_handler(content, path, include_callee) || next
        url = file_route_url(["api"] + segments)
        catch_all_methods(handler).map do |verb|
          serverless_endpoint(url, verb, path, handler, :request, include_callee)
        end
      end.each { |endpoints| @result.concat(endpoints) }
      @result
    end
  end
end
