require "../../miniparsers/swift_source_index"
require "../../miniparsers/swift_request_extractor"
require "../../models/analyzer"

require "./file_scan_engine"
require "../../miniparsers/swift_callee_extractor"
require "../../minilexers/swift_lexer"

module Analyzer::Swift
  abstract class SwiftEngine < FileScanEngine
    @package_manifest_dirs : Set(String)?
    @package_manifest_dirs_mutex = Mutex.new

    alias SwiftArgument = Noir::SwiftSourceIndex::Argument

    # `Tests/...` directory + `*Tests.swift` filename: the rigid Swift
    # Package Manager / XCTest conventions for test sources. The
    # package-benchmark plugin's `Benchmarks/` directory is skipped alike
    # when it sits at the scan base (see `package_benchmark_path?` for the
    # nested-package case).
    #
    # Both take the scan-base-relative path (`Analyzer#base_relative_path`),
    # never the absolute one — SwiftPM's layout is relative to the package,
    # and matching the absolute path made the scan's answer depend on where
    # the package happened to be checked out.
    SWIFTPM_TEST = Noir::FileRole::Convention.new(:test, path: %r{/Tests/|\A/Benchmarks/}, name: /Tests\.swift\z/)

    def self.swift_test_path?(relative_path : String) : Bool
      Noir::FileRole.classify(relative_path, SWIFTPM_TEST).test?
    end

    # A `Benchmarks/` directory directly beside a `Package.swift` below the
    # scan base: a nested package's own package-benchmark targets. Build the
    # manifest directory index once because `scan_accepts?` runs concurrently
    # and can be called again by Hummingbird's project-wide pre-pass.
    private def package_benchmark_path?(path : String, relative : String) : Bool
      index = relative.byte_index("/Benchmarks/")
      return false unless index

      package_dir = path.byte_slice(0, path.bytesize - relative.bytesize + index)
      package_manifest_dirs.includes?(package_dir)
    end

    private def package_manifest_dirs : Set(String)
      @package_manifest_dirs_mutex.synchronize do
        @package_manifest_dirs ||= get_files_by_basename("Package.swift").map { |manifest| File.dirname(manifest) }.to_set
      end
    end

    # SwiftPM parks resolved dependency sources under `.build/` (and Xcode
    # under `.swiftpm/`). Scanning them pulls every transitive package's
    # routes into the report — pure noise against the project under test.
    SWIFTPM_DEPENDENCIES = Noir::FileRole::Convention.new(:vendored, path: Regex.union("/.build/", "/.swiftpm/"))

    def self.swift_vendor_path?(relative_path : String) : Bool
      Noir::FileRole.classify(relative_path, SWIFTPM_DEPENDENCIES).vendored?
    end

    # `.swift` sources from the extension index. Subclasses that need a
    # custom scan shape can override `analyze` and call this helper
    # directly. Paths are detector-registered regular files — no per-path
    # `File.exists?` / `File.directory?`.
    protected def scan_target_files : Array(String)
      get_files_by_extension(".swift")
    end

    # Route-path composition shared by the Vapor and Hummingbird
    # analyzers (which carried byte-identical copies): prefix and path
    # join with exactly one `/`, a bare or root side yields the other
    # side normalized, and repeated slashes collapse.
    protected def normalized_route_join(prefix : String, path : String) : String
      return normalize_path(path) if prefix.empty? || prefix == "/"
      return normalize_path(prefix) if path.empty? || path == "/"

      "#{normalize_path(prefix).rstrip("/")}/#{path.lstrip("/")}"
    end

    protected def normalize_path(path : String) : String
      Noir::URLPath.normalize(path, collapse: true)
    end

    protected def scan_accepts?(path : String) : Bool
      # Swift Package Manager convention parks tests under
      # `Tests/<TargetName>Tests/`. Real route handlers never
      # live there, but vapor's own repo accounts for ~58
      # phantom endpoints from `Tests/VaporTests/*Tests.swift`
      # files that register routes against an inline test app.
      # XCTest-style `*Tests.swift` filenames carry the same
      # signal — pick them both up.
      relative = base_relative_path(path)
      Noir::FileRole.classify(relative, SWIFTPM_TEST, SWIFTPM_DEPENDENCIES).production? && !package_benchmark_path?(path, relative)
    end

    # Extract path parameters from the route pattern (e.g., :id, :userID)
    def extract_path_params(route : String, endpoint : Endpoint)
      Noir::URLPath.add_params(endpoint, route, Noir::URLPath::COLON_WORD)
    end

    alias SwiftCall = Noir::SwiftSourceIndex::Call
    alias Bindings = Hash(Tuple(Int32?, String), String?)

    # The same receiver can be rebound by a nested group. Resolve it in
    # lexical order and let the binding expire with its owning closure.
    private def receiver_prefix(index : Noir::SwiftSourceIndex, bindings : Bindings, receiver : String, scope : Int32?, offset : Int32) : String?
      variable = receiver.empty? ? "self" : receiver
      variable = variable.rchop(".routes") if swift_routes_property?
      variable = variable.lchop("self.")
      return if variable == "_"
      if variable == "self" || receiver.starts_with?("self.")
        while scope && !index.types.has_key?(scope)
          scope = index.parents[scope]?
        end
        return scope ? bindings[{scope, variable}]? : nil
      end
      loop do
        key = {scope, variable}
        if bindings.has_key?(key)
          return if scope && variable.starts_with?('$') && !index.request_parameter_visible?(variable, scope, offset)
          return bindings[key]
        end
        break unless scope
        scope = index.parents[scope]?
      end
    end

    protected def controller_prefix(base : String, type : String?, function : String?) : String
      ""
    end

    protected def initial_bindings(index : Noir::SwiftSourceIndex, bindings : Bindings) : Nil
    end

    protected def swift_routes_property? : Bool
      false
    end

    protected abstract def swift_root_router?(call : SwiftCall) : Bool

    protected def swift_route_path(call : SwiftCall, args : Array(SwiftArgument)) : String?
      parse_route_path(args)
    end

    protected def swift_group_path(call : SwiftCall) : String?
      parse_route_path(call.args)
    end

    protected def swift_fluent_router_call?(call : SwiftCall) : Bool
      false
    end

    protected def swift_routes(path : String, parameter : Regex, groups : Array(String), builder : Bool = false) : Array(Endpoint)
      index = Noir::SwiftSourceIndex.for(read_file_content(path))
      base = configured_base_for(path)
      bindings = Bindings.new
      typed_variables = Regex.new("\\b(?:let|var)\\s+#{parameter.source}")
      index.lexer.scan_syntax(typed_variables) do |match, start, _|
        bindings[{index.scope_at(start), match[1]}] = ""
      end
      initial_bindings(index, bindings)
      index.parents.each_key do |open|
        index.closure_parameters(open).each { |name| bindings[{open, name}] = nil }
      end
      chains = {} of Int32 => String
      assignments = {} of Int32 => String
      builders = {} of Int32 => String
      if builder
        index.parents.each_key do |open|
          builders[open] = "" if index.header(open).matches?(/\bsome\s+RouterMiddleware[^{}]*\z/)
        end
      end
      endpoints = [] of Endpoint
      handlers = {} of Int32 => HandlerDetails
      references = index.references
      cursor = 0
      index.calls.each_with_index do |call, id|
        while (ref = references[cursor]?) && ref.offset <= call.start
          prefix = receiver_prefix(index, bindings, ref.target, ref.scope, ref.offset)
          if type = ref.type
            prefix = "#{ref.name}: #{type}".matches?(parameter) ? (prefix || "") : nil
          end
          bindings[{ref.scope, ref.name}] = prefix
          cursor += 1
        end
        if call.declaration?
          if open = call.body
            call.parameter_names.each { |name| bindings[{open, name}] = nil }
            call.router_parameters(parameter).each { |name| bindings[{open, name}] = controller_prefix(base, index.enclosing_type(call.scope), call.name) }
          end
          next
        end

        if builder && call.name == "RouterBuilder" && (open = call.body)
          builders[open] = ""
          next
        end

        if swift_root_router?(call)
          prefix = call.name == "RouteCollection" ? controller_prefix(base, index.enclosing_type(call.scope), nil) : ""
          # Constructed routers can continue directly into registration chains.
          chains[id] = prefix
          if variable = call.assignment
            assignments[id] = variable
            bindings[{call.scope, variable}] = prefix
          end
          next
        end

        if (variable = call.assignment) && !groups.includes?(call.name)
          bindings[{call.scope, variable}] = if type = call.assignment_type
                                               "#{variable}: #{type}".matches?(parameter) ? "" : nil
                                             end
        end

        if builder && call.receiver.empty? && (scope = call.scope) && (prefix = builders[scope]?)
          if call.name == "RouteGroup" && (open = call.body)
            if group_path = swift_group_path(call)
              builders[open] = normalized_route_join(prefix, group_path)
            end
          elsif call.name.in?("Get", "Post", "Put", "Patch", "Delete", "Head")
            add_swift_route(endpoints, index, path, call, handlers, prefix, [call.name.upcase])
          end
          next
        end

        prefix = if previous = call.previous
                   chains[previous]?
                 else
                   receiver_prefix(index, bindings, call.receiver, call.scope, call.start)
                 end
        if groups.includes?(call.name)
          next unless prefix
          group_path = swift_group_path(call)
          unless group_path
            if variable = call.assignment || call.previous.try { |prev| assignments[prev]? }
              bindings[{call.scope, variable}] = nil
            end
            next
          end
          joined = normalized_route_join(prefix, group_path)
          chains[id] = joined
          if variable = call.assignment || call.previous.try { |prev| assignments[prev]? }
            assignments[id] = variable
            bindings[{call.scope, variable}] = joined
          end
          if open = call.body
            name = index.closure_param(open)
            bindings[{open, name}] = joined unless name == "_"
          end
          next
        end

        next unless prefix
        if swift_fluent_router_call?(call)
          chains[id] = prefix
          if variable = call.assignment || call.previous.try { |prev| assignments[prev]? }
            assignments[id] = variable
            bindings[{call.scope, variable}] = prefix
          end
          next
        end
        methods = swift_methods(call)
        if methods.empty?
          if variable = call.previous.try { |prev| assignments[prev]? }
            bindings[{call.scope, variable}] = nil
          end
          next
        end
        chains[id] = prefix
        if variable = call.previous.try { |prev| assignments[prev]? }
          assignments[id] = variable
        end
        add_swift_route(endpoints, index, path, call, handlers, prefix, methods)
      end
      endpoints
    end

    protected def swift_request_properties : Noir::SwiftRequestExtractor::Properties?
      nil
    end

    protected def swift_request_rules : Noir::SwiftRequestExtractor::Rules
      {} of Tuple(Int32, String, Char) => String
    end

    private record HandlerDetails, fields : Array(Noir::SwiftRequestExtractor::Field),
      callees : Array(Noir::SwiftCalleeExtractor::Entry)?

    private def add_swift_route(endpoints : Array(Endpoint), index : Noir::SwiftSourceIndex,
                                path : String, call : SwiftCall, handlers : Hash(Int32, HandlerDetails),
                                prefix : String, methods : Array(String)) : Nil
      route_path = swift_route_path(call, call.args) || return
      url = normalized_route_join(prefix, route_path)
      details = handler_details(index, path, call, handlers)
      methods.each do |method|
        endpoint = Endpoint.new(url, method, Details.new(PathInfo.new(path, call.row + 1)))
        extract_path_params(url, endpoint)
        if details
          details.fields.each { |name, kind| endpoint.push_param(Param.new(name, "", kind)) }
          if callees = details.callees
            Noir::SwiftCalleeExtractor.attach_to(endpoint, callees)
          end
        end
        endpoints << endpoint
      end
    end

    private def handler_details(index : Noir::SwiftSourceIndex, path : String, call : SwiftCall, handlers : Hash(Int32, HandlerDetails)) : HandlerDetails?
      handler = call.argument("use") || call.argument("handler")
      inline = call.argument_body("use") || call.argument_body("handler")
      if call.name == "webSocket"
        handler ||= call.argument("onUpgrade")
        inline ||= call.argument_body("onUpgrade")
      end
      declaration = handler.try { |name| index.handler(name, call.scope) } unless inline
      open = inline || (handler ? declaration.try(&.body) : call.body)
      if root = open
        if declaration && (cached = handlers[root]?)
          return cached
        end
        body = index.body(root)
        lexer = Noir::SwiftLexer.for(body[0])
        parameters = declaration.try(&.parameter_names) || index.closure_parameters(root)
        parameters = ["$0", "$1"] if parameters.empty?
        fields = Noir::SwiftRequestExtractor.extract(body[0], swift_request_rules, parameters, lexer, index, root, swift_request_properties)
        callees = Noir::SwiftCalleeExtractor.callees_for_body(body[0], path, body[1], lexer) if callees_needed?
        details = HandlerDetails.new(fields, callees)
        handlers[root] = details if declaration
        details
      end
    end
  end
end
