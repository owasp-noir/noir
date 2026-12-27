require "../../engines/swift_engine"
require "../../../miniparsers/swift_callee_extractor"

module Analyzer::Swift
  class Hummingbird < SwiftEngine
    analyzer_for "swift_hummingbird"

    # Route-registration methods exposed by Hummingbird's `RouterMethods`
    # protocol. They all return `Self`, which is what makes the fluent
    # builder chain (`group.get(...).post(...)`) possible.
    HTTP_METHODS = %w[get post put patch delete head]

    ROUTER_PARAM_PATTERN = /\b([A-Za-z_]\w*)\s*:\s*(?:some\s+|any\s+|inout\s+)*(?:Router|RouterGroup|RouterMethods)\b/
    alias ScopedPrefixKey = Tuple(String, String)

    @controller_prefix_by_type = {} of ScopedPrefixKey => String
    @controller_prefix_by_func = {} of ScopedPrefixKey => String

    # Project-wide pre-pass: resolve RouteCollection prefixes before the
    # per-file scan so controller bodies in one file can pick up the
    # prefix declared at a call site in another.
    def analyze
      build_controller_prefixes
      super
    end

    PARAMETER_RULES = {
      {0, "uri.queryParameters.get", '('} => "query",
      {0, "headers.first", '('}           => "header",
      {0, "uri.queryParameters", '['}     => "query",
      {0, "headers", '['}                 => "header",
      {0, "cookies", '['}                 => "cookie",
    }

    protected def swift_request_rules : Noir::SwiftRequestExtractor::Rules
      PARAMETER_RULES
    end

    def analyze_file(path : String) : Array(Endpoint)
      swift_routes(path, ROUTER_PARAM_PATTERN, ["group"], builder: true)
    end

    private def swift_methods(call : SwiftCall) : Tuple(Array(String), String)
      if call.name == "on"
        methods = [] of String
        if argument = call.argument("method")
          text = argument.strip
          values = if text.starts_with?('[') && text.ends_with?(']')
                     Noir::SwiftSourceIndex.arguments(text[1...-1])
                   else
                     [Noir::SwiftSourceIndex::Argument.new(nil, text)]
                   end
          values.each do |value|
            match = value.text.match(/\A(?:(?:HTTPMethod|HTTPRequest\.Method))?\.([A-Za-z]+)\z/) || next
            verb = match[1].downcase
            methods << verb.upcase if HTTP_METHODS.includes?(verb) || verb.in?("options", "trace", "connect")
          end
        end
        return {methods.uniq, call.arguments}
      end
      return {["GET"], call.arguments} if call.name == "ws"
      {HTTP_METHODS.includes?(call.name) ? [call.name.upcase] : [] of String, call.arguments}
    end

    protected def controller_prefix(base : String, type : String?, function : String?) : String
      (type && @controller_prefix_by_type[{base, type}]?) ||
        (function && @controller_prefix_by_func[{base, function}]?) || ""
    end

    private def build_controller_prefixes
      @controller_prefix_by_type.clear
      @controller_prefix_by_func.clear
      files = scan_target_files.select { |path| scan_accepts?(path) }
      methods = Hash(String, Set(String)).new { |hash, key| hash[key] = Set{"addRoutes"} }
      assignments = {} of ScopedPrefixKey => String
      files.each do |path|
        base = configured_base_for(path)
        index = Noir::SwiftSourceIndex.new(read_file_content(path))
        index.calls.each do |call|
          methods[base] << call.name if call.declaration && call.arguments.matches?(ROUTER_PARAM_PATTERN)
          if variable = call.assignment
            assignments[{base, variable}] = call.name
          end
        end
      end

      files.each do |path|
        base = configured_base_for(path)
        index = Noir::SwiftSourceIndex.new(read_file_content(path))
        index.calls.each do |call|
          next if call.declaration || !methods[base].includes?(call.name)
          previous = call.previous.try { |id| index.calls[id] }
          prefix = if at = call.argument("atPath")
                     parse_route_path(at)
                   elsif target = call.argument("to")
                     group_prefix(Noir::SwiftSourceIndex.new(target).calls)
                   else
                     chain = [] of SwiftCall
                     current = previous
                     while part = current
                       chain << part
                       current = part.previous.try { |id| index.calls[id] }
                     end
                     group_prefix(chain.reverse)
                   end
          next unless prefix
          first = call.args.find(&.label.nil?).try(&.text)
          receiver = first.try(&.match(/\A(\w+)/)).try(&.[1]) || previous.try(&.name) || call.receiver
          if controller = resolve_type(receiver, assignments, base)
            @controller_prefix_by_type[{base, controller}] ||= prefix
          end
          @controller_prefix_by_func[{base, call.name}] ||= prefix
        end
      end
    end

    private def group_prefix(calls : Array(SwiftCall)) : String?
      prefix = ""
      calls.each do |call|
        next unless call.name == "group"
        path = parse_route_path(call.arguments) || return
        prefix = normalized_route_join(prefix, path)
      end
      prefix
    end

    private def resolve_type(receiver : String, assignments : Hash(ScopedPrefixKey, String), base : String) : String?
      return if receiver.empty?
      # `TodoController(...).addRoutes(...)` keeps the type verbatim; a bare
      # lowercase variable resolves through its constructor assignment.
      if receiver[0].uppercase?
        receiver
      else
        assignments[{base, receiver}]?
      end
    end

    # ------------------------------------------------------------------
    # Path / parameter helpers
    # ------------------------------------------------------------------

    # Parse route path from route arguments. The path is the first quoted
    # string; `{id}`-style segments are normalized to `:id`.
    def parse_route_path(route_args : String) : String?
      first = Noir::SwiftSourceIndex.arguments(route_args).first?
      return "/" unless first && first.label.nil?
      if path = first.literal
        path = path.gsub(/\{(\w+)\}/, ":\\1")
        return path.starts_with?("/") ? path : "/#{path}"
      end

      nil
    end

    # Check if a line contains a route definition
    private def extract_params_from_line(line : String,
                                         masked_line : String,
                                         endpoint : Endpoint,
                                         existing_path_params : Set(String))
      # Extract query parameters from request.uri.queryParameters
      if masked_line.includes?("request.uri.queryParameters.get(") ||
         masked_line.includes?("request.uri.queryParameters[")
        line.scan(/request\.uri\.queryParameters\.get\(\s*["']([^"']+)["']\s*\)/) do |match|
          next unless swift_call_in_code?(line, masked_line, match, "request.uri.queryParameters")
          query_name = match[1]
          endpoint.push_param(Param.new(query_name, "", "query"))
        end
        line.scan(/request\.uri\.queryParameters\[\s*["']([^"']+)["']\s*\]/) do |match|
          next unless swift_call_in_code?(line, masked_line, match, "request.uri.queryParameters")
          query_name = match[1]
          endpoint.push_param(Param.new(query_name, "", "query"))
        end
      end

      # Extract body parameters from request.decode
      if masked_line.includes?("request.decode(") || masked_line.includes?("await request.decode")
        endpoint.push_param(Param.new("body", "", "json"))
      end

      # Extract headers from request.headers
      if masked_line.includes?("request.headers[")
        line.scan(/request\.headers\[\s*["']([^"']+)["']\s*\]/) do |match|
          next unless swift_call_in_code?(line, masked_line, match, "request.headers")
          header_name = match[1]
          endpoint.push_param(Param.new(header_name, "", "header"))
        end
      end

      # Extract cookies from request.cookies
      if masked_line.includes?("request.cookies[")
        line.scan(/request\.cookies\[\s*["']([^"']+)["']\s*\]/) do |match|
          next unless swift_call_in_code?(line, masked_line, match, "request.cookies")
          cookie_name = match[1]
          endpoint.push_param(Param.new(cookie_name, "", "cookie"))
        end
      end

      # Extract path parameters from context.parameters.require / .get
      if masked_line.includes?("context.parameters.require(") ||
         masked_line.includes?("context.parameters.get(")
        line.scan(/context\.parameters\.(?:require|get)\(\s*["']([^"']+)["']\s*\)/) do |match|
          next unless swift_call_in_code?(line, masked_line, match, "context.parameters")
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
