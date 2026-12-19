require "../../engines/swift_engine"
require "../../../miniparsers/swift_callee_extractor"

module Analyzer::Swift
  class Kitura < SwiftEngine
    analyzer_for "swift_kitura"

    # Patterns for route definitions in Kitura:
    # router.get("path") { ... }
    # router.post("path", handler: handler)
    # router.all("/path") { ... }
    ROUTE_PATTERN              = /(\w+)\.(get|post|put|delete|patch|head|options|trace|connect|all)\s*\(/
    ROUTE_BODY_LOOKAHEAD_LIMIT = LOOKAHEAD_LIMIT

    # `let router = Router()` / `func boot(router: Router)` — the receivers a
    # Kitura route is registered on. Tracking them makes detection
    # receiver-aware, so look-alike `.get`/`.delete`/... calls on models or
    # services (`Grade.delete(id:)`, `cache.get(...)`) stop becoming phantom
    # endpoints.
    ROUTER_ASSIGN_PATTERN = /\b(?:let|var)\s+([A-Za-z_]\w*)\s*=\s*Router\s*[(<]/
    ROUTER_PARAM_PATTERN  = /([A-Za-z_]\w*)\s*:\s*Router\b/

    # `route_definition?` runs on every scanned line (route detection, param
    # lookahead, body-boundary checks). The pattern starts with a literal dot
    # and only accepts Kitura's route methods, so unrelated service calls are
    # rejected before route parsing.
    ROUTE_CALL_RE = /\.(?:get|post|put|delete|patch|head|options|trace|connect|all)\s*\(/

    def analyze_file(path : String) : Array(Endpoint)
      endpoints = [] of Endpoint
      content = read_file_content(path)
      lines = content.lines
      lexer = Noir::SwiftLexer.for(content)
      masked_lines = lexer.masked_lines
      code_lines = lexer.code_lines
      include_callee = callees_needed?
      handler_bodies = named_handler_bodies(lines, masked_lines)
      router_receivers = collect_router_receivers(masked_lines)

      masked_lines.each_with_index do |masked_line, index|
        next unless route_definition_line?(masked_line)
        match = masked_line.match(ROUTE_PATTERN)
        next unless match
        next unless router_receivers.includes?(match[1])
        route_args = joined_route_arguments(masked_lines, code_lines, index, match.end(0) || 0)
        next unless route_args

        begin
          method_str = match[2]
          route_path = parse_route_path(route_args)
          methods = method_str == "all" ? ANY_ROUTE_HTTP_METHODS : [method_str.upcase]

          details = Details.new(PathInfo.new(path, index + 1))
          endpoint = Endpoint.new(route_path, methods.first, details)

          extract_path_params(route_path, endpoint)
          # A `handler:` route's params come from that function's body;
          # scanning the lines after the route would read unrelated code.
          unless extract_named_handler_params(masked_line, lines[index], handler_bodies, endpoint)
            extract_function_params(lines, masked_lines, index, endpoint)
          end
          attach_route_callees(lines, masked_lines, index, path, endpoint, handler_bodies) if include_callee

          methods.each do |method|
            expanded = endpoint
            expanded.method = method
            endpoints << expanded
          end
        rescue e
          logger.debug "Error processing endpoint: #{e.message}"
        end
      end

      endpoints
    end

    # Route argument lists often span lines and may contain parentheses inside
    # string literals. Keep scanning until the Swift lexer says the call is
    # balanced, with a finite cap for malformed source.
    private def joined_route_arguments(masked_lines : Array(String),
                                       code_lines : Array(String),
                                       line_index : Int32,
                                       args_start : Int32) : String?
      masked = [] of String
      source = [] of String
      limit = [line_index + 40, masked_lines.size].min

      (line_index...limit).each do |index|
        masked << masked_lines[index]
        source << code_lines[index]
        arguments = call_arguments(source.join('\n'), args_start, masked.join('\n'))
        return arguments[0] if arguments
      end

      nil
    end

    # Parse route path from route arguments
    # Examples:
    # "/hello" -> /hello
    # "/users/:id" -> /users/:id
    # "/api/users/:userID" -> /api/users/:userID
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
    private def route_definition?(line : String) : Bool
      line.matches?(ROUTE_CALL_RE)
    end

    # Check if a line is a route definition but not a parameter access
    private def route_definition_line?(line : String) : Bool
      route_definition?(line) &&
        !line.includes?("request.parameters") &&
        !line.includes?("request.queryParameters")
    end

    # The set of router-like receiver names: every `Router()` binding, every
    # `Router`-typed parameter, plus the conventional `router` whenever a
    # `.router` property (`app.router`, `self.router`) is accessed — that
    # access is exactly the receiver `ROUTE_PATTERN` captures for
    # `app.router.get(...)`.
    private def collect_router_receivers(lines : Array(String)) : Set(String)
      receivers = Set(String).new
      lines.each do |line|
        if match = line.match(ROUTER_ASSIGN_PATTERN)
          receivers << match[1]
        end
        line.scan(ROUTER_PARAM_PATTERN) { |m| receivers << m[1] }
        receivers << "router" if line.matches?(/\.router\b/)
      end
      receivers
    end

    private def attach_route_callees(lines : Array(String),
                                     masked_lines : Array(String),
                                     route_index : Int32,
                                     path : String,
                                     endpoint : Endpoint,
                                     handler_bodies : Hash(String, Tuple(String, Int32)))
      body, start_line = route_body(lines, masked_lines, route_index)

      if body.empty?
        body, start_line = named_handler_body(masked_lines, lines, route_index, handler_bodies)
      end

      return if body.empty?

      callees = Noir::SwiftCalleeExtractor.callees_for_body(body, path, start_line)
      Noir::SwiftCalleeExtractor.attach_to(endpoint, callees)
    end

    private def route_body(lines : Array(String), masked_lines : Array(String), route_index : Int32) : Tuple(String, Int32)
      opening_index = route_index
      opening_brace = masked_lines[opening_index].index('{')
      unless opening_brace
        ((route_index + 1)...[route_index + ROUTE_BODY_LOOKAHEAD_LIMIT, lines.size].min).each do |index|
          break if route_definition_line?(masked_lines[index])

          if brace_index = masked_lines[index].index('{')
            opening_index = index
            opening_brace = brace_index
            break
          end
        end
      end
      return {"", route_index + 2} unless opening_brace

      body_after_opening_brace(lines, masked_lines, opening_index, opening_brace)
    end

    private def named_handler_body(masked_lines : Array(String),
                                   lines : Array(String),
                                   route_index : Int32,
                                   handler_bodies : Hash(String, Tuple(String, Int32))) : Tuple(String, Int32)
      handler_name = route_handler_name(masked_lines[route_index])
      return {"", route_index + 2} unless handler_name

      swift_handler_body(handler_name, handler_bodies) || {"", route_index + 2}
    end

    private def route_handler_name(masked_route_line : String) : String?
      # `self.create` / `TodoController.index` name the method `create` / `index`.
      if match = masked_route_line.match(/\bhandler:\s*(?:self\.)?([A-Za-z_]\w*(?:\.[A-Za-z_]\w*)*)/)
        return match[1]
      end

      nil
    end

    private def extract_named_handler_params(masked_route_line : String,
                                             route_line : String,
                                             handler_bodies : Hash(String, Tuple(String, Int32)),
                                             endpoint : Endpoint) : Bool
      handler_name = route_handler_name(masked_route_line)
      return false unless handler_name

      body = swift_handler_body(handler_name, handler_bodies)
      return true unless body

      existing_path_params = Set(String).new
      endpoint.params.each do |p|
        existing_path_params.add(p.name) if p.param_type == "path"
      end

      body_lines = body[0].lines
      body_code_lines = Noir::SwiftLexer.for(body[0]).masked_lines
      body_lines.each_with_index do |line, index|
        extract_params_from_line(line, body_code_lines[index]? || line, endpoint, existing_path_params)
      end
      true
    end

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
