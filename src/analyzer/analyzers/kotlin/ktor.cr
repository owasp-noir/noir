require "../../../models/analyzer"
require "../../../miniparsers/java_route_extractor_ts"
require "../../../miniparsers/kotlin_ktor_route_extractor_ts"
require "../../../miniparsers/kotlin_parameter_extractor_ts"
require "../../engines/java_engine"
require "../../engines/kotlin_constant_index"
require "../../engines/kotlin_engine"

module Analyzer::Kotlin
  class Ktor < Analyzer
    analyzer_for "kotlin_ktor"

    private alias KtorRoutes = Noir::TreeSitterKotlinKtorRouteExtractor

    def analyze
      include_callee = callees_needed?
      kotlin_files = get_files_by_extension(".kt").select do |path|
        !KotlinEngine.test_path?(base_relative_path(path))
      end
      kotlin_sources = [] of Tuple(String, String, String)
      route_sources = [] of {String, String, String}
      local_constants_by_path = Hash(String, Hash(String, String)).new
      model_sources_by_base = Hash(String, Hash(String, Array({String, String}))).new do |hash, base|
        hash[base] = Hash(String, Array({String, String})).new do |index, name|
          index[name] = [] of {String, String}
        end
      end
      project_constants = ConstantIndex.new
      wrappers = Hash(Tuple(String, String), KtorRoutes::WrapperIndex).new { |hash, key| hash[key] = KtorRoutes::WrapperIndex.new }
      resource_sources_by_base = Hash(String, Hash(String, Array({Noir::TreeSitterKotlinKtorRouteExtractor::RawResource, String}))).new do |hash, base|
        hash[base] = Hash(String, Array({Noir::TreeSitterKotlinKtorRouteExtractor::RawResource, String})).new do |index, name|
          index[name] = [] of {Noir::TreeSitterKotlinKtorRouteExtractor::RawResource, String}
        end
      end
      kotlin_files.each do |path|
        base = configured_base_for(path)
        content = read_file_content(path)
        kotlin_sources << {path, base, content}
        local_constants = Noir::TreeSitterKotlinKtorRouteExtractor.extract_string_constants(content)
        project_constants.add(base, content, local_constants)
        resource_source, route_source, _model_source = KotlinEngine.ktor_source_roles(content) do |visible|
          index_model_source(model_sources_by_base[base], module_root_for(path, base), content, visible)
        end

        # `@Resource` classes may live in a shared module separate from
        # the route files (Ktor KMP `commonMain`), so collect them across
        # the configured base before composing type-safe-route paths.
        if resource_source
          module_root = module_root_for(path, base)
          Noir::TreeSitterKotlinKtorRouteExtractor.extract_resource_classes(content).each do |resource|
            resource_sources_by_base[base][resource.qualified_name] << {resource, module_root}
          end
        end
        if route_source
          KtorRoutes.index_wrappers(content, wrappers[{base, module_root_for(path, base)}])
          route_sources << {path, base, content}
          local_constants_by_path[path] = local_constants
        end
      end
      KotlinEngine.referenced_java_files(kotlin_sources) { |path| configured_base_for(path) }.each do |path|
        next if Analyzer::Java::JavaEngine.test_path?(base_relative_path(path))
        content = read_file_content(path)
        next unless content.matches?(Analyzer::Java::JavaEngine::JAVA_STRING_CONSTANT_RE)
        project_constants.add_qualified(configured_base_for(path), Noir::TreeSitterJavaRouteExtractor.extract_string_constants(content))
      end
      project_constants.finalize

      resource_paths_by_module = Hash(Tuple(String, String), Hash(String, Noir::TreeSitterKotlinKtorRouteExtractor::ResolvedResource)).new
      route_sources.each do |path, base, _content|
        module_root = module_root_for(path, base)
        key = {base, module_root}
        next if resource_paths_by_module.has_key?(key)
        resource_index = resource_sources_by_base[base]? || Hash(String, Array({Noir::TreeSitterKotlinKtorRouteExtractor::RawResource, String})).new
        resources = resources_for_module(resource_index, module_root)
        resource_paths_by_module[key] = Noir::TreeSitterKotlinKtorRouteExtractor.compose_resources(resources)
      end

      parsed_by_base = Hash(String, Array(MountPrefixes::Source)).new do |hash, key|
        hash[key] = [] of MountPrefixes::Source
      end
      route_sources.each do |path, base, content|
        string_constants = project_constants.constants_for(base)
        module_root = module_root_for(path, base)
        resource_paths = resource_paths_by_module[{base, module_root}]? || Hash(String, Noir::TreeSitterKotlinKtorRouteExtractor::ResolvedResource).new
        parsed_by_base[base] << MountPrefixes::Source.new(path, module_root,
          Noir::TreeSitterKotlinKtorRouteExtractor.extract_file_routes(
            content, string_constants, resource_paths,
            include_callees: include_callee, wrappers: wrappers[{base, module_root}],
            local_constants: project_constants.for_source(
              base, content, local_constants_by_path[path]? || Hash(String, String).new
            )
          ))
      end

      parsed_by_base.each do |base, files|
        prefixes = MountPrefixes.new(files)
        model_source_index = model_sources_by_base[base]? || Hash(String, Array({String, String})).new
        body_fields_by_module = files.group_by(&.module_root).to_h do |module_root, module_files|
          candidates = model_sources_for_module(model_source_index, module_root, module_files)
          {module_root, receive_type_fields(module_files, candidates)}
        end
        files.each do |source|
          source.file.routes.each_with_index do |route, index|
            prefixes.for_route(source, index).each do |prefix, guard, method|
              endpoint = build_endpoint(mounted(route, prefix, method), source.path, body_fields_by_module[source.module_root])
              endpoint.add_tag(Tag.new("auth", "Protected by #{guard}", "ktor_auth")) if guard
              @result << endpoint
            end
          end
        end
      end

      Fiber.yield
      @result
    end

    private def module_root_for(path : String, base : String) : String
      Noir::PathScope.marker_root(path, base, {"/src/main/kotlin/", "/src/"}) || File.dirname(path)
    end

    # Prefer resources declared inside the route module. A uniquely declared
    # resource from another module remains visible for shared KMP/common code;
    # duplicate external declarations are left unresolved instead of picking
    # whichever source happened to be visited first.
    private def resources_for_module(
      entries : Hash(String, Array({Noir::TreeSitterKotlinKtorRouteExtractor::RawResource, String})),
      module_root : String,
    ) : Array(Noir::TreeSitterKotlinKtorRouteExtractor::RawResource)
      selected = [] of Noir::TreeSitterKotlinKtorRouteExtractor::RawResource
      entries.each_value do |candidates|
        local = candidates.select { |_, root| root == module_root }
        if local.empty?
          roots = candidates.map(&.[1])
          roots.uniq!
          next unless roots.size == 1
          local = candidates
        end
        local.each { |resource, _root| selected << resource }
      end
      selected
    end

    # For each received DTO name, prefer declarations in the route module. A
    # single external module can provide a shared model; duplicate external
    # definitions stay unresolved so one service's fields never leak into
    # another service's request body.
    private def model_sources_for_module(
      entries : Hash(String, Array({String, String})),
      module_root : String,
      files : Array(MountPrefixes::Source),
    ) : Array(String)
      names = files.flat_map do |source|
        source.file.routes.compact_map { |route| route.body_type.try(&.model_key) }
      end.to_set
      return [] of String if names.empty?

      selected = Set(String).new
      names.each do |name|
        candidates = entries[name.split('.').last]? || [] of {String, String}
        next if candidates.empty?
        local = candidates.select { |root, _| root == module_root }
        if local.empty?
          roots = candidates.map(&.[0])
          roots.uniq!
          next unless roots.size == 1
          local = candidates
        end
        local.each { |_, content| selected << content }
      end
      selected.to_a
    end

    # Index declarations once per base. DTO names are usually sparse relative
    # to the source tree, so repeatedly scanning every model file for every
    # route module and body type wastes time and creates throwaway regex work.
    private def index_model_source(index : Hash(String, Array({String, String})), root : String, content : String, visible : String) : Nil
      declaration = /\b(?:class|object)\s+([A-Za-z_][A-Za-z0-9_]*)/
      names = Set(String).new
      visible.scan(declaration) do |match|
        names << match[1]
      end
      names.each { |name| index[name] << {root, content} }
    end

    # A route declared in `fun Route.userRoutes()` lives under every prefix
    # the function is called at: `route("/{year}") { yearBasedRoutes() }`,
    # with `yearBasedRoutes` in turn calling `userRoutes()`, serves
    # `/{year}/sign`, not `/sign`. A call inside a non-optional
    # `authenticate { }` block puts what it mounts behind that block. A call
    # whose prefix is unknown (`this@routing.userRoutes()`) counts only when
    # no call places the function; a function with no call seen, or one on
    # a call cycle, keeps the URL its own routes spell, unguarded. Functions
    # are matched by name; when one name is declared in several Gradle
    # modules, call sites in the function's own module win, so two services
    # that each mount their own `fun Route.api()` keep apart.
    # Functions with the same name in one module share call sites.
    class MountPrefixes
      # Past this many placements for one function, keep its own URL.
      MAX_PREFIXES = 1024
      # Past this many nested mounts, a function keeps its own URL.
      MAX_DEPTH = 2048

      alias Extractor = Noir::TreeSitterKotlinKtorRouteExtractor
      # Prefix, optional authentication guard, and optional HTTP method constraint.
      alias Placement = {String, String?, String?}
      # A function as resolved: its name and the module it is read from.
      alias Node = {String, String}

      record Source, path : String, module_root : String, file : Extractor::FileRoutes
      record Site, prefix : String?, caller : String?, guard : String?, module_root : String, method_constraint : String? = nil

      ROOT = [{"", nil, nil}] of Placement

      @sites = Hash(String, Array(Site)).new
      @memo = Hash(Node, Array(Placement)).new
      @modules = Hash(String, Set(String)).new
      @route_functions = Hash(Extractor::FileRoutes, Array(String?)).new
      @cyclic = Set(Node).new

      def initialize(sources : Array(Source))
        sources.each do |source|
          source.file.functions.each { |function| (@modules[function.name] ||= Set(String).new) << source.module_root }
        end
        sources.each do |source|
          file = source.file
          @route_functions[file] = MountPrefixes.innermost(function_spans(file), file.routes.map(&.byte))
          next if file.mounts.empty?
          points = file.mounts.map(&.byte)
          callers = MountPrefixes.innermost(function_spans(file), points)
          guards = MountPrefixes.innermost(file.auth_blocks.map { |block| {block.start_byte, block.end_byte, block.description} }, points)
          file.mounts.each_with_index do |mount, index|
            next unless @modules.has_key?(mount.name)
            (@sites[mount.name] ||= [] of Site) << Site.new(mount.prefix, callers[index], guards[index], source.module_root, mount.method_constraint)
          end
        end
        mark_cycles
      end

      # Placements for the `index`th route of `source`; the bare URL outside
      # any `Route.` function.
      def for_route(source : Source, index : Int32) : Array(Placement)
        return ROOT unless name = @route_functions[source.file][index]?
        verb = source.file.routes[index].verb
        resolved = resolve({name, source.module_root})
        return resolved if verb == "ANY" || resolved.none? { |placement| placement[2] }
        placements = [] of Placement
        resolved.each do |prefix, guard, method|
          next if method && verb != method
          placements << {prefix, guard, method || verb}
        end
        merge(placements)
      end

      private def function_spans(file : Extractor::FileRoutes) : Array({Int32, Int32, String})
        file.functions.map { |function| {function.start_byte, function.end_byte, function.name} }
      end

      # The innermost span (start inclusive, end exclusive) holding each
      # point, for spans that nest, in one sweep over both sorted lists.
      def self.innermost(spans : Array({Int32, Int32, String}), points : Array(Int32)) : Array(String?)
        result = Array(String?).new(points.size, nil)
        return result if spans.empty?
        sorted = spans.sort_by { |span| {span[0], -span[1]} }
        stack = [] of {Int32, Int32, String}
        next_span = 0
        (0...points.size).to_a.sort_by! { |index| points[index] }.each do |index|
          point = points[index]
          while next_span < sorted.size && sorted[next_span][0] <= point
            span = sorted[next_span]
            while (top = stack.last?) && top[1] <= span[0]
              stack.pop
            end
            stack << span
            next_span += 1
          end
          while (top = stack.last?) && top[1] <= point
            stack.pop
          end
          result[index] = stack.last?.try(&.[2])
        end
        result
      end

      # The call sites that place `node`, after the module and
      # placed-over-unplaced narrowing.
      @narrowed_sites = Hash(Node, Array(Site)).new

      private def sites_for(node : Node) : Array(Site)
        @narrowed_sites[node] ||= narrow_sites(node)
      end

      private def narrow_sites(node : Node) : Array(Site)
        name, module_root = node
        sites = @sites[name]? || [] of Site
        if @modules[name].size > 1
          local = sites.select { |site| site.module_root == module_root }
          sites = local unless local.empty?
        end
        placed = sites.reject { |site| site.prefix.nil? }
        placed.empty? ? sites : placed
      end

      private def caller_node(site : Site) : Node?
        site.caller.try { |caller| {caller, site.module_root} }
      end

      # Tarjan's strongly connected components over caller edges, once: a
      # function on a cycle (a component of several, or one calling itself)
      # keeps its own URL, so `resolve` below walks a DAG and memoises it all.
      # Both walks keep their own stacks: a call chain tens of thousands of
      # functions deep must not overflow the fiber stack.
      private def mark_cycles
        index = Hash(Node, Int32).new
        low = Hash(Node, Int32).new
        stack = [] of Node
        on_stack = Set(Node).new
        @modules.each do |name, roots|
          roots.each do |root|
            start = {name, root}
            next if index.has_key?(start)
            work = [{start, 0}]
            index[start] = low[start] = index.size
            stack << start
            on_stack << start
            while frame = work.last?
              node, next_caller = frame
              callers = callers_of(node)
              if next_caller < callers.size
                work[-1] = {node, next_caller + 1}
                caller = callers[next_caller]
                if !index.has_key?(caller)
                  index[caller] = low[caller] = index.size
                  stack << caller
                  on_stack << caller
                  work << {caller, 0}
                elsif on_stack.includes?(caller)
                  low[node] = {low[node], index[caller]}.min
                end
                next
              end

              work.pop
              if parent = work.last?
                low[parent[0]] = {low[parent[0]], low[node]}.min
              end
              next unless low[node] == index[node]
              component = [] of Node
              loop do
                member = stack.pop
                on_stack.delete(member)
                component << member
                break if member == node
              end
              @cyclic.concat(component) if component.size > 1 || callers.includes?(node)
            end
          end
        end
      end

      @callers = Hash(Node, Array(Node)).new
      @depth = Hash(Node, Int32).new

      private def callers_of(node : Node) : Array(Node)
        @callers[node] ||= sites_for(node).compact_map { |site| caller_node(site) }
      end

      # Post-order over the caller DAG: a function is placed once every caller
      # it is placed through is.
      private def resolve(node : Node) : Array(Placement)
        if cached = @memo[node]?
          return cached
        end
        work = [node]
        while current = work.last?
          if @memo.has_key?(current)
            work.pop
            next
          end
          if @cyclic.includes?(current) || sites_for(current).empty?
            @memo[current] = ROOT
            work.pop
            next
          end
          pending = callers_of(current).reject { |caller| @memo.has_key?(caller) }
          unless pending.empty?
            work.concat(pending)
            next
          end

          depth = callers_of(current).max_of? { |caller| @depth[caller]? || 0 } || 0
          if depth >= MAX_DEPTH
            # Past the cap a chain keeps its own URLs rather than growing ever
            # longer ones (each level copies the prefix above it).
            @depth[current] = MAX_DEPTH
            @memo[current] = ROOT
            work.pop
            next
          end

          found = [] of Placement
          sites_for(current).each do |site|
            unless prefix = site.prefix
              found << {"", nil, site.method_constraint}
              next
            end
            outer = (caller = caller_node(site)) ? @memo[caller] : ROOT
            outer.each do |head, guard, method|
              next if method && site.method_constraint && method != site.method_constraint
              found << {join(head, prefix), guard || site.guard, method || site.method_constraint}
            end
          end
          @depth[current] = depth + 1
          @memo[current] = merge(found)
          work.pop
        end
        @memo[node]
      end

      # Keep distinct method placements apart. Within one method and prefix,
      # an open call site keeps the endpoint open even if another is guarded.
      private def merge(found : Array(Placement)) : Array(Placement)
        merged = Hash({String, String?}, String?).new
        found.each do |prefix, guard, method|
          key = {prefix, method}
          merged[key] = merged.has_key?(key) ? (merged[key] && guard) : guard
        end
        return ROOT if merged.size > MAX_PREFIXES
        merged.map { |(prefix, method), guard| {prefix, guard, method} }
      end

      def self.join(head : String, tail : String) : String
        return tail if head.empty?
        return head if tail.empty? || tail == "/"
        Extractor.route_scope_join(head, tail)
      end

      private def join(head : String, tail : String) : String
        self.class.join(head, tail)
      end
    end

    # Resolve models within the configured base. A name with conflicting
    # declarations maps to nil so the route keeps its body fallback.
    private def receive_type_fields(files : Array(MountPrefixes::Source),
                                    model_sources : Array(String)) : Hash(String, Array(String)?)
      found = Hash(String, Array(String)?).new
      names = files.flat_map do |source|
        source.file.routes.compact_map { |route| route.body_type.try(&.model_key) }
      end.to_set
      return found if names.empty?

      leaves = names.map { |name| Regex.escape(name.split('.').last) }.uniq!
      declares = /\b(?:class|object)\s+(?:#{leaves.join('|')})\b/
      model_sources.each do |content|
        next unless content.matches?(declares)

        Noir::TreeSitterKotlinParameterExtractor.each_class_fields(content) do |keys, fields|
          json_names = fields.reject(&.json_ignored?).map(&.json_name).uniq!
          keys.each do |key|
            next unless names.includes?(key)
            if found.has_key?(key)
              found[key] = nil unless found[key].try(&.to_set) == json_names.to_set
            else
              found[key] = json_names
            end
          end
        end
      end
      found
    end

    private def mounted(route : Noir::TreeSitterKotlinKtorRouteExtractor::Route, prefix : String, method : String? = nil) : Noir::TreeSitterKotlinKtorRouteExtractor::Route
      return route if prefix.empty? && (method.nil? || method == route.verb)
      path = prefix.empty? ? route.path : MountPrefixes.join(prefix, route.path)
      route.with_path(path, method || route.verb)
    end

    # The parameter name inside one Ktor placeholder. Ktor spells the
    # tailcard as `{name...}` and the optional as `{name?}`, but the
    # handler still reads `call.parameters["name"]` — the decoration
    # describes the segment, not the parameter. Emitting the raw body
    # produced params literally named `segments...` and `name?`, which
    # no probe or spec fill could ever match. `{...}` is the anonymous
    # tailcard and names nothing.
    private def ktor_path_param_name(body : String) : String?
      name = body.rchop("...").rchop("?")
      name.empty? ? nil : name
    end

    private def build_endpoint(route : Noir::TreeSitterKotlinKtorRouteExtractor::Route, path : String,
                               body_fields : Hash(String, Array(String)?)) : Endpoint
      details = Details.new(PathInfo.new(path, route.line + 1))
      params = [] of Param
      path_param_names = Set(String).new

      # Path placeholders (`{id}`) — emit one path-typed param per
      # placeholder. The optimizer also synthesises these from the
      # URL string, but emitting here keeps parity with the legacy
      # analyzer.
      route.path.scan(/\{([^}]+)\}/) do |match|
        name = ktor_path_param_name(match[1])
        next unless name
        path_param_names << name
        params << Param.new(name, "", "path")
      end

      if (key = route.body_type.try(&.model_key)) && (fields = body_fields[key]?) && !fields.empty?
        fields.each { |name| params << Param.new(name, "", "json") }
      elsif rt = route.receive_type
        params << Param.new("body", rt, "json")
      elsif route.has_body?
        params << Param.new("body", "", "json")
      end

      route.query_params.each do |name|
        next if path_param_names.includes?(name)
        params << Param.new(name, "", "query")
      end

      route.header_params.each do |name|
        params << Param.new(name, "", "header")
      end

      route.form_params.each do |name|
        params << Param.new(name, "", "form")
      end

      route.cookie_params.each do |name|
        params << Param.new(name, "", "cookie")
      end

      endpoint = Endpoint.new(route.path, route.verb, params, details)

      # 1-hop callees out of the handler lambda body. The Route
      # extractor doesn't know the file path it came from, so attach
      # it here.
      route.callees.each do |entry|
        name, line = entry
        endpoint.push_callee(Callee.new(name, path: path, line: line))
      end

      endpoint
    end
  end
end
