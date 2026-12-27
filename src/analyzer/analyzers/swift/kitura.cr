require "../../engines/swift_engine"
require "../../../miniparsers/swift_callee_extractor"

module Analyzer::Swift
  class Kitura < SwiftEngine
    analyzer_for "swift_kitura"

    ROUTER_PARAM_PATTERN = /\b([A-Za-z_]\w*)\s*:\s*(?:Kitura\.)?Router\b/

    PARAMETER_RULES = {
      {0, "body", '\0'}           => "json",
      {0, "read", '('}            => "json",
      {0, "headers.first", '('}   => "header",
      {0, "queryParameters", '['} => "query",
      {0, "headers", '['}         => "header",
      {0, "cookies", '['}         => "cookie",
      {0, "parameters", '['}      => "path",
    }

    protected def swift_request_rules : Noir::SwiftRequestExtractor::Rules
      PARAMETER_RULES
    end

    def analyze_file(path : String) : Array(Endpoint)
      swift_routes(path, ROUTER_PARAM_PATTERN, [] of String)
    end

    private def swift_methods(call : SwiftCall) : Tuple(Array(String), String)
      methods = case call.name
                when "all"                                                                          then ANY_ROUTE_HTTP_METHODS
                when "get", "post", "put", "delete", "patch", "head", "options", "trace", "connect" then [call.name.upcase]
                else                                                                                     [] of String
                end
      {methods, call.arguments}
    end

    def parse_route_path(route_args : String) : String?
      first = Noir::SwiftSourceIndex.arguments(route_args).first?
      return "/" unless first && first.label.nil?
      if path = first.literal
        return path.starts_with?("/") ? path : "/#{path}"
      end

      nil
    end
  end
end
