require "../../engines/swift_engine"
require "../../../miniparsers/swift_callee_extractor"

module Analyzer::Swift
  class Vapor < SwiftEngine
    analyzer_for "swift_vapor"

    ROUTER_PARAM_PATTERN     = /(?<!\w)(?:_\s+)?([A-Za-z_]\w*)\s*:\s*(?:some\s+|any\s+|inout\s+)*(?:Vapor\.)?(?:RoutesBuilder|Router|Application)\b(?!\s*\.)/
    ROUTER_EXTENSION_PATTERN = /\bextension\s+(?:Vapor\.)?(?:RoutesBuilder|Router|Application)\b(?!\s*\.)[^{}]*\{/

    PARAMETER_RULES = {
      {0, "content.get", '('}        => "json",
      {0, "content.decode", '('}     => "body",
      {0, "query.get", '('}          => "query",
      {0, "headers.contains", '('}   => "header",
      {0, "headers.first", '('}      => "header",
      {0, "parameters.require", '('} => "path",
      {0, "parameters.get", '('}     => "path",
      {0, "query", '['}              => "query",
      {0, "headers", '['}            => "header",
      {0, "cookies", '['}            => "cookie",
    }

    HEADER_PROPERTIES = {
      {0, "headers.basicAuthorization"}  => {"Authorization", "header"},
      {0, "headers.bearerAuthorization"} => {"Authorization", "header"},
    }

    protected def swift_request_properties : Noir::SwiftRequestExtractor::Properties?
      HEADER_PROPERTIES
    end

    protected def swift_request_rules : Noir::SwiftRequestExtractor::Rules
      PARAMETER_RULES
    end

    protected def swift_routes_property? : Bool
      true
    end

    protected def swift_root_router?(call : SwiftCall) : Bool
      (call.name.in?("Router", "Application") && call.receiver.in?("", "Vapor")) ||
        (call.name == "make" && call.receiver.in?("Application", "Vapor.Application"))
    end

    def analyze_file(path : String) : Array(Endpoint)
      swift_routes(path, ROUTER_PARAM_PATTERN, %w[group grouped])
    end

    protected def initial_bindings(index : Noir::SwiftSourceIndex, bindings : Bindings) : Nil
      index.lexer.scan_syntax(ROUTER_EXTENSION_PATTERN) do |_, _, finish|
        bindings[{finish - 1, "self"}] = ""
      end
    end

    private def swift_methods(call : SwiftCall) : Array(String)
      if call.name == "on"
        first = call.args.first?
        if first && first.label.nil? && (match = first.text.match(/\A(?:HTTPMethod)?\.([A-Z]+)\z/))
          verb = match[1]
          if verb.in?("GET", "POST", "PUT", "PATCH", "DELETE", "OPTIONS", "HEAD", "TRACE", "CONNECT")
            return [verb]
          end
        end
      elsif call.name == "webSocket"
        return ["GET"]
      elsif call.name.in?("get", "post", "put", "delete", "patch")
        return [call.name.upcase]
      end
      [] of String
    end

    def parse_route_path(route_args : String, middleware : Bool = false) : String?
      parse_route_path(Noir::SwiftSourceIndex.arguments(route_args), middleware)
    end

    protected def swift_route_path(call : SwiftCall, args : Array(SwiftArgument)) : String?
      parse_route_path(args, skip_method: call.name == "on")
    end

    private def parse_route_path(args : Array(SwiftArgument), middleware : Bool = false, skip_method : Bool = false) : String?
      path_segments = [] of String
      args.each_with_index do |arg, index|
        next if skip_method && index == 0
        break if arg.label
        seg = arg.text
        next if seg.empty?

        if seg.starts_with?('[') && seg.ends_with?(']')
          values = Noir::SwiftSourceIndex.arguments(seg[1...-1])
          values.each do |value|
            return if value.label
            path_segments << (value.literal || unresolved_path_segment(value.text) || return)
          end
        elsif value = Noir::SwiftSourceIndex.string_literal(seg)
          path_segments << value
        elsif unresolved = unresolved_path_segment(seg)
          path_segments << unresolved
        elsif seg.matches?(/\A(?:RoutingKit\.)?PathComponent\b/)
          # A dynamic component is never a middleware constructor.
          return
        elsif middleware && seg.matches?(/\A[A-Z]\w*(?:\.\w+)*\s*\(/)
          next
        else
          return
        end
      end

      return "/" if path_segments.empty?

      "/" + path_segments.join("/")
    end

    protected def swift_group_path(call : SwiftCall) : String?
      parse_route_path(call.args, middleware: true)
    end

    # Path expressions that are not string literals. A call that is not an
    # implicit member (`AuthMiddleware()`, `User.guardMiddleware()`) is
    # middleware, not a path, and stays dropped so
    # `grouped(AuthMiddleware()).grouped("secure")` keeps `/secure`.
    private def unresolved_path_segment(seg : String) : String?
      seg = seg.lchop("RoutingKit.") if seg.starts_with?("RoutingKit.PathComponent.")
      if match = seg.match(/\A(?:PathComponent)?\.(constant|parameter)\s*\((.*)\)\z/m)
        value = Noir::SwiftSourceIndex.string_literal(match[2].strip) || return
        return match[1] == "parameter" ? ":#{value}" : value
      end

      return "*" if seg.in?(".anything", "PathComponent.anything")
      return "**" if seg.in?(".catchall", "PathComponent.catchall")

      # Vapor's `Type.parameter` uses the lowercase type name as its route slug.
      if match = seg.match(/\A([A-Z][A-Za-z0-9_]*)\.parameter\z/)
        return ":#{match[1].downcase}"
      end

      if match = seg.match(/\A(.+)\.pathComponents(?:\(\))?\z/m)
        source = match[1].strip
        return Noir::SwiftSourceIndex.string_literal(source) ||
          (source if source.matches?(/\A[A-Z]\w*(?:\.\w+)+\z/))
      end

      # Braces would be a path placeholder (`{id}`), so the expression is
      # the segment text. `.fragment(.faviconIco)` stays distinct from
      # `.fragment(.logoPng)` and does not match an arbitrary request.
      seg if seg.matches?(/\A\.fragment\(\s*\.?[\w.]+(?:<[\w.,\s]+>\.\w+)?\s*\)\z/)
    end
  end
end
