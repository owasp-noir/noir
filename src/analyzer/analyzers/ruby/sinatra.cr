require "../../engines/ruby_engine"
require "../../../miniparsers/ruby_body_extractor"
require "../../../miniparsers/ruby_route_extractor"
require "../../../miniparsers/ruby_request_extractor"
require "../../../miniparsers/sinatra_extensions"

module Analyzer::Ruby
  class Sinatra < RubyEngine
    analyzer_for "ruby_sinatra"

    @class_names = {} of String => Set(String)?
    @scope_names = {} of String => Array(String)
    @extension_prefixes = {} of {String, String} => String?
    @mounted_names = {} of {String, Array(String)} => String?

    def analyze
      include_callee = callees_needed?
      sources = get_files_by_extensions(RUBY_SOURCE_EXTENSIONS).reject { |path| ruby_non_production_path?(path) }
      extensions = Noir::SinatraExtensions.new(sources, ->read_file_content(String))
      constants = collect_constants(extensions)
      rack_mounts = build_rack_mounts(constants)

      parallel_file_scan do |path|
        next if ruby_non_production_path?(path)
        content = read_file_content(path)
        next unless (ordinary = route_source?(content)) || extensions.live?(path)

        mounted = Hash(String, String).new { |known, owner| known[owner] = rack_mount_prefix(rack_mounts, path, owner) || "" }
        view = constants.view(path, Noir::RubySourceIndex.parse(content).scopes)
        Noir::RubyRouteExtractor.extract(content, require_block: true, view: view, hooks: extensions.live?(path)).each do |route|
          next unless ordinary || route.hook
          prefixes = [{depth: 0, path: Noir::RubyRouteExtractor.join(route.prefixes + [route.path])}]
          urls = route.hook.try { |hook| extension_urls(extensions, extensions.targets(path, hook), prefixes.first[:path], rack_mounts, constants) }
          urls ||= [sinatra_prefixed_path(prefixes, "", mounted[route.owner])]
          params = Noir::RubyRequestExtractor.extract_rack(route.body, route.parameters).compact_map do |param|
            next if param.type == "query" && SINATRA_RESERVED_PARAMS.includes?(param.name)
            Param.new(param.name, "", param.type)
          end
          callees = include_callee ? Noir::RubyCalleeExtractor.callees_for_body(route.body, path, route.body_line) : [] of Noir::RubyCalleeExtractor::Entry
          urls.cartesian_product(route.methods).each do |url, method|
            endpoint = Endpoint.new(url, method, params.dup, Details.new(PathInfo.new(path, route.line)))
            attach_ruby_callees(endpoint, callees) if include_callee
            @result << endpoint
          end
        end
      end
      @result
    end

    # `path` of an extension on each app that it is surely registered on.
    private def extension_urls(extensions : Noir::SinatraExtensions, targets : Array(Noir::SinatraExtensions::Target), path : String, mounts : Array(RackMount), constants : Noir::RubyConstantTable) : Array(String)
      targets.compact_map do |target|
        prefix = @extension_prefixes.fetch({target.app, target.path}) { |key| @extension_prefixes[key] = extension_prefix(extensions, mounts, target) } || next
        parts = target.namespaces.flat_map { |file, ids| Noir::RubyRouteExtractor.namespaces(read_file_content(file), ids, constants.view(file, Noir::RubySourceIndex.parse(read_file_content(file)).scopes)) }
        parts << Noir::RubyRouteExtractor::Part.new(path, true)
        next unless Noir::RubyRouteExtractor.certain?(parts)
        sinatra_prefixed_path([{depth: 0, path: Noir::RubyRouteExtractor.join(parts.map(&.text))}], "", prefix)
      end.uniq!
    end

    # Where rackup files put the app of `target`, "" for `/`. nil when that is not sure,
    # or when what has the app as middleware or inherits from it is not at `/`.
    private def extension_prefix(extensions : Noir::SinatraExtensions, mounts : Array(RackMount), target : Noir::SinatraExtensions::Target, seen = [] of String) : String?
      own = mounts.select { |mount| mount.placed && target.path.starts_with?("#{mount.root}/") && (target.app.in?(mount.klass, mounted_name(extensions, mount)) || shortened?(mount, target.app)) }
      return own.map(&.prefix).reject(&.includes?('{')).max_by?(&.size).try(&.rchop('/')) unless own.empty?
      hosts = extensions.hosts(target) unless target.app.in?(seen)
      "" if hosts.try(&.all? { |host| extension_prefix(extensions, mounts, host, seen + [target.app]) == "" })
    end

    private def mounted_name(extensions : Noir::SinatraExtensions, mount : RackMount) : String?
      @mounted_names.fetch({mount.klass, mount.nesting}) { |key| @mounted_names[key] = extensions.locate(*key) }
    end

    # Every constant that prefixes and paths read, `config.ru` included.
    private def collect_constants(extensions : Noir::SinatraExtensions) : Noir::RubyConstantTable
      constants = Noir::RubyConstantTable.new
      sources = get_files_by_extensions(RUBY_SOURCE_EXTENSIONS).reject { |path| ruby_non_production_path?(path) }
      wanted = Set(String).new
      sources.each do |path|
        content = read_file_content(path)
        next unless route_source?(content) || extensions.live?(path) || (path.ends_with?(".ru") && content.matches?(/map/i))
        index = Noir::RubySourceIndex.parse(content)
        names = Noir::RubyRouteExtractor.constant_names(content, path.ends_with?(".ru") ? %w[namespace map] : %w[namespace], hooks: extensions.live?(path))
        next if names.empty?
        constants.add(path, content, index)
        wanted.concat(names).concat(constants.dependencies(index.scopes.map(&.name.split("::").last).to_set, "Sinatra"))
      end
      close_constants(constants, sources, wanted, "Sinatra")
    end

    private def route_source?(content : String) : Bool
      Noir::RubyRouteExtractor.candidate?(content, constants: true) && !rails_router_source?(content) && !hanami_router_source?(content)
    end

    # One `config.ru` mapping: the class it runs and the path it is mapped
    # at, scoped to the rackup file's directory tree. `rank` is 0 for a path
    # written as a string, 1 for one read otherwise and 2 for one not known.
    # `written` is what the strings alone tell.
    record RackMount, root : String, klass : String, nesting : Array(String), prefix : String, rank : Int32, written : String, placed : Bool

    private def build_rack_mounts(constants : Noir::RubyConstantTable) : Array(RackMount)
      mounts = [] of RackMount
      get_files_by_extension(".ru").each do |path|
        content = read_file_content(path)
        next unless content.includes?("map") || content.includes?("URLMap")
        root = File.dirname(path)
        index = Noir::RubySourceIndex.parse(content)
        view = constants.view(path, index.scopes)
        index.calls.each do |call|
          targets = Noir::RubyRouteExtractor.url_map_pairs(call).map { |pair| {pair.elements[0], pair.elements[1]} }
          targets = [{nil, call.arguments.first?}] if call.name == "run" && call.receiver.empty?
          next if targets.empty?
          scopes = call.ancestors.map { |id| index.calls[id] }.select { |scope| scope.name == "map" && scope.receiver.empty? }
          outer = scopes.compact_map { |scope| scope.arguments.first?.try { |arg| map_part(arg, scope.scope, view) } }
          targets.each do |key, target|
            next unless target && target.kind.in?("constant", "scope_resolution")
            inner = key.try { |arg| map_part(arg, call.scope, view) || arg.value.try { |text| {text, 0} } }
            next if key && !inner
            parts = inner ? outer + [inner] : outer
            prefix = sinatra_prefixed_path(parts.map { |text, _| {depth: 0, path: text} }, "")
            strings = key ? [key.value] : scopes.map { |scope| scope.arguments.first?.try { |arg| Noir::RubyRouteExtractor.path_value(arg) } }
            written = sinatra_prefixed_path(strings.compact.map { |text| {depth: 0, path: text} }, "")
            mounts << RackMount.new(root, target.text.lchop("::"), call.scope.try { |id| index.scopes[id].nesting } || [] of String, prefix, parts.max_of?(&.[1]) || 0, written, outer.size == scopes.size && Noir::SinatraExtensions.placed?(call, index))
          end
        end
      end
      mounts
    end

    MAP_HOST = %r{\Ahttps?://[^/]*(?=/)}

    # What a `map` or a `Rack::URLMap` key adds, and its rank. Rack takes a path
    # with a leading slash, after an optional host.
    private def map_part(arg : Noir::RubySourceIndex::Argument, scope : Int32?, view : Noir::RubyConstantTable::View) : {String, Int32}?
      part = Noir::RubyRouteExtractor.resolve(arg, scope, view) || return
      text = part.text.sub(MAP_HOST, "")
      return unless text.starts_with?('/') || text.starts_with?('{')
      {text, arg.value || Noir::RubyRouteExtractor.path_value(arg) ? 0 : part.known ? 1 : 2}
    end

    # nil for a class no rackup file maps (a nested helper class keeps the
    # enclosing app's prefix). A class surely mapped, and never at a path that is
    # written out or `/`, has the prefix read; else the written ones are searched.
    private def rack_mount_prefix(mounts : Array(RackMount), path : String, klass : String) : String?
      name = klass.split("::").last
      candidates = mounts.select { |mount| path.starts_with?("#{mount.root}/") && mount.klass.split("::").last == name }
      exact = candidates.find { |mount| mount.klass == klass && mount.rank == 0 && mount.prefix != "/" }
      return exact.prefix if exact
      sure = candidates.select { |mount| mount.klass == klass || shortened?(mount, klass) } if candidates.any?(&.rank.> 0)
      return sure.min_by(&.rank).prefix if sure && !sure.empty? && sure.none? { |mount| mount.rank == 0 || mount.prefix == "/" }
      candidates.reject!(&.written.==("/"))
      (candidates.find(&.klass.== klass) || candidates.first?).try(&.written)
    end

    # Full names of the classes and modules called `name`, nil if it is assigned.
    private def class_names(name : String) : Set(String)?
      @class_names.fetch(name) do
        found = Set(String).new
        pattern = /\b#{name}\s*=(?![=~>])/
        assigned = get_files_by_extensions(RUBY_SOURCE_EXTENSIONS).any? do |path|
          next if ruby_non_production_path?(path)
          content = read_file_content(path)
          next unless content.includes?(name)
          next true if content.matches?(pattern)
          @scope_names[path] ||= Noir::RubySourceIndex.parse(content).scopes.map(&.name)
          found.concat(@scope_names[path].select { |scope| scope.split("::").last == name })
          false
        end
        @class_names[name] = assigned ? nil : found
      end
    end

    # What is included at top level, anywhere.
    private getter included_modules : Set(String) do
      get_files_by_extensions(RUBY_SOURCE_EXTENSIONS).reject { |path| ruby_non_production_path?(path) }.flat_map do |path|
        read_file_content(path).scan(/^include\b([^\n#]*)/m).flat_map(&.[1].scan(/(?<![\w:])(?:::)?([\w:]+)/).map(&.[1]))
      end.to_set
    end

    # Whether `mount` names `klass` without its outer modules: they are around the
    # mapping or included at top level, and no other constant has the last name.
    private def shortened?(mount : RackMount, klass : String) : Bool
      return false unless klass.ends_with?("::#{mount.klass}")
      outer = klass.rchop("::#{mount.klass}")
      named = class_names(mount.klass.split("::").last)
      return false if named.nil? || named.any?(&.!=(klass))
      mount.nesting.includes?(outer) || included_modules.includes?(outer)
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
