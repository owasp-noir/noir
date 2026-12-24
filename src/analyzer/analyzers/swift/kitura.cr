require "../../engines/swift_engine"
require "../../../miniparsers/swift_callee_extractor"

module Analyzer::Swift
  class Kitura < SwiftEngine
    analyzer_for "swift_kitura"

    ROUTER_PARAM_PATTERN = /\b([A-Za-z_]\w*)\s*:\s*Router\b/

    def analyze_file(path : String) : Array(Endpoint)
      swift_routes(path, ROUTER_PARAM_PATTERN, [] of String)
    end

    protected def initial_bindings(index : Noir::SwiftSourceIndex, bindings : Bindings) : Nil
      source = index.lexer.masked_source
      source.scan(ROUTER_PARAM_PATTERN) { |match| bindings[{index.scope_at(match.begin), match[1]}] = "" }
      bindings[{nil, "router"}] = "" if source.matches?(/\.router\b/)
    end

    private def swift_methods(call : SwiftCall) : Tuple(Array(String), String)
      methods = case call.name
                when "all"                                                                          then ANY_ROUTE_HTTP_METHODS
                when "get", "post", "put", "delete", "patch", "head", "options", "trace", "connect" then [call.name.upcase]
                else                                                                                     [] of String
                end
      {methods, call.arguments}
    end

    def parse_route_path(route_args : String) : String
      # Match the first quoted string (the path)
      if match = route_args.match(/["']([^"']+)["']/)
        path = match[1]
        path = "/" + path unless path.starts_with?("/")
        return path
      end

      "/"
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
