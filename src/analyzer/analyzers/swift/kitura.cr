require "../../engines/swift_engine"
require "../../../miniparsers/swift_callee_extractor"

module Analyzer::Swift
  class Kitura < SwiftEngine
    analyzer_for "swift_kitura"

    ROUTER_PARAM_PATTERN = /\b([A-Za-z_]\w*)\s*:\s*(?:Kitura\.)?Router\b(?!\s*\.)/

    PARAMETER_RULES = {
      {0, "body", '\0'}                      => "body",
      {0, "read", '('}                       => "body",
      {0, "headers.first", '('}              => "header",
      {0, "queryParametersMultiValues", '['} => "query",
      {0, "queryParameters", '['}            => "query",
      {0, "headers", '['}                    => "header",
      {0, "cookies", '['}                    => "cookie",
      {0, "parameters", '['}                 => "path",
    }

    protected def swift_request_rules : Noir::SwiftRequestExtractor::Rules
      PARAMETER_RULES
    end

    protected def swift_root_router?(call : SwiftCall) : Bool
      call.name == "Router" && call.receiver.in?("", "Kitura")
    end

    def analyze_file(path : String) : Array(Endpoint)
      swift_routes(path, ROUTER_PARAM_PATTERN, [] of String)
    end

    private def swift_methods(call : SwiftCall) : Array(String)
      case call.name
      when "all"                                                                          then ANY_ROUTE_HTTP_METHODS
      when "get", "post", "put", "delete", "patch", "head", "options", "trace", "connect" then [call.name.upcase]
      else                                                                                     [] of String
      end
    end

    def parse_route_path(route_args : String) : String?
      parse_route_path(Noir::SwiftSourceIndex.arguments(route_args))
    end

    private def parse_route_path(args : Array(SwiftArgument)) : String?
      first = args.first?
      return "/" unless first && first.label.nil?
      if path = first.literal
        return path.starts_with?("/") ? path : "/#{path}"
      end

      nil
    end
  end
end
