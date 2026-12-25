require "../../engines/swift_engine"
require "../../../miniparsers/swift_callee_extractor"

module Analyzer::Swift
  class Vapor < SwiftEngine
    analyzer_for "swift_vapor"

    ROUTER_PARAM_PATTERN     = /(?<!\w)(?:_\s+)?([A-Za-z_]\w*)\s*:\s*(?:some\s+|any\s+|inout\s+)*(?:RoutesBuilder|Router|Application)\b/
    ROUTER_BINDING_PATTERN   = /\b(?:let|var)\s+([A-Za-z_]\w*)\s*=\s*(?:try\s+|await\s+)*Application\b/
    ROUTER_EXTENSION_PATTERN = /\bextension\s+(?:RoutesBuilder|Router)\b/

    def analyze_file(path : String) : Array(Endpoint)
      swift_routes(path, ROUTER_PARAM_PATTERN, %w[group grouped])
    end

    protected def initial_bindings(index : Noir::SwiftSourceIndex, bindings : Bindings) : Nil
      source = index.lexer.masked_source
      source.scan(ROUTER_BINDING_PATTERN) { |match| bindings[{index.scope_at(match.begin), match[1]}] = "" }
      source.scan(ROUTER_PARAM_PATTERN) { |match| bindings[{index.scope_at(match.begin), match[1]}] = "" }
      bindings[{nil, "self"}] = "" if source.matches?(ROUTER_EXTENSION_PATTERN)
    end

    private def swift_methods(call : SwiftCall) : Tuple(Array(String), String)
      if call.name == "on"
        first, _, rest = call.arguments.partition(',')
        verb = first.strip.lchop('.')
        return {[verb], rest} if verb.in?("GET", "POST", "PUT", "PATCH", "DELETE", "OPTIONS", "HEAD")
      elsif call.name.in?("get", "post", "put", "delete", "patch")
        return {[call.name.upcase], call.arguments}
      end
      {[] of String, ""}
    end

    def parse_route_path(route_args : String) : String
      path_segments = [] of String
      swift_top_level_arguments(route_args).each do |seg|
        break if seg.matches?(/^\w+\s*:/)
        next if seg.empty?

        if seg.starts_with?('#')
          Noir::SwiftSourceIndex.string_literal(seg).try { |value| path_segments << value }
        elsif match = seg.match(/^["']([^"']+)["']/)
          path_segments << match[1]
        elsif unresolved = unresolved_path_segment(seg)
          path_segments << unresolved
        end
      end

      return "/" if path_segments.empty?

      "/" + path_segments.join("/")
    end

    # Path expressions that are not string literals. A call that is not an
    # implicit member (`AuthMiddleware()`, `User.guardMiddleware()`) is
    # middleware, not a path, and stays dropped so
    # `grouped(AuthMiddleware()).grouped("secure")` keeps `/secure`.
    private def unresolved_path_segment(seg : String) : String?
      # Vapor's `Type.parameter` uses the lowercase type name as its route slug.
      if match = seg.match(/^([A-Z][A-Za-z0-9_]*)\.parameter$/)
        return ":#{match[1].downcase}"
      end

      if seg.matches?(/\.pathComponents(?:\(\))?$/)
        name = seg.sub(/\.pathComponents(?:\(\))?$/, "").strip
        return name unless name.empty?
      end

      # Braces would be a path placeholder (`{id}`), so the expression is
      # the segment text. `.fragment(.faviconIco)` stays distinct from
      # `.fragment(.logoPng)` and does not match an arbitrary request.
      seg if seg.starts_with?(".")
    end

    private def extract_params_from_line(line : String,
                                         masked_line : String,
                                         endpoint : Endpoint,
                                         existing_path_params : Set(String))
      # Extract query parameters from req.query
      if masked_line.includes?("req.query[") || masked_line.includes?("req.query.get(")
        line.scan(/req\.query\[["']([^"']+)["']\]/) do |match|
          next unless swift_call_in_code?(line, masked_line, match, "req.query")
          query_name = match[1]
          endpoint.push_param(Param.new(query_name, "", "query"))
        end
        line.scan(/req\.query\.get\(["']([^"']+)["']\)/) do |match|
          next unless swift_call_in_code?(line, masked_line, match, "req.query")
          query_name = match[1]
          endpoint.push_param(Param.new(query_name, "", "query"))
        end
      end

      # Extract body parameters from req.content.decode
      if masked_line.includes?("req.content.decode(") || masked_line.includes?("try req.content.decode")
        endpoint.push_param(Param.new("body", "", "json"))
      end

      # Extract headers from req.headers
      if masked_line.includes?("req.headers[")
        line.scan(/req\.headers\[["']([^"']+)["']\]/) do |match|
          next unless swift_call_in_code?(line, masked_line, match, "req.headers")
          header_name = match[1]
          endpoint.push_param(Param.new(header_name, "", "header"))
        end
      end

      # Extract cookies from req.cookies
      if masked_line.includes?("req.cookies[")
        line.scan(/req\.cookies\[["']([^"']+)["']\]/) do |match|
          next unless swift_call_in_code?(line, masked_line, match, "req.cookies")
          cookie_name = match[1]
          endpoint.push_param(Param.new(cookie_name, "", "cookie"))
        end
      end

      # Extract path parameters from req.parameters.get
      if masked_line.includes?("req.parameters.get(")
        line.scan(/req\.parameters\.get\(["']([^"']+)["']\)/) do |match|
          next unless swift_call_in_code?(line, masked_line, match, "req.parameters")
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
