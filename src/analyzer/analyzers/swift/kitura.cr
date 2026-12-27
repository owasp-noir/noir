require "../../engines/swift_engine"
require "../../../miniparsers/swift_callee_extractor"

module Analyzer::Swift
  class Kitura < SwiftEngine
    analyzer_for "swift_kitura"

    ROUTER_PARAM_PATTERN = /\b([A-Za-z_]\w*)\s*:\s*Router\b/

    PARAMETER_RULES = {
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

    # Check if a line contains a route definition
    private def extract_params_from_line(line : String,
                                         masked_line : String,
                                         endpoint : Endpoint,
                                         existing_path_params : Set(String))
      # Extract query parameters from request.queryParameters
      if masked_line.includes?("request.queryParameters[")
        line.scan(/request\.queryParameters\[["']([^"']+)["']\]/) do |match|
          next unless swift_call_in_code?(line, masked_line, match, "request.queryParameters")
          query_name = match[1]
          endpoint.push_param(Param.new(query_name, "", "query"))
        end
      end

      # Extract body parameters from request.body or try? request.read
      if masked_line.includes?("request.body") || masked_line.includes?("request.read")
        endpoint.push_param(Param.new("body", "", "json"))
      end

      # Extract headers from request.headers
      if masked_line.includes?("request.headers[")
        line.scan(/request\.headers\[["']([^"']+)["']\]/) do |match|
          next unless swift_call_in_code?(line, masked_line, match, "request.headers")
          header_name = match[1]
          endpoint.push_param(Param.new(header_name, "", "header"))
        end
      end

      # Extract cookies from request.cookies
      if masked_line.includes?("request.cookies[")
        line.scan(/request\.cookies\[["']([^"']+)["']\]/) do |match|
          next unless swift_call_in_code?(line, masked_line, match, "request.cookies")
          cookie_name = match[1]
          endpoint.push_param(Param.new(cookie_name, "", "cookie"))
        end
      end

      # Extract path parameters from request.parameters
      if masked_line.includes?("request.parameters[")
        line.scan(/request\.parameters\[["']([^"']+)["']\]/) do |match|
          next unless swift_call_in_code?(line, masked_line, match, "request.parameters")
          param_name = match[1]
          if !existing_path_params.includes?(param_name)
            endpoint.push_param(Param.new(param_name, "", "path"))
            existing_path_params.add(param_name)
          end
        end
      end
    end
  end
end
