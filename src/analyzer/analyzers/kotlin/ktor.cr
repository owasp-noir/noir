require "../../../models/analyzer"
require "../../../miniparsers/kotlin_ktor_route_extractor_ts"
require "../../../miniparsers/kotlin_parameter_extractor_ts"
require "../../engines/kotlin_engine"

module Analyzer::Kotlin
  class Ktor < Analyzer
    analyzer_for "kotlin_ktor"

    def analyze
      include_callee = callees_needed?
      kotlin_files = get_files_by_extension(".kt").select do |path|
        !KotlinEngine.test_path?(base_relative_path(path))
      end
      route_sources = [] of {String, String, String}
      model_sources_by_base = Hash(String, Array(String)).new { |hash, base| hash[base] = [] of String }
      string_constant_candidates_by_base = Hash(String, Hash(String, Set(String))).new
      package_constant_candidates_by_base = Hash(String, Hash(String, Hash(String, Set(String)))).new
      raw_resources_by_base = Hash(String, Array(Noir::TreeSitterKotlinKtorRouteExtractor::RawResource)).new do |hash, key|
        hash[key] = [] of Noir::TreeSitterKotlinKtorRouteExtractor::RawResource
      end
      kotlin_files.each do |path|
        base = configured_base_for(path)
        content = read_file_content(path)
        package = content.match(KOTLIN_PACKAGE_RE).try(&.[1]) || ""
        package_prefix = package.empty? ? "" : "#{package}."
        Noir::TreeSitterKotlinKtorRouteExtractor.extract_string_constants(content).each do |name, value|
          next unless fully_qualified_constant?(name)

          constants = string_constant_candidates_by_base[base] ||= Hash(String, Set(String)).new
          add_string_constant_candidate(constants, name, value)

          next unless name.starts_with?(package_prefix)

          relative_name = name[package_prefix.bytesize..]
          packages = package_constant_candidates_by_base[base] ||= Hash(String, Hash(String, Set(String))).new
          package_constants = packages[package] ||= Hash(String, Set(String)).new
          add_string_constant_candidate(package_constants, relative_name, value)
        end

        # `@Resource` classes may live in a shared module separate from
        # the route files (Ktor KMP `commonMain`), so collect them across
        # the whole configured base before composing type-safe-route paths.
        if content.includes?("@Resource")
          raw_resources_by_base[base].concat(Noir::TreeSitterKotlinKtorRouteExtractor.extract_resource_classes(content))
        end
        route_sources << {path, base, content} if potential_ktor_route_file?(content)
        # The later model lookup only matches class/object declarations.
        model_sources_by_base[base] << content if content.includes?("class") || content.includes?("object")
      end

      string_constants_by_base = resolved_constant_candidates(string_constant_candidates_by_base)
      package_constants_by_base = resolved_package_constant_candidates(package_constant_candidates_by_base, string_constants_by_base)
      constant_owners_by_base = string_constants_by_base.to_h do |base, constants|
        {base, constant_owners(constants)}
      end

      resource_paths_by_base = Hash(String, Hash(String, Noir::TreeSitterKotlinKtorRouteExtractor::ResolvedResource)).new
      raw_resources_by_base.each do |base, raw_resources|
        resource_paths_by_base[base] = Noir::TreeSitterKotlinKtorRouteExtractor.compose_resources(raw_resources)
      end

      parsed_by_base = Hash(String, Array(MountPrefixes::Source)).new do |hash, key|
        hash[key] = [] of MountPrefixes::Source
      end
      route_sources.each do |path, base, content|
        string_constants = string_constants_by_base[base]? || Hash(String, String).new
        resource_paths = resource_paths_by_base[base]? || Hash(String, Noir::TreeSitterKotlinKtorRouteExtractor::ResolvedResource).new
        owners = constant_owners_by_base[base]? || Hash(String, Hash(String, String)).new
        package_constants = package_constants_by_base[base]? || Hash(String, Hash(String, String)).new
        module_root = Noir::PathScope.marker_root(path, base, {"/src/main/kotlin/", "/src/"}) || File.dirname(path)
        parsed_by_base[base] << MountPrefixes::Source.new(path, module_root,
          Noir::TreeSitterKotlinKtorRouteExtractor.extract_file_routes(
            content, string_constants, resource_paths,
            include_callees: include_callee,
            local_constants: route_string_constants(content, string_constants, owners, package_constants)
          ))
      end

      parsed_by_base.each do |base, files|
        prefixes = MountPrefixes.new(files)
        body_fields = receive_type_fields(files, model_sources_by_base[base]? || [] of String)
        files.each do |source|
          source.file.routes.each_with_index do |route, index|
            prefixes.for_route(source, index).each do |prefix, guard|
              endpoint = build_endpoint(mounted(route, prefix), source.path, body_fields)
              endpoint.add_tag(Tag.new("auth", "Protected by #{guard}", "ktor_auth")) if guard
              @result << endpoint
            end
          end
        end
      end

      Fiber.yield
      @result
    end

    # One precompiled `Regex.union` scan (PCRE2 JIT, auto-escapes each
    # literal) replaces the three OR-ed `String#includes?` passes over the
    # same buffer — this gate runs once per Kotlin file in the scan.
    POTENTIAL_KTOR_ROUTE_RE = Regex.union("routing", "io.ktor.server.routing", "Route.")
    KOTLIN_PACKAGE_RE       = /^[ \t]*package[ \t]+([\w.]+)/m
    KOTLIN_IMPORT_RE        = /^[ \t]*import[ \t]+([\w.]+)(\*)?(?:[ \t]+as[ \t]+(\w+))?/m
    KOTLIN_IDENTIFIER_RE    = /\b[A-Za-z_][A-Za-z0-9_]*/

    private def add_string_constant_candidate(target : Hash(String, Set(String)), name : String, value : String)
      (target[name] ||= Set(String).new) << value
    end

    private def resolved_constant_candidates(candidates_by_base : Hash(String, Hash(String, Set(String)))) : Hash(String, Hash(String, String))
      result = Hash(String, Hash(String, String)).new
      candidates_by_base.each do |base, candidates|
        constants = Hash(String, String).new
        candidates.each do |name, values|
          constants[name] = values.first if values.size == 1
        end
        result[base] = Noir::TreeSitterKotlinRouteExtractor.expand_constant_interpolations(constants)
      end
      result
    end

    private def resolved_package_constant_candidates(candidates_by_base : Hash(String, Hash(String, Hash(String, Set(String)))),
                                                     string_constants_by_base : Hash(String, Hash(String, String))) : Hash(String, Hash(String, Hash(String, String)))
      result = Hash(String, Hash(String, Hash(String, String))).new
      candidates_by_base.each do |base, packages|
        project_constants = string_constants_by_base[base]?
        resolved_packages = Hash(String, Hash(String, String)).new
        packages.each do |package, candidates|
          constants = Hash(String, String).new
          candidates.each do |name, values|
            constants[name] = values.first if values.size == 1
          end
          resolved_packages[package] = Noir::TreeSitterKotlinRouteExtractor.expand_constant_interpolations(constants, project_constants)
        end
        result[base] = resolved_packages
      end
      result
    end

    private def constant_owners(constants : Hash(String, String)) : Hash(String, Hash(String, String))
      owners = Hash(String, Hash(String, String)).new
      constants.each do |qualified, value|
        next unless dot = qualified.rindex('.')
        owner = qualified[...dot]
        name = qualified[(dot + 1)..]
        (owners[owner] ||= Hash(String, String).new)[name] ||= value
      end
      owners
    end

    # Constants visible to a Ktor source: declarations in its package,
    # explicitly imported constants/objects and wildcard imports. Bare names
    # stay file-scoped so unrelated projects cannot win by iteration order.
    private def route_string_constants(source : String,
                                       project_constants : Hash(String, String),
                                       owners : Hash(String, Hash(String, String)),
                                       package_constants : Hash(String, Hash(String, String))) : Hash(String, String)
      local = Noir::TreeSitterKotlinKtorRouteExtractor.extract_string_constants(source)
      scopes = [] of Hash(String, String)

      source.scan(KOTLIN_IMPORT_RE) do |match|
        qualified = match[1]
        if match[2]?
          owner = qualified.ends_with?('.') ? qualified.rchop('.') : qualified
          owners[owner]?.try { |scope| scopes << scope }
          next
        end

        dot = qualified.rindex('.')
        next unless dot
        alias_name = match[3]? || qualified[(dot + 1)..]
        if value = project_constants[qualified]?
          local[alias_name] ||= value
        elsif scope = owners[qualified]?
          scope.each { |name, constant_value| local["#{alias_name}.#{name}"] ||= constant_value }
        end
      end

      if package = source.match(KOTLIN_PACKAGE_RE).try(&.[1])
        if constants = package_constants[package]?
          constants.each { |name, value| local[name] ||= value }
          scopes.unshift(constants)
        end
      elsif constants = package_constants[""]?
        constants.each { |name, value| local[name] ||= value }
        scopes.unshift(constants)
      end

      unless scopes.empty?
        identifiers = Set(String).new
        source.scan(KOTLIN_IDENTIFIER_RE) { |match| identifiers << match[0] }
        identifiers.each do |name|
          next if local.has_key?(name)
          scopes.each do |scope|
            if value = scope[name]?
              local[name] = value
              break
            end
          end
        end
      end

      Noir::TreeSitterKotlinRouteExtractor.expand_constant_interpolations(local, project_constants)
    end

    private def potential_ktor_route_file?(content : String) : Bool
      content.matches?(POTENTIAL_KTOR_ROUTE_RE)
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
      # A prefix and the authenticate block it is mounted behind, if any.
      alias Placement = {String, String?}
      # A function as resolved: its name and the module it is read from.
      alias Node = {String, String}

      record Source, path : String, module_root : String, file : Extractor::FileRoutes
      record Site, prefix : String?, caller : String?, guard : String?, module_root : String

      ROOT = [{"", nil}] of Placement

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
            (@sites[mount.name] ||= [] of Site) << Site.new(mount.prefix, callers[index], guards[index], source.module_root)
          end
        end
        mark_cycles
      end

      # Placements for the `index`th route of `source`; the bare URL outside
      # any `Route.` function.
      def for_route(source : Source, index : Int32) : Array(Placement)
        return ROOT unless name = @route_functions[source.file][index]?
        resolve({name, source.module_root})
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
              found << {"", nil}
              next
            end
            outer = (caller = caller_node(site)) ? @memo[caller] : ROOT
            outer.each { |head, guard| found << {join(head, prefix), guard || site.guard} }
          end
          @depth[current] = depth + 1
          @memo[current] = merge(found)
          work.pop
        end
        @memo[node]
      end

      # One placement per prefix; served open by any call site, it is open.
      private def merge(found : Array(Placement)) : Array(Placement)
        merged = Hash(String, String?).new
        found.each do |prefix, guard|
          merged[prefix] = merged.has_key?(prefix) ? (merged[prefix] && guard) : guard
        end
        merged.size > MAX_PREFIXES ? ROOT : merged.to_a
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

    private def mounted(route : Noir::TreeSitterKotlinKtorRouteExtractor::Route, prefix : String) : Noir::TreeSitterKotlinKtorRouteExtractor::Route
      prefix.empty? ? route : route.with_path(MountPrefixes.join(prefix, route.path))
    end

    # `Routes.ITEM` or `com.example.Routes.ITEM`; a bare name collides
    # across files too often to share.
    private def fully_qualified_constant?(name : String) : Bool
      name.includes?('.')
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
