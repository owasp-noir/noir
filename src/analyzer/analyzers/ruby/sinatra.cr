require "../../engines/ruby_engine"
require "../../../miniparsers/ruby_body_extractor"
require "../../../miniparsers/ruby_route_extractor"
require "../../../miniparsers/ruby_request_extractor"

module Analyzer::Ruby
  class Sinatra < RubyEngine
    analyzer_for "ruby_sinatra"

    def analyze
      include_callee = callees_needed?
      rack_mounts = build_rack_mounts

      parallel_file_scan do |path|
        next if ruby_non_production_path?(path)
        content = read_file_content(path)
        next unless Noir::RubyRouteExtractor.candidate?(content)
        next if rails_router_source?(content) || hanami_router_source?(content)

        Noir::RubyRouteExtractor.extract(content).each do |route|
          mount = rack_mount_prefix(rack_mounts, path, route.owner) || ""
          prefixes = route.prefixes.map { |prefix| {depth: 0, path: prefix} }
          url = sinatra_prefixed_path(prefixes, route.path, mount)
          params = Noir::RubyRequestExtractor.extract(route.body).compact_map do |param|
            next if param.type == "query" && SINATRA_RESERVED_PARAMS.includes?(param.name)
            Param.new(param.name, "", param.type)
          end
          Noir::RubyBodyExtractor.extract(route.body).each do |param|
            params << Param.new(param.name, "", param.type)
          end
          callees = include_callee ? Noir::RubyCalleeExtractor.callees_for_body(route.body, path, route.body_line) : [] of Noir::RubyCalleeExtractor::Entry
          route.methods.each do |method|
            endpoint = Endpoint.new(url, method, params.dup, Details.new(PathInfo.new(path, route.line)))
            attach_ruby_callees(endpoint, callees) if include_callee
            @result << endpoint
          end
        end
      end
      @result
    end

    # One `config.ru` mapping: the class it runs and the path it is mapped
    # at, scoped to the rackup file's directory tree.
    record RackMount, root : String, klass : String, prefix : String

    private def build_rack_mounts : Array(RackMount)
      mounts = [] of RackMount
      get_files_by_extension(".ru").each do |path|
        content = read_file_content(path)
        next unless content.includes?("map") || content.includes?("URLMap")
        root = File.dirname(path)
        index = Noir::RubySourceIndex.parse(content)
        index.calls.each do |call|
          if call.name == "run" && call.receiver.empty?
            target = call.arguments.first?
            next unless target && target.kind.in?("constant", "scope_resolution")
            prefixes = call.ancestors.compact_map do |ancestor|
              scope = index.calls[ancestor]
              next unless scope.name == "map" && scope.receiver.empty?
              scope.arguments.first?.try { |arg| Noir::RubyRouteExtractor.path_value(arg) }
            end
            prefix = sinatra_prefixed_path(prefixes.map { |part| {depth: 0, path: part} }, "")
            mounts << RackMount.new(root, target.text.lchop("::"), prefix) unless prefix == "/"
          elsif call.name == "new" && call.receiver == "Rack::URLMap"
            call.arguments.each do |arg|
              pairs = arg.kind == "hash" ? arg.elements : [arg]
              pairs.each do |pair|
                next unless pair.kind == "pair" && pair.elements.size == 2
                prefix = pair.elements[0].value
                target = pair.elements[1]
                next unless prefix && target.kind.in?("constant", "scope_resolution")
                mounts << RackMount.new(root, target.text.lchop("::"), prefix) unless prefix == "/"
              end
            end
          end
        end
      end
      mounts
    end

    # nil for a class no rackup file maps (a nested helper class keeps the
    # enclosing app's prefix).
    private def rack_mount_prefix(mounts : Array(RackMount), path : String, klass : String) : String?
      name = klass.split("::").last
      candidates = mounts.select { |mount| path.starts_with?("#{mount.root}/") }
      match = candidates.find { |mount| mount.klass == klass }
      match ||= candidates.find { |mount| mount.klass.split("::").last == name }
      match.try(&.prefix)
    end

    # `params[:splat]` (the `*` wildcard matches) and `params[:captures]`
    # (regex route captures) are Sinatra's framework bindings for the
    # route pattern itself, not user-supplied query fields — the `*`/regex
    # segment is already modeled in the URL.
    SINATRA_RESERVED_PARAMS = Set{"splat", "captures"}

    private def sinatra_prefixed_path(prefix_stack : Array(NamedTuple(depth: Int32, path: String)), path : String, mount_prefix : String = "") : String
      parts = [] of String
      parts.concat(Noir::URLPath.trimmed_segments(mount_prefix))
      prefix_stack.each { |entry| parts.concat(Noir::URLPath.trimmed_segments(entry[:path])) }
      parts.concat(Noir::URLPath.trimmed_segments(path))
      parts.empty? ? "/" : "/#{parts.join("/")}"
    end
  end
end
