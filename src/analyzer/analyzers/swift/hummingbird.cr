require "../../engines/swift_engine"
require "../../../miniparsers/swift_callee_extractor"

module Analyzer::Swift
  class Hummingbird < SwiftEngine
    analyzer_for "swift_hummingbird"

    # Route-registration methods exposed by Hummingbird's `RouterMethods`
    # protocol. They all return `Self`, which is what makes the fluent
    # builder chain (`group.get(...).post(...)`) possible.
    HTTP_METHODS = %w[get post put patch delete head]

    ROUTER_PARAM_PATTERN = /\b([A-Za-z_]\w*)\s*:\s*(?:some\s+|any\s+|inout\s+)*(?:Hummingbird\.)?(?:Router|RouterGroup|RouterMethods)\b(?!\s*\.)/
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
      {1, "parameters.require", '('}             => "path",
      {1, "parameters.get", '('}                 => "path",
      {0, "decode", '('}                         => "body",
      {0, "uri.queryParameters.getAll", '('}     => "query",
      {0, "uri.queryParameters.requireAll", '('} => "query",
      {0, "uri.queryParameters.require", '('}    => "query",
      {0, "uri.queryParameters.get", '('}        => "query",
      {0, "headers.first", '('}                  => "header",
      {0, "uri.queryParameters", '['}            => "query",
      {0, "headers", '['}                        => "header",
      {0, "cookies", '['}                        => "cookie",
    }

    protected def swift_request_rules : Noir::SwiftRequestExtractor::Rules
      PARAMETER_RULES
    end

    protected def swift_root_router?(call : SwiftCall) : Bool
      call.name.in?("Router", "RouteCollection") && call.receiver.in?("", "Hummingbird")
    end

    def analyze_file(path : String) : Array(Endpoint)
      swift_routes(path, ROUTER_PARAM_PATTERN, ["group"], builder: true)
    end

    protected def swift_fluent_router_call?(call : SwiftCall) : Bool
      return true if call.name == "addMiddleware" && call.body && call.args.empty?
      call.name == "add" && call.args.size == 1 && call.args.first.label == "middleware"
    end

    private def swift_methods(call : SwiftCall) : Array(String)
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
        return methods.uniq
      end
      return ["GET"] if call.name == "ws"
      HTTP_METHODS.includes?(call.name) ? [call.name.upcase] : [] of String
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
        index = Noir::SwiftSourceIndex.for(read_file_content(path))
        index.calls.each do |call|
          methods[base] << call.name if call.declaration? && !call.router_parameters(ROUTER_PARAM_PATTERN).empty?
          if variable = call.assignment
            assignments[{base, variable}] = call.name
          end
        end
      end

      files.each do |path|
        base = configured_base_for(path)
        index = Noir::SwiftSourceIndex.for(read_file_content(path))
        index.calls.each do |call|
          next if call.declaration? || !methods[base].includes?(call.name)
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
        path = parse_route_path(call.args) || return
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
      parse_route_path(Noir::SwiftSourceIndex.arguments(route_args))
    end

    private def parse_route_path(args : Array(SwiftArgument)) : String?
      first = args.first?
      return "/" unless first && first.label.nil?
      if path = first.literal
        path = path.gsub(/\{(\w+)\}/, ":\\1")
        return path.starts_with?("/") ? path : "/#{path}"
      end

      nil
    end
  end
end
