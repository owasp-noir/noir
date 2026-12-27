require "../../engines/ruby_engine"
require "../../../miniparsers/grape_route_extractor"
require "../../../miniparsers/ruby_request_extractor"

module Analyzer::Ruby
  class Grape < RubyEngine
    analyzer_for "ruby_grape"
    alias Extractor = Noir::GrapeRouteExtractor
    alias Index = Noir::RubySourceIndex
    CANDIDATE = Regex.union("class", "mount", "ActiveSupport::Concern")

    @grape_concerns = {} of String => String
    @constants = Noir::RubyConstantTable.new
    @types = {} of String => {Index::Scope, Extractor::Place?}            # class -> what it sets
    @mounts = {} of String => Array({String, Extractor::Place?})          # class -> who mounts it, and where
    @places = {"" => Extractor::Place.new} of String => Extractor::Place? # class -> where its routes are, nil when not certain

    def analyze
      include_callee = callees_needed?

      # Real Grape apps almost always share config/helpers through a custom
      # base class (`class Base < Grape::API`, then `class Users < API::Base`)
      # and aggregate sub-APIs with `mount`, declaring the global `prefix`
      # and path `version` only on the root aggregator. Gating each file on a
      # literal `Grape::API` mention therefore skipped the vast majority of
      # route files (GitLab: 148 of 157 `lib/api/*.rb` inherit from
      # `::API::Base` and never name `Grape::API`), and the recovered routes
      # would lack their `/api/v4` mount prefix. Build a cross-file index of
      # Grape classes + the prefix each one inherits through the mount graph.
      index = build_grape_index
      place_classes(collect_constants(index.classes), index.inherited)
      @grape_concerns = index.concerns
      concern_paths = index.concerns.values.to_set

      parallel_file_scan do |path|
        next unless path.ends_with?(".rb")
        next if ruby_non_production_path?(path)
        # Concern routes are drawn where they are `include`d; see below.
        next if concern_paths.includes?(path)
        content = read_file_content(path)
        next unless content.includes?("class")
        syntax = Index.parse(content)
        next unless syntax.types.any? { |type| index.classes.includes?(grape_simple_class_name(type.name)) }
        process_file(path, syntax, index, include_callee)
      end

      @result
    end

    # Cross-file Grape index: the set of classes that are (transitively) a
    # `Grape::API`, plus the prefix each class's routes inherit from the
    # aggregator(s) that `mount` it.
    record GrapeIndex,
      classes : Set(String),
      inherited : Hash(String, String),
      concerns : Hash(String, String)

    # Build the transitive closure of Grape classes and the mount-inherited
    # prefix per class. Names are reduced to their final `::` segment so
    # `::API::Base`, `API::Base` and `Base` all match `class Base < Grape::API`.
    private def build_grape_index : GrapeIndex
      edges = {} of String => String                   # child class -> super class
      grape = Set(String).new                          # classes that ARE a Grape::API
      own_base = {} of String => String                # class -> its own prefix+version
      mounts = {} of String => Array({String, String}) # mounter class -> {mounted class, mount path}
      mounted = Set(String).new                        # classes mounted by someone
      concerns = {} of String => String                # concern module -> its file
      rails_mounts = {} of String => String            # full constant -> Rails mount path
      full_names = {} of String => Set(String)         # class -> full constants it is defined as

      get_files_by_extension(".rb").each do |path|
        next if ruby_non_production_path?(path)
        content = read_file_content(path)
        next unless content.matches?(CANDIDATE)
        syntax = Index.parse(content)
        Extractor.concern_names(syntax).each { |name| concerns[name] ||= path }
        if rails_router_source?(content)
          syntax.calls.each do |call|
            mount = Extractor.mount(call) || next
            rails_mounts[mount.target] ||= mount.path
          end
          next
        end
        declarations = syntax.calls.group_by(&.scope)
        syntax.types.each do |type|
          next if type.superclass.empty?
          child = grape_simple_class_name(type.name)
          (full_names[child] ||= Set(String).new) << type.name
          if type.superclass == "Grape::API"
            grape << child
          else
            edges[child] = grape_simple_class_name(type.superclass)
          end
          prefix = version = ""
          (declarations[type.scope]? || [] of Index::Call).each do |call|
            next if call.in_method || !call.receiver.empty?
            case call.name
            when "prefix", "route_prefix"
              prefix = call.arguments.first?.try(&.value).to_s
            when "version"
              version = Extractor.version(call) || version
            when "mount"
              mount = Extractor.mount(call) || next
              target = grape_simple_class_name(mount.target)
              (mounts[child] ||= [] of {String, String}) << {target, mount.path}
              mounted << target
            end
          end
          own_base[child] = grape_join_segments(prefix, version)
        end
      end

      # Transitive Grape-ness through the inheritance chain.
      loop do
        changed = false
        edges.each do |child, parent|
          next if grape.includes?(child)
          if grape.includes?(parent)
            grape << child
            changed = true
          end
        end
        break unless changed
      end

      # A mounted class can itself inherit from a shared base.
      mounts.each do |parent, children|
        children.each { |child, _| grape << child } if grape.includes?(parent)
      end

      # Propagate prefixes down the mount graph from each root aggregator
      # (a Grape class nobody mounts). A child mounted by P inherits P's
      # prefix/version on top of P's own, and the `=> "/path"` mount paths
      # along the way. Grape puts every mount path ahead of the inherited
      # prefix (`Grape::Path#parts`: mount_path, root_prefix, version), so
      # the two are carried apart and joined in that order.
      inherited = Hash(String, String).new("")
      roots = grape.select { |c| !mounted.includes?(c) }
      visited = Set(String).new
      # A root mounted from Rails routes starts under that mount path; the
      # full constant must match, since the index keys on the last segment.
      queue = roots.map do |r|
        at = full_names[r]?.try { |fulls| rails_mounts[fulls.first]? if fulls.size == 1 }
        {r, at || "", ""}
      end
      until queue.empty?
        cls, mount_path, prefix = queue.shift
        next unless visited.add?(cls)
        inherited[cls] = grape_join_segments(mount_path, prefix)
        child_prefix = grape_join_segments(prefix, own_base[cls]? || "")
        (mounts[cls]? || [] of {String, String}).each do |child, at|
          queue << {child, grape_join_segments(mount_path, at), child_prefix}
        end
      end

      GrapeIndex.new(grape, inherited, concerns)
    end

    # Fills the table from the files of `classes`, which it returns, then by name
    # from those that define what their paths read.
    private def collect_constants(classes : Set(String)) : Array(String)
      sources = get_files_by_extension(".rb").reject { |path| ruby_non_production_path?(path) }
      wanted, searched = Set(String).new, Set(String).new
      files = sources.select do |path|
        content = read_file_content(path)
        next unless content.matches?(/\b(?:mount|included)\b/) || content.scan(/\bclass\s+([\w:]+)/).any? { |found| classes.includes?(grape_simple_class_name(found[1])) }
        syntax = Index.parse(content)
        names = syntax.calls.flat_map { |call| Extractor.constant_names(call, syntax.calls) }
        next true if names.empty?
        @constants.add(path, content, syntax)
        wanted.concat(names).concat(@constants.dependencies(syntax.scopes.map { |scope| grape_simple_class_name(scope.name) }.to_set))
      end
      10.times do
        return files if wanted.empty?
        # In slices, as a long regular expression does not compile.
        patterns = wanted.reject(&.size.>(100)).each_slice(50).map { |names| Noir::RubyConstantTable.search_pattern(names) }.to_a
        sources.each do |path|
          content = read_file_content(path)
          @constants.add(path, content, Index.parse(content)) if patterns.any? { |pattern| content.matches?(pattern) }
        end
        wanted = @constants.dependencies(searched.concat(wanted)) - searched
      end
      # Still open: a definition may be missing, so no constant is certain.
      @constants = Noir::RubyConstantTable.new
      files
    end

    # Finds where each class is served, by full name, for paths with constants.
    private def place_classes(files : Array(String), literal : Hash(String, String)) : Nil
      mounts = files.flat_map do |path|
        content = read_file_content(path)
        syntax = Index.parse(content)
        view = @constants.view(path, syntax.scopes)
        syntax.types.group_by(&.name).each do |name, types|
          @places[name] = nil if @types.has_key?(name) # another app's, or reopened
          @types[name] = {syntax.scopes[types.max_by(&.superclass.size).scope], Extractor.settings_at(name, nil, syntax.calls, view)}
        end
        Extractor.extract(syntax, view).reject(&.target.empty?).map { |entry| {entry, entry.call.scope.try { |id| syntax.scopes[id].nesting }, rails_router_source?(content)} }
      end
      mounts.each do |entry, nesting, rails|
        place = entry.place
        # A block around a mount in Rails routes is no Grape namespace: only the
        # mount path is read, as `build_grape_index` does.
        place = place.try { |known| Extractor::Place.new(mount: known.mount) } unless nesting || (rails && entry.call.ancestors.size < 2)
        name = locate_class(entry.target, nesting || [] of String)
        next (@mounts[name] ||= [] of {String, Extractor::Place?}) << {entry.call.owner, place} if name
        @types.each_key { |type| @places[type] = nil if type.ends_with?("::#{entry.target}") }
      end
      @types.each_key { |name| place_of(name, literal) }
    end

    private def locate_class(name : String, nesting : Array(String)) : String?
      (name.starts_with?("::") ? [name.lchop("::")] : nesting.map { |scope| "#{scope}::#{name}" } << name).find { |full| @types.has_key?(full) }
    end

    private def place_of(name : String, literal : Hash(String, String)) : Extractor::Place?
      return @places[name]? if @places.has_key?(name) || !@types.has_key?(name)
      @places[name] = nil # ends a cycle
      outers = (@mounts[name]? || [{"", Extractor::Place.new}]).map { |owner, place| (place_of(owner, literal) || return) + (place || return) }
      # Of several mounts, one that `build_grape_index` read well is kept.
      place = outers.find { |outer| !outer.constant && outer.parts.join('/') == literal[grape_simple_class_name(name)] } || outers.find(&.constant) || outers.first
      # A superclass hands down what it sets, but not where it is mounted.
      scope = @types[name][0]
      if parent = locate_class(scope.superclass, scope.nesting[1..])
        return if @mounts.has_key?(parent)
        place += (place_of(parent, literal) || return) + (@types[parent][1] || return)
      end
      @places[name] = place
    end

    private def resolve_grape_concern(name : String) : String?
      name = name.lchop("::")
      return @grape_concerns[name] if @grape_concerns.has_key?(name)
      found = @grape_concerns.select { |constant, _| constant.ends_with?("::#{name}") }
      found.size == 1 ? found.first_value : nil
    end

    private def grape_simple_class_name(name : String) : String
      name.lstrip(':').split("::").last
    end

    private def grape_join_segments(*segments : String) : String
      segments.flat_map { |segment| Noir::URLPath.trimmed_segments(segment) }.join("/")
    end

    private def process_file(path : String, syntax : Index, index : GrapeIndex, include_callee : Bool,
                             inherited : Array(String) = [] of String, include_sites : Array(PathInfo) = [] of PathInfo, outer : Extractor::Place? = nil) : Nil
      Extractor.extract(syntax, @constants.view(path, syntax.scopes)).each do |entry|
        call = entry.call
        owner = grape_simple_class_name(call.owner)
        next if include_sites.empty? && !index.classes.includes?(owner)
        parts = inherited.empty? ? [index.inherited[owner]] : inherited
        place = (outer || @places[call.owner]? || (Extractor::Place.new if parts.all?(&.empty?))).try { |around| entry.place.try { |inner| around + inner } }
        parts = place && place.constant ? place.parts : parts + entry.prefixes
        if call.name == "include"
          ref = call.arguments.first?.try(&.text) || next
          concern = resolve_grape_concern(ref) || next
          next if concern == path || include_sites.any?(&.path.==(concern)) || include_sites.size >= 4
          sites = include_sites + [PathInfo.new(path, call.line)]
          process_file(concern, Index.parse(read_file_content(concern)), index, include_callee, parts, sites, place)
          next
        end

        reads = Noir::RubyRequestExtractor.extract(call.body.to_s)
        entry.paths.each do |raw|
          url = build_path(parts, raw)
          names = extract_path_params(url)
          entry.methods.each do |verb|
            details = Details.new(PathInfo.new(path, call.line))
            include_sites.each { |site| details.add_path(site) }
            endpoint = Endpoint.new(url, verb, details)
            names.each { |name| endpoint.push_param(Param.new(name, "", "path")) }
            entry.declared.each do |name|
              next if names.includes?(name)
              endpoint.push_param(Param.new(name, "", declared_param_type(verb.downcase)))
            end
            reads.each { |read| push_grape_param(endpoint, Param.new(read.name, "", read.type)) }
            if include_callee
              callees = Noir::RubyCalleeExtractor.callees_for_body(call.body.to_s, path, call.body_line)
              attach_ruby_callees(endpoint, callees)
            end
            @result << endpoint
          end
        end
      end
    end

    # `params do; requires :x; end` declares the request's params; Grape reads
    # them from the query string on a bodyless verb and the body otherwise.
    private def declared_param_type(verb : String) : String
      verb.in?("get", "head", "delete") ? "query" : "json"
    end

    private def push_grape_param(endpoint : Endpoint, param : Param)
      return if param.param_type == "query" && endpoint.params.any? { |existing| existing.name == param.name && existing.param_type == "path" }
      # A `params do; requires :x; end` block already declared `:x` as a json
      # body param; a later `params[:x]` read in the handler body must not
      # re-add it as a separate `query` param. The declared type wins.
      return if param.param_type == "query" && endpoint.params.any? { |existing| existing.name == param.name && existing.param_type == "json" }
      endpoint.push_param(param)
    end

    private def build_path(prefixes : Array(String), raw : String) : String
      parts = prefixes.dup
      unless raw.empty?
        cleaned = raw.starts_with?('/') ? raw[1..] : raw
        parts << cleaned unless cleaned.empty?
      end
      joined = parts.reject(&.empty?).join("/")
      path = joined.empty? ? "/" : "/#{joined}"
      # A `#{var}` no static loop resolved never matches a request as
      # written; it is a runtime segment, like `:var`.
      path.gsub(/#\{\s*([a-zA-Z_]\w*)[^}]*\}/) { "{#{$~[1]}}" }.gsub(/:([a-zA-Z_][\w]*)/) { "{#{$~[1]}}" }
    end

    private def extract_path_params(raw : String) : Array(String)
      names = Noir::URLPath.names(raw, Noir::URLPath::COLON_IDENT)
      Noir::URLPath.each_name(raw, Noir::URLPath::BRACE_IDENT, /\*([A-Za-z_]\w*)/) do |name|
        names << name unless names.includes?(name)
      end
      names
    end
  end
end
