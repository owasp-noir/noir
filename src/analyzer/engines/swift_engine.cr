require "../../miniparsers/swift_source_index"
require "../../miniparsers/swift_request_extractor"
require "../../models/analyzer"

require "./file_scan_engine"
require "../../miniparsers/swift_callee_extractor"
require "../../minilexers/swift_lexer"
require "../../utils/top_level_split"

module Analyzer::Swift
  abstract class SwiftEngine < FileScanEngine
    @package_manifest_dirs : Set(String)?
    @package_manifest_dirs_mutex = Mutex.new

    SWIFT_ARGUMENTS = Noir::TopLevelSplit::Rules.new(
      nest: Noir::TopLevelSplit::Nest::Paren | Noir::TopLevelSplit::Nest::Bracket |
            Noir::TopLevelSplit::Nest::Brace | Noir::TopLevelSplit::Nest::Angle,
      quotes: "\"",
      escape: Noir::TopLevelSplit::Escape::InQuotes,
      strip: true,
      empties: Noir::TopLevelSplit::Empties::DropTrailing,
      per_kind: true,
      clamp: true,
    )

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

    # Split an argument list without treating commas in Swift strings,
    # comments, nested expressions or generic arguments as route separators.
    # The lexer preserves character positions, so spans found in its masked
    # view map directly back to the original source.
    protected def swift_top_level_arguments(source : String) : Array(String)
      masked = Noir::SwiftLexer.for(source).masked_source
      spans = Noir::TopLevelSplit.split_spans(masked, ',', SWIFT_ARGUMENTS)
      chars = source.chars
      spans.map do |masked_part, start|
        chars[start, masked_part.size].join
      end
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
    private def receiver_prefix(index : Noir::SwiftSourceIndex, bindings : Bindings, call : SwiftCall) : String?
      variable = call.receiver.empty? ? "self" : call.receiver.rchop(".routes").lchop("self.")
      scope = call.scope
      loop do
        key = {scope, variable}
        return bindings[key] if bindings.has_key?(key)
        break unless scope
        scope = index.parents[scope]?
      end
    end

    protected def controller_prefix(base : String, type : String?, function : String?) : String
      ""
    end

    protected def initial_bindings(index : Noir::SwiftSourceIndex, bindings : Bindings) : Nil
    end

    protected def swift_root_router?(call : SwiftCall) : Bool
      call.name.in?("Router", "Application", "RouteCollection") && call.receiver.in?("", "Vapor", "Kitura", "Hummingbird")
    end

    protected def swift_group_path(call : SwiftCall) : String?
      parse_route_path(call.arguments)
    end

    protected def swift_fluent_router_call?(call : SwiftCall) : Bool
      false
    end

    protected def swift_routes(path : String, parameter : Regex, groups : Array(String), builder : Bool = false) : Array(Endpoint)
      index = Noir::SwiftSourceIndex.for(read_file_content(path))
      base = configured_base_for(path)
      bindings = Bindings.new
      typed_variables = Regex.new("\\b(?:let|var)\\s+#{parameter.source}")
      index.lexer.masked_source.scan(typed_variables) do |match|
        bindings[{index.scope_at(match.begin), match[1]}] = ""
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
      index.calls.each_with_index do |call, id|
        owner = index.enclosing_type(call.scope)
        if call.declaration?
          if open = call.body
            call.parameter_names.each { |name| bindings[{open, name}] = nil }
            call.arguments.scan(parameter) { |m| bindings[{open, m[1]}] = controller_prefix(base, owner, call.name) }
          end
          next
        end

        if builder && call.name == "RouterBuilder" && (open = call.body)
          builders[open] = ""
          next
        end

        if swift_root_router?(call)
          prefix = call.name == "RouteCollection" ? controller_prefix(base, owner, nil) : ""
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
            add_swift_route(endpoints, index, path, call, prefix, call.name.upcase, call.arguments)
          end
          next
        end

        prefix = if previous = call.previous
                   chains[previous]?
                 else
                   receiver_prefix(index, bindings, call)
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
            bindings[{open, index.closure_param(open)}] = joined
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
        methods, args = swift_methods(call)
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
        methods.each { |method| add_swift_route(endpoints, index, path, call, prefix, method, args) }
      end
      endpoints
    end

    protected def swift_request_rules : Noir::SwiftRequestExtractor::Rules
      {} of Tuple(Int32, String, Char) => String
    end

    private def add_swift_route(endpoints : Array(Endpoint), index : Noir::SwiftSourceIndex,
                                path : String, call : SwiftCall,
                                prefix : String, method : String, args : String) : Nil
      route_path = parse_route_path(args) || return
      url = normalized_route_join(prefix, route_path)
      endpoint = Endpoint.new(url, method, Details.new(PathInfo.new(path, call.row + 1)))
      extract_path_params(url, endpoint)
      handler = call.argument("use") || call.argument("handler")
      inline = call.argument_body("use") || call.argument_body("handler")
      if call.name == "webSocket"
        handler ||= call.argument("onUpgrade")
        inline ||= call.argument_body("onUpgrade")
      end
      declaration = handler.try { |name| index.handler(name, call.scope) } unless inline
      open = inline || (handler ? declaration.try(&.body) : call.body)
      if root = open
        body = index.body(root)
        lexer = Noir::SwiftLexer.for(body[0])
        parameters = declaration.try(&.parameter_names) || index.closure_parameters(root)
        parameters = ["$0", "$1"] if parameters.empty?
        visible = ->(name : String, relative : Int32) do
          index.request_parameter_visible?(name, root, root + 1 + relative)
        end
        Noir::SwiftRequestExtractor.extract(body[0], swift_request_rules, parameters, lexer, visible).each do |name, kind|
          endpoint.push_param(Param.new(name, "", kind))
        end
        if callees_needed?
          callees = Noir::SwiftCalleeExtractor.callees_for_body(body[0], path, body[1], lexer)
          Noir::SwiftCalleeExtractor.attach_to(endpoint, callees)
        end
      end
      endpoints << endpoint
    end
  end
end
