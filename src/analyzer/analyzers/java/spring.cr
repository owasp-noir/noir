require "../../../models/analyzer"
require "../../engines/spring_annotation_support"
require "../../../miniparsers/java_route_extractor_ts"
require "../../../miniparsers/java_parameter_extractor_ts"
require "../../../miniparsers/java_callee_extractor"
require "../../../miniparsers/spring_path_prefix_extractor_ts"
require "../../../miniparsers/java_loop_binding_ts"
require "../../../miniparsers/java_router_composition"
require "../../../miniparsers/java_router_handlers"
require "../../../miniparsers/java_router_predicates"
require "../../../utils/js_literal_scanner"
require "../../../utils/spring_property_path"
require "../../engines/java_engine"
require "../../../utils/path_scope"
require "../../../utils/url_path"
require "../../../utils/top_level_split"
require "yaml"

module Analyzer::Java
  class Spring < Analyzer
    analyzer_for "java_spring"

    include JavaEngine
    include Analyzer::Java::SpringAnnotationSupport

    # Comment removal preserves the keywords but can introduce whitespace
    # between them and the opening parenthesis. Check syntax only afterwards.
    ROUTER_KEYWORDS = Regex.union("route", "nest", "andRoute", "andNest")

    private record RouteSource, path : String, project_root : String, annotated : Bool, security : Bool

    REGEX_ROUTER_CODE_BLOCK = /route\(\)?.*?\);/m
    # Where a router statement starts: `route(` / `route()` and the
    # `RouterFunctions.nest(path(...), route()...)` form, whose prefix sits
    # before the `route(`.
    ROUTER_BLOCK_START_RE = /(?<![\w$])(?:route|nest|andRoute|andNest)\s*\(/
    # Do not consume route() itself: its builder can span several statements.
    REGEX_ROUTE_CALL    = /(?<![\w$])(?:andRoute|route)\s*\((?=\s*(?:\(\s*)*(?:new\s+)?(?:[\w$]+\s*\.\s*)*[\w$]+\s*[(,])|\.\s*(GET|POST|DELETE|PUT|PATCH|HEAD|OPTIONS)\s*\(/
    ROUTER_PREDICATE_RE = /(?<![\w$])(?:methods?|path|GET|POST|DELETE|PUT|PATCH|HEAD|OPTIONS)\s*\(/

    SPRING_WEB_BIND_PACKAGE      = "org.springframework.web.bind.annotation."
    FEIGN_CLIENT_PACKAGE         = "org.springframework.cloud.openfeign.FeignClient"
    SPRING_HTTP_EXCHANGE_PACKAGE = "org.springframework.web.service.annotation."

    # Every `content.includes?(...)` below used to be its own Rabin-Karp
    # pass over the whole file. This analyzer asks ~30 such questions per
    # `.java` file across three walks, and on a monorepo the overwhelming
    # majority of files answer "no" to all of them. One precompiled
    # `Regex.union` (PCRE2 JIT, via `content_matches?`) is the same
    # predicate in a single pass — see the note on `Analyzer#content_matches?`.
    WEBSOCKET_BINDING_RE = Regex.union(
      "org.springframework.web.socket.config.annotation",
      "WebSocketMessageBrokerConfigurer",
      "@EnableWebSocketMessageBroker",
    )
    MESSAGE_MAPPING_BINDING_RE = Regex.union(
      "org.springframework.messaging.handler.annotation",
      "@MessageMapping",
      "@SubscribeMapping",
    )
    RESOURCE_HANDLER_BINDING_RE = Regex.union("ResourceHandlerRegistry", "addResourceHandler")

    # The OR of every marker the annotation branch keys off. A file that
    # misses this cannot set any of the individual flags, so the per-flag
    # scans only run for the handful of files that get past it.
    ANY_BINDING_RE = Regex.union(
      SPRING_WEB_BIND_PACKAGE, "@Controller", "org.springframework.stereotype.Controller",
      FEIGN_CLIENT_PACKAGE, "@FeignClient",
      SPRING_HTTP_EXCHANGE_PACKAGE,
      "@HttpExchange", "@GetExchange", "@PostExchange",
      "@PutExchange", "@PatchExchange", "@DeleteExchange",
      "RouteLocatorBuilder", "PredicateSpec", "org.springframework.cloud.gateway",
      "org.springframework.web.socket.config.annotation",
      "WebSocketMessageBrokerConfigurer", "@EnableWebSocketMessageBroker",
      "org.springframework.messaging.handler.annotation",
      "@MessageMapping", "@SubscribeMapping",
      "ResourceHandlerRegistry", "addResourceHandler",
    )

    # A composed annotation can import only another project annotation
    # and have no Spring import of its own.
    STOMP_PREFIX_RE           = Regex.union("setApplicationDestinationPrefixes")
    META_ANNOTATION_RE        = Regex.union("@interface")
    PATH_PREFIX_RE            = Regex.union("addPathPrefix")
    SPRING_INDEX_PRESCREEN_RE = Regex.union("setApplicationDestinationPrefixes", "@interface", "addPathPrefix")
    INJECTED_META_RE          = Regex.union(Noir::TreeSitterJavaParameterExtractor::INJECTED_PARAM_ANNOTATIONS.map { |name| "@#{name}" })
    # `implements Formatter<PetType>` / `Converter<String, PetType>`: the target type.
    CONVERTER_TARGET_RE = /\b(?:Formatter|Converter)\s*<\s*(?:[\w.]+\s*,\s*)?(?:[\w]+\.)*(\w+)\s*>/
    # `collect_interface_route_index` gates.
    INTERFACE_OR_ABSTRACT_RE  = Regex.union("interface", "abstract")
    INTERFACE_ROUTE_MARKER_RE = Regex.union(
      SPRING_WEB_BIND_PACKAGE,
      SPRING_HTTP_EXCHANGE_PACKAGE,
      "@HttpExchange", "@GetExchange", "@PostExchange",
      "@PutExchange", "@PatchExchange", "@DeleteExchange",
      "@RequestMapping", "@GetMapping", "@PostMapping",
    )

    alias SpringBinder = Noir::TreeSitterJavaParameterExtractor::BinderRule
    alias SpringRouteMapping = Noir::TreeSitterJavaRouteExtractor::ClassMapping
    alias SpringRoute = Noir::TreeSitterJavaRouteExtractor::Route
    alias PackageScopeKey = Tuple(String, String)

    private struct SpringMappingIndex
      getter names = Set(String).new
      getter by_package : Hash(PackageScopeKey, Hash(String, SpringRouteMapping))
      getter by_fqcn : Hash(PackageScopeKey, SpringRouteMapping)

      def initialize
        @by_package = Hash(PackageScopeKey, Hash(String, SpringRouteMapping)).new
        @by_fqcn = Hash(PackageScopeKey, SpringRouteMapping).new
      end

      # Each mapping is filed under its module (`project_root`) and under the
      # configured scan base (`scope_base`), so a controller can use a
      # meta-annotation declared in a sibling Maven/Gradle module. The
      # module's own declaration wins (see `visible_spring_mappings`).
      def add(project_root : String, scope_base : String, package_name : String, annotation_name : String, mapping : SpringRouteMapping)
        @names << annotation_name
        {project_root, "base:#{scope_base}"}.each do |scope|
          package_mappings = @by_package[{scope, package_name}] ||= Hash(String, SpringRouteMapping).new
          package_mappings[annotation_name] ||= mapping

          unless package_name.empty?
            @by_fqcn[{scope, "#{package_name}.#{annotation_name}"}] ||= mapping
          end
        end
      end
    end

    private struct SpringInterfaceRouteEntry
      getter route : SpringRoute
      getter path : String
      getter source : String

      getter types : Array(String)
      getter bindings : Hash(String, String)?
      property handler_row : Int32?
      property handler_byte : UInt32?

      def initialize(@route, @path, @source, @types, @bindings = nil, @handler_row = nil, @handler_byte = nil)
      end

      def specialize(bindings : Hash(String, String)?, imports : Array(String))
        types = Noir::TreeSitterJavaRouteExtractor.erased_types(@types, bindings, imports)
        SpringInterfaceRouteEntry.new(@route, @path, @source, types, bindings)
      end

      # The closest type annotation replaces the entire inherited one.
      # Combine it with the method mapping before inferring parameter
      # formats, which depend on the effective HTTP verb.
      def bind(mapping : SpringRouteMapping?, &)
        unless mapping
          yield self
          return
        end
        paths = mapping.paths.empty? ? [""] : mapping.paths
        verbs = mapping.verbs
        verbs = (verbs + [@route.verb]).uniq! if verbs.empty? || @route.verb != "ANY"
        params = mapping.params + @route.params
        params.uniq! { |param| {param.name, param.param_type, param.value} }
        paths.each do |prefix|
          path = Noir::TreeSitterJavaRouteExtractor.combine_paths(prefix, @route.path)
          verbs.each do |verb|
            bound = SpringRoute.new(verb, path, @route.class_name, @route.method_name, @route.line, params,
              @route.signature_line, mapping.prefix_unresolved? || @route.prefix_unresolved?, @route.declaration_byte)
            yield SpringInterfaceRouteEntry.new(bound, @path, @source, @types, @bindings, @handler_row, @handler_byte)
          end
        end
      end
    end

    private struct SpringContract
      getter name : String
      getter package_name : String
      getter imports : Array(String)
      getter declaration : Noir::TreeSitterJavaRouteExtractor::Contract
      getter entries : Array(SpringInterfaceRouteEntry)

      def initialize(@name, @package_name, @imports, @declaration, @entries)
      end
    end

    # A parent is resolved in the package and imports of the file that
    # names it. Never carry the controller's imports into a parent file.
    private class SpringInterfaceRouteIndex
      @contracts = Hash(PackageScopeKey, SpringContract).new

      def add(project_root : String, contract : SpringContract)
        @contracts[{project_root, contract.name}] = contract
      end

      private def lookup(project_root, package_name, imports, owner, name) : SpringContract?
        # Enclosing types take precedence over an import or a top-level
        # contract with the same simple name.
        scope = owner.rpartition('.')[0]
        until scope.empty? || scope == package_name
          if contract = @contracts[{project_root, "#{scope}.#{name}"}]?
            return contract
          end
          scope = scope.rpartition('.')[0]
        end
        if name.includes?('.')
          if contract = @contracts[{project_root, name}]?
            return contract
          end
          outer, _, rest = name.partition('.')
          if imported = imports.find(&.ends_with?(".#{outer}"))
            return @contracts[{project_root, "#{imported}.#{rest}"}]?
          end
        elsif explicit = imports.find(&.ends_with?(".#{name}"))
          return @contracts[{project_root, explicit}]?
        end
        local = package_name.empty? ? name : "#{package_name}.#{name}"
        if contract = @contracts[{project_root, local}]?
          return contract
        end
        imports.each do |imp|
          next unless imp.ends_with?(".*")
          if contract = @contracts[{project_root, imp.rchop('*') + name}]?
            return contract
          end
        end
        nil
      end

      # Visit each type once, nearest declarations first. A diamond must
      # not duplicate a route, and malformed cycles must terminate.
      def resolve(project_root, package_name, imports, implementation)
        entries = [] of SpringInterfaceRouteEntry
        mapping = implementation.mapping
        queue = Deque(Tuple(SpringContract, Hash(String, String)?)).new
        seen = Set(String).new
        selected = Hash(Tuple(String, Array(String)), Tuple(String, UInt32?)).new
        owner = package_name.empty? ? implementation.scoped_name : "#{package_name}.#{implementation.scoped_name}"
        enqueue(queue, seen, project_root, package_name, imports, owner, implementation.parents, nil)
        while item = queue.shift?
          contract, bindings = item
          mapping ||= contract.declaration.mapping
          contract.entries.each do |entry|
            bound = entry.specialize(bindings, contract.imports)
            key = {bound.route.method_name, bound.types}
            # Retain every verb/path on the winning declaration.
            origin = {contract.name, bound.route.declaration_byte}
            selected[key] ||= origin
            entries << bound if selected[key] == origin
          end
          enqueue(queue, seen, project_root, contract.package_name, contract.imports, contract.name, contract.declaration.parents, bindings)
        end
        {mapping, entries}
      end

      private def enqueue(queue, seen, root, package_name, imports, owner, parents, bindings)
        parents.each do |ref|
          parent = lookup(root, package_name, imports, owner, ref.name) || next
          next unless seen.add?(parent.name)
          variables = parent.declaration.parameters
          resolved = nil
          if !variables.empty? && variables.size == ref.arguments.size
            resolved = Hash(String, String).new
            variables.each_with_index do |name, i|
              resolved[name] = Noir::TreeSitterJavaRouteExtractor.specialize(ref.arguments[i], bindings)
            end
          end
          queue << {parent, resolved}
        end
      end
    end

    def analyze
      include_callee = callees_needed?
      dto_builder = Noir::TreeSitterJavaDtoIndex.new

      # `.java` from the extension index, tests dropped once. Previous
      # shape walked the whole monorepo `file_map` four times (path
      # configs, STOMP prefixes, meta annotations, interface routes)
      # before the main route pass — each pass re-reading and often
      # re-parsing the same files. Indexes are now built in at most two
      # content walks over the Java source set only; webflux /
      # servlet paths come from `spring_path_config` (application.yml
      # / .properties under each project root).
      java_files = get_files_by_extension(".java").reject { |path| JavaEngine.test_path?(base_relative_path(path)) }
      routers = {} of String => Noir::JavaRouterComposition
      route_sources, path_configs, spring_property_maps, stomp_prefixes, meta_annotation_index, interface_route_index, injected_annotation_index, converted_type_index, advice_binders, path_prefix_rules =
        build_spring_indexes(java_files, routers)
      routers.each_value { |index| index_router_composition(index) }
      routers.reject! { |_, index| index.empty? }
      # Class facts for `addPathPrefix` predicates, read only when a rule exists.
      prefix_types = Noir::SpringPathPrefix::TypeIndex.new
      unless path_prefix_rules.empty?
        java_files.each do |path|
          content = read_file_content(path)
          Noir::TreeSitter.parse_java(content) { |root| prefix_types.add(path, root, content) }
        end
      end

      route_sources.each do |source|
        path = source.path
        project_root = source.project_root
        path_config = path_configs[project_root]
        spring_properties = spring_property_maps[project_root]
        configured_base_path = path_config.web_base_path
        content = read_file_content(path)
        @result.concat(spring_security_endpoints(path, path_config.filter_base_path, content)) if source.security

        if source.annotated
          stomp_application_prefixes = stomp_prefixes[project_root]? || [""]
          prefix_rules = path_prefix_rules[project_root]? || [] of Noir::SpringPathPrefix::Rule
          injected_annotations = injected_annotation_index[project_root]?
          resolver_bound, injected_types = resolver_supplied(path)
          injected_annotations = (injected_annotations || Set(String).new) | resolver_bound unless resolver_bound.empty?
          converted_types = converted_type_index[project_root]?
          has_websocket_bindings = content_matches?(content, WEBSOCKET_BINDING_RE)
          has_message_mapping_bindings = content_matches?(content, MESSAGE_MAPPING_BINDING_RE)
          has_resource_handler_bindings = content_matches?(content, RESOURCE_HANDLER_BINDING_RE)

          # Single tree-sitter parse for the whole file — every
          # extraction below pulls from the same root so a
          # controller with N routes pays for 1 parse instead of
          # the previous 4 + 2N. The DTO index, FeignClient
          # detection, route discovery, consumes lookup, and
          # parameter walks all consume `root`.
          Noir::TreeSitter.parse_java(content) do |root|
            package_name = Noir::TreeSitterJavaParameterExtractor.extract_package_name_from(root, content)

            index_spring_annotations(root, content, path)
            # A binding import alone (e.g. in advice or a mapping interface)
            # need not pull every sibling and imported DTO into memory.
            dto_index = nil.as(Noir::TreeSitterJavaDtoIndex::Index?)
            feign_clients = Noir::TreeSitterJavaParameterExtractor.extract_feign_client_classes_from(root, content)
            http_exchange_clients = Noir::TreeSitterJavaParameterExtractor.extract_http_exchange_client_classes_from(root, content)
            imports = java_imports(content)
            visible_meta_mappings = visible_spring_mappings(path, imports, package_name, meta_annotation_index)

            # The file's String-constant table is identical for every
            # route in the file, so build it once here and thread it into
            # the per-route parameter walks (and the WebSocket branches
            # below) instead of rebuilding it — a full recursive tree walk
            # — on every emitted route.
            file_constants = Noir::TreeSitterJavaRouteExtractor.extract_string_constants_from(root, content, java_project_constants(path))

            local_binders = Noir::TreeSitterJavaParameterExtractor.binder_rules_from(root, content, file_constants)
            binders = Noir::TreeSitterJavaParameterExtractor.binders_for_file(advice_binders[project_root]?, package_name, local_binders)

            # Callee lookups share the file's method and declaration
            # indexes across every route, built on the first route that
            # needs them.
            file_callees = Noir::JavaCalleeExtractor::FileCallees.new(root, content, path)
            # Same for the handler-method lookups below (built on the first route).
            param_index = nil.as(Noir::TreeSitterJavaParameterExtractor::FileIndex?)
            model_attribute_methods = nil.as(Hash(String, Array(Tuple(String, Array(String))))?)

            inert_annotations = spring6_module?(project_root) ? spring_inert_annotations(path) : nil
            implementations = Noir::TreeSitterJavaRouteExtractor.extract_controller_interface_implementations_from(root, content, visible_meta_mappings, file_constants)
            # A controller inherits its closest type mapping even for a new
            # method or an override with its own method-level annotation.
            inherited = Hash(String, SpringRouteMapping).new
            contracts = implementations.map do |impl|
              mapping, entries = interface_route_index.resolve(project_root, package_name, imports, impl)
              inherited[impl.scoped_name] = mapping if mapping && !impl.mapping
              {mapping, entries}
            end
            Noir::TreeSitterJavaRouteExtractor.extract_routes_from(root, content, visible_meta_mappings, file_constants, inert_annotations, inherited).each do |route|
              is_feign_client = feign_clients.includes?(route.class_name)
              is_http_exchange_client = http_exchange_clients.includes?(route.class_name)
              is_internal_client = is_feign_client || is_http_exchange_client

              param_index ||= Noir::TreeSitterJavaParameterExtractor.build_file_index(root, content)
              parameter_format = Noir::TreeSitterJavaParameterExtractor.extract_consumes_from(
                root, content, route.class_name, route.method_name, param_index, route.declaration_byte
              )
              # The POST form-binding default is applied per-parameter in
              # the extractor so an explicit `@RequestBody` resolves to
              # "json" rather than inheriting "form".

              dto_index ||= with_jackson_defaults(dto_builder.build_for_with_root(path, content, root), path, spring_properties)
              parameters = Noir::TreeSitterJavaParameterExtractor.extract_method_parameters_from(
                root, content, route.class_name, route.method_name, route.verb, parameter_format, dto_index, route.line,
                constants: file_constants, index: param_index, injected_annotations: injected_annotations,
                converted_types: converted_types, binders: binders, injected_types: injected_types, target_byte: route.declaration_byte
              )
              merge_route_condition_params(parameters, Noir::TreeSitterJavaRouteExtractor.request_params(route.params))

              base_path = is_internal_client ? "" : configured_base_path

              line = route.line + 1
              details = Details.new(@annotations.bind(PathInfo.new(path, line), route.method_name, offset: route.declaration_byte))

              handler_prefix, prefix_how = is_internal_client ? {"", nil.as(String?)} : Noir::SpringPathPrefix.prefix_for(prefix_rules, prefix_types.fqn_for(path, route.class_name), prefix_types)
              endpoint = spring_endpoint(spring_properties,
                Noir::URLPath.join_rooted(base_path, handler_prefix.empty? ? route.path : Noir::URLPath.join_rooted(handler_prefix, route.path)),
                route.verb, parameters, details, is_internal_client
              )
              prefix_how.try { |how| endpoint.mark_resolution("prefix", how) }
              endpoint.mark_resolution("prefix") if route.prefix_unresolved?
              endpoint.route_conditions = route.params
              endpoint.handler = jvm_route_handler(route, path)

              # 1-hop callees out of the handler method body. Cross-file
              # definition resolution is intentionally out of scope —
              # `Callee#path` points at the call site, matching every
              # other analyzer's first-cut honest scope.
              if include_callee && !(route.class_name.empty? || route.method_name.empty?)
                file_callees.callees_in_method(route.class_name, route.method_name, route.line, route.declaration_byte).each do |entry|
                  name, callee_path, callee_line = entry
                  endpoint.push_callee(Callee.new(name, path: callee_path, line: callee_line))
                end
                # `@ModelAttribute` methods run before every handler of
                # their controller, so their callees (the `findById` that
                # loads the owner a handler then edits) belong to every
                # route of the class.
                model_attribute_methods ||= model_attribute_methods_by_class(root, content)
                model_attribute_methods[route.class_name]?.try &.each do |(method_name, path_variables)|
                  # A `@PathVariable` the route does not carry binds null
                  # (or fails), so the supplier's lookup does not run there:
                  # spring-petclinic's `findOwner` returns `new Owner()` on
                  # `/owners/new` and calls `findById` only under `{ownerId}`.
                  next unless path_variables.all? { |var| endpoint.url.includes?("{#{var}}") || endpoint.url.includes?("{#{var}:") }
                  file_callees.callees_in_method(route.class_name, method_name).each do |entry|
                    name, callee_path, callee_line = entry
                    endpoint.push_callee(Callee.new(name, path: callee_path, line: callee_line))
                  end
                end
              end

              @result << endpoint
            end

            implementations.each_with_index do |implementation, i|
              mapping, candidates = contracts[i]
              next if candidates.empty?
              param_index ||= Noir::TreeSitterJavaParameterExtractor.build_file_index(root, content)
              entries = [] of SpringInterfaceRouteEntry
              signatures = Hash(UInt32, Array(String)).new
              candidates.each do |entry|
                overloads = param_index.methods["#{implementation.class_name}##{entry.route.method_name}"]?
                match = overloads.try &.find do |method|
                  signature = signatures[LibTreeSitter.ts_node_start_byte(method)] ||= begin
                    types = Noir::TreeSitterJavaParameterExtractor.parameter_types(method, content)
                    Noir::TreeSitterJavaRouteExtractor.erased_types(types, imports: imports)
                  end
                  Noir::TreeSitterJavaRouteExtractor.same_signature?(signature, entry.types)
                end
                if match
                  next if implementation.mapped_methods.includes?(LibTreeSitter.ts_node_start_byte(match))
                  entry.handler_row = Noir::TreeSitter.name_row(match)
                  entry.handler_byte = LibTreeSitter.ts_node_start_byte(match)
                end
                entry.bind(mapping) { |bound| entries << bound }
              end
              # A class verb can be shared by multiple method verbs.
              entries.uniq! { |entry| {entry.path, entry.route.declaration_byte, entry.route.path, entry.route.verb} }
              next if entries.empty?
              dto_index ||= with_jackson_defaults(dto_builder.build_for_with_root(path, content, root), path, spring_properties)
              entry_params = interface_route_params(entries, dto_builder, injected_annotations, converted_types, injected_types, dto_index)
              handler_prefix, prefix_how = Noir::SpringPathPrefix.prefix_for(prefix_rules, prefix_types.fqn_for(path, implementation.class_name), prefix_types)
              entries.each_with_index do |entry, entry_index|
                entry_route = entry.route
                inherited_path = entry_route.path
                inherited_path = Noir::URLPath.join_rooted(handler_prefix, inherited_path) unless handler_prefix.empty?
                parameters = entry_params[entry_index].dup
                merge_route_condition_params(parameters, Noir::TreeSitterJavaRouteExtractor.request_params(entry_route.params))

                details = Details.new(@annotations.bind(PathInfo.new(entry.path, entry_route.line + 1), entry_route.method_name, PathInfo.new(path, implementation.line + 1), entry_route.declaration_byte))
                endpoint = spring_endpoint(spring_properties,
                  Noir::URLPath.join_rooted(configured_base_path, inherited_path),
                  entry_route.verb, parameters, details
                )
                prefix_how.try { |how| endpoint.mark_resolution("prefix", how) }
                endpoint.mark_resolution("prefix") if entry_route.prefix_unresolved?
                endpoint.route_conditions = entry_route.params
                # The body lives on the `@Override`, not the interface method;
                # no override in this class, no handler.
                if impl_row = entry.handler_row
                  overloads = param_index.methods["#{implementation.class_name}##{entry_route.method_name}"]
                  endpoint.mark_resolution("handler", Endpoint::RESOLUTION_HEURISTIC) if overloads.size > 1
                  endpoint.handler = Handler.new("#{implementation.class_name}.#{entry_route.method_name}", path, impl_row + 1)
                end

                # The route is declared on the interface (springdoc /
                # OpenAPI `*Api` contracts), but the behaviour — and
                # thus the callees worth surfacing for ai-context —
                # lives in the `@Override` method on the concrete
                # controller currently being walked. Pull 1-hop
                # callees from that implementing body rather than the
                # empty interface method.
                if include_callee && entry.handler_row
                  file_callees.callees_in_method(implementation.class_name, entry_route.method_name, entry.handler_row, entry.handler_byte).each do |callee_entry|
                    name, callee_path, callee_line = callee_entry
                    endpoint.push_callee(Callee.new(name, path: callee_path, line: callee_line))
                  end
                end

                @result << endpoint
              end
            end

            if has_websocket_bindings
              constants = file_constants
              collect_stomp_endpoints(JavaEngine.strip_comments(content), constants).each do |entry|
                endpoint_path, line = entry
                endpoint = spring_endpoint(spring_properties,
                  Noir::URLPath.join_rooted(configured_base_path, endpoint_path),
                  "GET", Details.new(PathInfo.new(path, line))
                )
                endpoint.protocol = "ws"
                @result << endpoint
              end
            end

            if has_message_mapping_bindings
              constants = file_constants
              collect_message_mapping_endpoints(root, content, constants, stomp_application_prefixes, spring_inert_annotations(path)).each do |entry|
                verb, destination, line = entry
                endpoint = spring_endpoint(spring_properties,
                  destination,
                  verb, Details.new(@annotations.bind(PathInfo.new(path, line)))
                )
                endpoint.protocol = "ws"
                @result << endpoint
              end
            end

            if has_resource_handler_bindings
              constants = file_constants
              collect_resource_handler_endpoints(content, constants).each do |entry|
                endpoint_path, line = entry
                @result << spring_endpoint(spring_properties,
                  Noir::URLPath.join_rooted(configured_base_path, endpoint_path),
                  "GET", Details.new(PathInfo.new(path, line))
                )
              end
            end
          end
        end

        # A controller and a functional router may share a source file.
        if !source.annotated || (content.includes?("RouterFunction") && content_matches?(content, ROUTER_KEYWORDS))
          # Keep offsets intact and reject comment-only matches before the
          # parser, constant extraction and per-handler tables.
          content = JavaEngine.strip_comments(content)
          next unless content_matches?(content, ROUTER_BLOCK_START_RE) && content_matches?(content, REGEX_ROUTE_CALL)

          # {verb calls, nest prefixes, offset of the block in `content`}.
          # The first two hold positions relative to the block, so the block's
          # own offset is what turns a call position into a file line.
          route_blocks = [] of Tuple(Array(RouterCall), Array(NestRegion), Int32)
          reactive_callees = {} of String => Array(Callee)
          handlers = {} of Int32 => Noir::JavaRouterHandlers::Definition
          local_params = {} of UInt32 => Array(Param)
          local_callees = {} of UInt32 => Array(Callee)
          # `{method name => params}` for `this::handler` references, and
          # `{block offset, call position} => params` for inline lambdas.
          handler_params = {} of String => Array(Param)
          lambda_handler_texts = {} of Tuple(Int32, Int32) => String
          lambda_handler_params = {} of Tuple(Int32, Int32) => Array(Param)

          # Single tree-sitter parse for the whole reactive file: the
          # constant table and the `this::handler` callee resolution both
          # read from this one `root`, so the file isn't parsed twice
          # when callees are requested (and constants are resolved once,
          # not once-per-block).
          mount_constants = {} of String => String
          Noir::TreeSitter.parse_java(content) do |root|
            index = routers[project_root]?
            deferred = index.try(&.deferred_file) == path
            project_constants = deferred || content_matches?(content, REGEX_ROUTER_CODE_BLOCK) ? java_project_constants(path) : nil
            constants = Noir::TreeSitterJavaRouteExtractor.extract_string_constants_from(root, content, project_constants)
            mount_constants = constants
            predicates = Noir::JavaRouterPredicates.new(root, content, ->(arg : String) { resolve_router_path(arg, constants) })
            if index
              scope = Noir::JavaRouterComposition::Scope.new(root, content)
              if deferred
                index.add_predicates(root, content, predicates, false, scope) if index.predicate_files.includes?(path)
                index.add_mounts(root, content, predicates, scope) { |arg| resolve_router_path(arg, constants) }
              else
                index.bind(predicates, scope)
              end
            end
            each_router_block(content) do |method_code, block_offset, block_byte|
              # A helper can be returned from several callers. Apply only
              # one call's bindings and prefixes at a time, on this same tree.
              instances = index.invocations(scope, root, block_byte) if index && scope
              (instances || UNBOUND_ROUTER).each do |instance|
                if instance && scope && index
                  bound = instance.values.empty? ? constants : constants.merge(instance.values)
                  parser = Noir::JavaRouterPredicates.new(root, content, ->(arg : String) { resolve_router_path(arg, bound) })
                  parser.router_arguments = instance.values
                  parser.router_tables = instance.tables
                  index.bind(parser, scope)
                  outer = instance.prefixes
                else
                  bound = constants
                  parser = predicates
                  outer = index.prefixes(scope, root, content, block_byte) if index && scope && index.mounts?
                end
                calls = collect_router_route_calls(method_code, bound, parser, block_byte)
                next if calls.empty?
                regions = collect_nest_prefixes(method_code, bound, root, content, block_offset, parser, block_byte)
                regions.unshift({0, method_code.size, outer}) if outer && outer != NO_NEST
                route_blocks << {calls, regions, block_offset}
                calls.each do |call|
                  next unless lambda = call[5]
                  lambda_handler_texts[{block_offset, call[0]}] = lambda
                end
              end
            end

            wanted = Set(String).new
            route_blocks.each { |calls, _, _| calls.each { |call| wanted << call[3] unless call[3].empty? } }
            # Resolve same-file `this::handler` method bodies to 1-hop
            # callees so reactive endpoints carry handler context too.
            reactive_callees = build_reactive_method_callees(root, content, path, wanted, local_callees) if include_callee
            # ...and to the request inputs they read off `ServerRequest`.
            handlers = Noir::JavaRouterHandlers.bindings(root, content) unless wanted.empty?
            unless wanted.empty? && lambda_handler_texts.empty?
              reactive_index = request_body_index(dto_builder, path, content, root)
              handler_params = reactive_handler_params(root, content, wanted, reactive_index, local_params)
              other_class_handler_params(path, content, root, wanted, dto_builder).each { |name, params| handler_params[name] ||= params }
              lambda_handler_texts.each { |key, handler| lambda_handler_params[key] = server_request_params(handler, reactive_index) }
            end
          end

          mounts = custom_endpoint_mounts(content, mount_constants)
          route_blocks.each do |calls, nest_prefixes, block_offset|
            mount = mounts.find { |from, to, _| block_offset >= from && block_offset < to }.try(&.[2])
            calls.each do |call|
              pos, verb, endpoint, handler_ref, verb_pos, _, inherits = call
              each_nested_path(nest_prefixes, pos, endpoint) do |branch, leaf, unresolved|
                # A pattern-less verb needs a resolved enclosing prefix.
                next if inherits && (unresolved || !branch.path)
                target = branch.mount(verb, leaf) || next
                method, composed = target
                composed = Noir::URLPath.join_rooted(mount, composed) if mount
                details = Details.new(PathInfo.new(path, line_number_for_index(content, block_offset + verb_pos)))
                reactive_endpoint = spring_endpoint(spring_properties,
                  Noir::URLPath.join_rooted(configured_base_path, composed),
                  method, details
                )

                # Once this::name is bound, only use that declaration's
                # inputs and callees. Other routers can reuse the same name.
                if (definition = handlers[block_offset + pos]?) && definition.name == handler_ref
                  reactive_endpoint.handler = Handler.new("#{definition.owner}.#{definition.name}", path, definition.line)
                  request_params = local_params[definition.offset]?
                  handler_callees = local_callees[definition.offset]?
                else
                  request_params = handler_ref.empty? ? lambda_handler_params[{block_offset, pos}]? : handler_params[handler_ref]?
                  handler_callees = reactive_callees[handler_ref]?
                end
                handler_callees.try &.each { |callee| reactive_endpoint.push_callee(callee) }
                if request_params
                  request_params.each { |param| reactive_endpoint.push_param(param) }
                end
                reactive_endpoint.mark_resolution("prefix") if unresolved

                @result << reactive_endpoint
              end
            end
          end
        end
      end

      path_configs.each do |root, config|
        @result.concat(spring_provided_endpoints(root, spring_property_maps[root], config.web_base_path))
      end
      resolve_spring_annotations
      Fiber.yield

      @result
    end

    # Resolve declarations before mounts, and mounts before emitting
    # endpoints. Only candidate files take an additional parse.
    private def index_router_composition(index : Noir::JavaRouterComposition)
      return if index.defer_single_file?
      unless index.argument_names.empty?
        index.router_files.each do |path|
          # Without mounts, predicate files already have a tree on which
          # to collect direct calls. Prefixes need all predicates indexed.
          next if index.mount_files.includes?(path) || index.predicate_files.includes?(path)
          read_file_content(path).scan(/(?<![\w$])([\w$]+)\s*\(/) do |match|
            next unless index.argument_names.includes?(match[1])
            index.mount_files << path
            break
          end
        end
      end
      index.router_files.clear
      {index.predicate_files, index.mount_files}.each_with_index do |files, phase|
        files.each do |path|
          content = JavaEngine.strip_comments(read_file_content(path))
          Noir::TreeSitter.parse_java(content) do |root|
            constants = Noir::TreeSitterJavaRouteExtractor.extract_string_constants_from(root, content, java_project_constants(path))
            resolve = ->(arg : String) { resolve_router_path(arg, constants) }
            parser = Noir::JavaRouterPredicates.new(root, content, resolve)
            if phase.zero?
              collect_arguments = !index.argument_names.empty? && !index.mount_files.includes?(path)
              index.add_predicates(root, content, parser, collect_arguments)
            else
              index.add_mounts(root, content, parser, &resolve)
            end
          end
        end
      end
    end

    # Build path configs, STOMP destination prefixes, meta-annotation index,
    # and interface-route index for the pre-filtered `.java` source set.
    #
    # Path roots + STOMP + meta annotations share one content walk and at
    # most one tree-sitter parse per file (previously three independent
    # passes). Interface routes need a complete meta index, so they run as
    # a second pass over just the interface and abstract class candidates.
    private def build_spring_indexes(java_files : Array(String), routers : Hash(String, Noir::JavaRouterComposition)) : Tuple(
      Array(RouteSource),
      Hash(String, SpringPathConfig),
      Hash(String, Hash(String, String)),
      Hash(String, Array(String)),
      SpringMappingIndex,
      SpringInterfaceRouteIndex,
      Hash(String, Set(String)),
      Hash(String, Set(String)),
      Hash(String, Array(SpringBinder)),
      Hash(String, Array(Noir::SpringPathPrefix::Rule)),
    )
      route_sources = [] of RouteSource
      contract_files = [] of String
      path_configs = Hash(String, SpringPathConfig).new
      spring_property_maps = Hash(String, Hash(String, String)).new
      stomp_prefixes = Hash(String, Array(String)).new
      meta_index = SpringMappingIndex.new
      pending = Hash(String, Tuple(String, Set(String))).new
      # Per project root: `@interface` names meta-annotated with an injected
      # argument annotation (`@CurrentMember` carrying `@AuthenticationPrincipal`).
      # The index uses project-wide simple names, independent of imports.
      injected_annotations = Hash(String, Set(String)).new
      # Per project root: types a registered `Formatter`/`Converter` builds
      # from one request value, so a nested field of that type stays scalar.
      converted_types = Hash(String, Set(String)).new
      # Advice is applied before controller-local binders.
      advice_binders = Hash(String, Array(SpringBinder)).new
      # Per project root: `addPathPrefix` rules in registration order.
      path_prefix_rules = Hash(String, Array(Noir::SpringPathPrefix::Rule)).new
      project_roots = Set(String).new

      java_files.each do |path|
        project_root = project_root_for(path)
        project_roots << project_root

        content = read_file_content(path)
        # Keep source order and only retain paths, never whole file bodies
        # or syntax trees. Every file still contributes to module indexes.
        if content_matches?(content, Noir::JavaRouterComposition::CANDIDATE)
          if content_matches?(content, Noir::JavaRouterComposition::PREDICATE)
            (routers[project_root] ||= Noir::JavaRouterComposition.new).predicate_files << path
          end
          if content.includes?("RouterFunction")
            index = routers[project_root] ||= Noir::JavaRouterComposition.new
            index.router_files << path
            index.mount_files << path if Noir::JavaRouterComposition.mount_candidate?(content)
            if content.includes?("String")
              content.scan(Noir::JavaRouterComposition::PARAMETERIZED) { |m| index.argument_names << m[1] }
            end
          end
        end
        contract_files << path if content_matches?(content, INTERFACE_OR_ABSTRACT_RE)
        annotated = content_matches?(content, ANY_BINDING_RE)
        security = content_matches?(content, SPRING_SECURITY_FILE_RE)
        if annotated || security || content_matches?(content, ROUTER_KEYWORDS)
          route_sources << RouteSource.new(path, project_root, annotated, security)
        end

        if content.includes?("implements")
          content.scan(CONVERTER_TARGET_RE) { |match| (converted_types[project_root] ||= Set(String).new) << match[1] }
        end
        needs_advice = content.includes?("ControllerAdvice") && content.includes?("InitBinder")
        next unless needs_advice || content_matches?(content, SPRING_INDEX_PRESCREEN_RE)
        needs_stomp = content_matches?(content, STOMP_PREFIX_RE)
        needs_meta = content_matches?(content, META_ANNOTATION_RE)
        needs_injected = needs_meta && content_matches?(content, INJECTED_META_RE)
        needs_prefix = content_matches?(content, PATH_PREFIX_RE)
        next unless needs_stomp || needs_meta || needs_injected || needs_prefix || needs_advice

        Noir::TreeSitter.parse_java(content) do |root|
          constants = Noir::TreeSitterJavaRouteExtractor.extract_string_constants_from(root, content, java_project_constants(path))

          if needs_advice
            rules = Noir::TreeSitterJavaParameterExtractor.binder_rules_from(root, content, constants, advice: true)
            (advice_binders[project_root] ||= [] of SpringBinder).concat(rules) unless rules.empty?
          end

          if needs_stomp
            collected = collect_stomp_application_prefixes(content, constants)
            unless collected.empty?
              stomp_prefixes[project_root] ||= [] of String
              stomp_prefixes[project_root].concat(collected)
              stomp_prefixes[project_root] = stomp_prefixes[project_root].uniq
            end
          end

          if needs_meta
            package_name = Noir::TreeSitterJavaParameterExtractor.extract_package_name_from(root, content)
            unresolved = Set(String).new
            Noir::TreeSitterJavaRouteExtractor.extract_meta_mappings_from(root, content, constants, pending: unresolved).each do |name, mapping|
              meta_index.add(project_root, configured_base_for(path), package_name, name, mapping)
            end
            pending[path] = {package_name, unresolved} unless unresolved.empty?
          end

          (path_prefix_rules[project_root] ||= [] of Noir::SpringPathPrefix::Rule).concat(Noir::SpringPathPrefix.extract_rules(root, content, constants, path)) if needs_prefix
          if needs_injected
            names = Noir::TreeSitterJavaParameterExtractor.extract_injected_annotation_types_from(root, content)
            (injected_annotations[project_root] ||= Set(String).new).concat(names) unless names.empty?
          end
        end
      end

      project_roots.each do |root|
        values = spring_config_values_for(root)
        spring_property_maps[root] = values
        path_configs[root] = spring_path_config(values)
      end

      resolve_composed_mappings(pending, meta_index)
      interface_index = collect_interface_route_index(contract_files, meta_index)
      {route_sources, path_configs, spring_property_maps, stomp_prefixes, meta_index, interface_index, injected_annotations, converted_types, advice_binders, path_prefix_rules}
    end

    # Retry only files that gained a visible parent. Keep names, never
    # syntax nodes, between parses. Cycles stop when no parent resolves.
    private def resolve_composed_mappings(pending : Hash(String, Tuple(String, Set(String))), index : SpringMappingIndex)
      Noir::TreeSitterJavaRouteExtractor::MAX_MAPPING_DISTANCE.times do
        changed = false
        pending.reject! do |path, (package_name, parents)|
          next false unless parents.any? { |name| index.names.includes?(name) }
          content = read_file_content(path)
          visible = visible_spring_mappings(path, java_imports(content), package_name, index)
          next false unless parents.any? { |name| visible.has_key?(name) }
          parents.clear
          Noir::TreeSitter.parse_java(content) do |root|
            constants = Noir::TreeSitterJavaRouteExtractor.extract_string_constants_from(root, content, java_project_constants(path))
            Noir::TreeSitterJavaRouteExtractor.extract_meta_mappings_from(root, content, constants, visible, parents).each do |name, mapping|
              index.add(project_root_for(path), configured_base_for(path), package_name, name, mapping)
              changed = true
            end
          end
          parents.empty?
        end
        break unless changed
      end
    end

    private def collect_interface_route_index(java_files : Array(String),
                                              meta_annotation_index : SpringMappingIndex) : SpringInterfaceRouteIndex
      index = SpringInterfaceRouteIndex.new

      java_files.each do |path|
        content = read_file_content(path)
        # A contract may use only a local composed annotation. The
        # package/import lookup below still decides which one is visible.
        # An intermediate type may contribute only an inheritance edge.
        unless content_matches?(content, INTERFACE_ROUTE_MARKER_RE) || content.includes?("extends") || content.includes?("implements")
          next if meta_annotation_index.names.empty?
          next unless content.scan(/@([\w$]+)/).any? { |match| meta_annotation_index.names.includes?(match[1]) }
        end

        Noir::TreeSitter.parse_java(content) do |root|
          package_name = Noir::TreeSitterJavaParameterExtractor.extract_package_name_from(root, content)

          imports = java_imports(content)
          visible_meta_mappings = visible_spring_mappings(path, imports, package_name, meta_annotation_index)
          constants = Noir::TreeSitterJavaRouteExtractor.extract_string_constants_from(root, content, java_project_constants(path))
          index_spring_annotations(root, content, path)
          contracts = Hash(String, Noir::TreeSitterJavaRouteExtractor::Contract).new
          routes = Noir::TreeSitterJavaRouteExtractor.extract_interface_routes_from(root, content, visible_meta_mappings, constants, contracts)
          param_index = nil
          contracts.each do |name, contract|
            entries = routes[name].map do |route|
              param_index ||= Noir::TreeSitterJavaParameterExtractor.build_file_index(root, content)
              types = Noir::TreeSitterJavaParameterExtractor.parameter_types(param_index, content, route)
              SpringInterfaceRouteEntry.new(route, path, content, types)
            end
            qualified = package_name.empty? ? name : "#{package_name}.#{name}"
            index.add(project_root_for(path), SpringContract.new(qualified, package_name, imports, contract, entries))
          end
        end
      end

      index
    end

    private def visible_spring_mappings(path : String,
                                        imports : Array(String),
                                        package_name : String,
                                        index : SpringMappingIndex) : Hash(String, SpringRouteMapping)
      mappings = Hash(String, SpringRouteMapping).new
      return mappings if index.names.empty?
      on_demand, single_type = imports.partition(&.ends_with?(".*"))
      # The module's own declarations before the rest of the scan base; the
      # first entry for a name wins, so the order below is Java's: a
      # single-type import, then the same package, then on-demand imports.
      scopes = {project_root_for(path), "base:#{configured_base_for(path)}"}
      single_type.each do |import_name|
        scopes.each do |scope|
          if mapping = index.by_fqcn[{scope, import_name}]?
            mappings[import_name.split('.').last] ||= mapping
          end
        end
      end
      scopes.each { |scope| merge_meta_package(mappings, index.by_package[{scope, package_name}]?) }
      on_demand.each do |import_name|
        scopes.each { |scope| merge_meta_package(mappings, index.by_package[{scope, import_name[...-2]}]?) }
      end

      mappings
    end

    # Handler parameters of each inherited interface route, aligned with
    # `entries`. Each interface file is parsed (and DTO/method-indexed)
    # once, not once per route: a 500-method `*Api` interface used to be
    # re-parsed 500 times.
    private def interface_route_params(entries : Array(SpringInterfaceRouteEntry),
                                       dto_builder : Noir::TreeSitterJavaDtoIndex,
                                       injected_annotations : Set(String)?,
                                       converted_types : Set(String)?,
                                       injected_types : Set(String),
                                       controller_fields : Noir::TreeSitterJavaDtoIndex::Index) : Array(Array(Param))
      result = Array(Array(Param)).new(entries.size) { [] of Param }
      indexes_by_path = Hash(String, Array(Int32)).new { |hash, key| hash[key] = [] of Int32 }
      entries.each_with_index { |entry, i| indexes_by_path[entry.path] << i }

      indexes_by_path.each do |entry_path, indexes|
        source = entries[indexes.first].source
        Noir::TreeSitter.parse_java(source) do |interface_root|
          dto_index = with_jackson_defaults(dto_builder.build_for_with_root(entry_path, source, interface_root), entry_path)
          param_index = Noir::TreeSitterJavaParameterExtractor.build_file_index(interface_root, source)
          constants = Noir::TreeSitterJavaRouteExtractor.extract_string_constants_from(interface_root, source)
          specialized = nil
          indexes.each do |i|
            route = entries[i].route
            bindings = entries[i].bindings
            fields = bindings ? (specialized ||= dto_index.merge(controller_fields)) : dto_index
            # POST form-binding default applied per-parameter in the
            # extractor (keeps `@RequestBody` as "json").
            parameter_format = Noir::TreeSitterJavaParameterExtractor.extract_consumes_from(
              interface_root, source, route.class_name, route.method_name, param_index, route.declaration_byte
            )
            result[i] = Noir::TreeSitterJavaParameterExtractor.extract_method_parameters_from(
              interface_root, source, route.class_name, route.method_name,
              route.verb, parameter_format, fields, route.line, constants: constants, index: param_index,
              target_byte: route.declaration_byte, type_bindings: bindings,
              injected_annotations: injected_annotations, converted_types: converted_types, injected_types: injected_types
            )
          end
        end
      end
      result
    end

    private def merge_route_condition_params(parameters : Array(Param), condition_params : Array(Param))
      seen = Set(Tuple(String, String)).new
      parameters.each { |param| seen << {param.name, param.param_type} }
      condition_params.each do |param|
        parameters << param if seen.add?({param.name, param.param_type})
      end
    end

    private def merge_meta_package(target : Hash(String, SpringRouteMapping),
                                   package_mappings : Hash(String, SpringRouteMapping)?)
      return unless package_mappings

      package_mappings.each do |name, mapping|
        target[name] ||= mapping
      end
    end

    private def java_imports(content : String) : Array(String)
      imports = [] of String
      content.scan(/^\s*import\s+(?!static\s)([A-Za-z_][A-Za-z0-9_.]*(?:\.\*)?)\s*;/m) do |match|
        imports << match[1]
      end
      imports
    end

    # WebSocket handshake paths: STOMP's `addEndpoint(String...)` and plain
    # `WebSocketHandlerRegistry.addHandler(handler, String...)`, whose first
    # argument is the handler. `content` comes with comments blanked, so a
    # commented-out registration is not read.
    private def collect_stomp_endpoints(content : String,
                                        constants : Hash(String, String)) : Array(Tuple(String, Int32))
      endpoints = [] of Tuple(String, Int32)
      {"addEndpoint", "addHandler"}.each do |name|
        offset = 0
        while marker = content.index(name, offset)
          offset = marker + name.size
          next unless method_call_name?(content, marker, name.size)

          open_idx = content.index('(', marker)
          next unless open_idx
          close_idx = JavaEngine.find_matching_paren(content, open_idx)
          next unless close_idx

          args = top_level_arguments(content[(open_idx + 1)...close_idx])
          args = args[1..]? || [] of String if name == "addHandler"
          line = line_number_for_index(content, marker)
          args.each do |arg|
            if endpoint_path = resolve_router_path(arg, constants)
              endpoints << {endpoint_path, line}
            end
          end
        end
      end

      endpoints
    end

    private def collect_resource_handler_endpoints(content : String,
                                                   constants : Hash(String, String)) : Array(Tuple(String, Int32))
      endpoints = [] of Tuple(String, Int32)
      offset = 0
      code = JavaEngine.strip_comments(content)

      while marker = code.index("addResourceHandler", offset)
        offset = marker + 18
        next unless method_call_name?(code, marker, 18)

        open_idx = code.index('(', marker)
        next unless open_idx
        close_idx = JavaEngine.find_matching_paren(code, open_idx)
        next unless close_idx

        args = code[(open_idx + 1)...close_idx]
        line = line_number_for_index(code, marker)
        top_level_arguments(args).each do |arg|
          resource_handler_patterns(arg, content, constants).each { |pattern| endpoints << {pattern, line} }
        end
      end

      endpoints.uniq
    end

    # `addResourceHandler(String...)` arguments: a path, a `new String[]{...}`
    # / `{...}` array, or a `String[]` constant declared in this file.
    #
    # Only same-class array constants are resolved.
    private def resource_handler_patterns(arg : String, content : String, constants : Hash(String, String)) : Array(String)
      if path = resolve_router_path(arg, constants)
        return [path]
      end
      elements = arg.match(/\{(.*)\}\s*\z/m).try(&.[1])
      if elements.nil? && arg.matches?(/\A[\w.]+\z/)
        name = Regex.escape(arg.split('.').last)
        elements = content.match(/\bString\s*\[\s*\]\s+#{name}\s*=\s*(?:new\s+String\s*\[\s*\]\s*)?\{([^}]*)\}/).try(&.[1])
      end
      return [] of String unless elements
      top_level_arguments(elements).compact_map { |element| resolve_router_path(element, constants) }
    end

    private def collect_message_mapping_endpoints(root : LibTreeSitter::TSNode,
                                                  content : String,
                                                  constants : Hash(String, String),
                                                  application_prefixes : Array(String),
                                                  inert : Set(String)) : Array(Tuple(String, String, Int32))
      endpoints = [] of Tuple(String, String, Int32)
      walk_message_mapping_classes(root, content, constants, application_prefixes, inert, [""], endpoints)
      endpoints
    end

    private def walk_message_mapping_classes(node : LibTreeSitter::TSNode,
                                             content : String,
                                             constants : Hash(String, String),
                                             application_prefixes : Array(String),
                                             inert : Set(String),
                                             outer_prefixes : Array(String),
                                             endpoints : Array(Tuple(String, String, Int32)),
                                             depth = 0)
      return if depth > Noir::TreeSitter::MAX_AST_DEPTH

      if Noir::TreeSitter.node_type(node) == "class_declaration"
        # Spring's messaging handler detection keeps `@Controller` beans only,
        # searching the type hierarchy too. Neither a supertype nor an
        # annotation outside `inert` is resolved, so either keeps the class.
        controller = !Noir::TreeSitter.field(node, "superclass").nil? || !Noir::TreeSitter.field(node, "interfaces").nil?
        each_java_annotation(node, content) { |name| controller ||= !inert.includes?(name) }
        class_paths = message_mapping_paths(node, content, constants)
        class_paths = [""] if class_paths.empty?
        prefixes = [] of String
        outer_prefixes.each do |outer_prefix|
          class_paths.each do |class_path|
            prefixes << Noir::URLPath.join_rooted(outer_prefix, class_path)
          end
        end

        if body = Noir::TreeSitter.field(node, "body")
          Noir::TreeSitter.each_named_child(body) do |member|
            case Noir::TreeSitter.node_type(member)
            when "method_declaration"
              collect_message_mapping_method_endpoints(member, content, constants, application_prefixes, prefixes, endpoints) if controller
            when "class_declaration"
              walk_message_mapping_classes(member, content, constants, application_prefixes, inert, prefixes, endpoints, depth + 1)
            end
          end
        end
        return
      end

      Noir::TreeSitter.each_named_child(node) do |child|
        walk_message_mapping_classes(child, content, constants, application_prefixes, inert, outer_prefixes, endpoints, depth + 1)
      end
    end

    private def collect_message_mapping_method_endpoints(method : LibTreeSitter::TSNode,
                                                         content : String,
                                                         constants : Hash(String, String),
                                                         application_prefixes : Array(String),
                                                         class_prefixes : Array(String),
                                                         endpoints : Array(Tuple(String, String, Int32)))
      each_java_annotation(method, content) do |name, args_node, line|
        verb =
          case name
          when "MessageMapping"   then "SEND"
          when "SubscribeMapping" then "SUBSCRIBE"
          end
        next unless verb

        paths = annotation_string_values(args_node, content, constants)
        next if paths.empty?

        application_prefixes.each do |application_prefix|
          class_prefixes.each do |class_prefix|
            paths.each do |path|
              endpoints << {verb, Noir::URLPath.join_rooted(application_prefix, Noir::URLPath.join_rooted(class_prefix, path)), line + 1}
            end
          end
        end
      end
    end

    private def message_mapping_paths(decl : LibTreeSitter::TSNode,
                                      content : String,
                                      constants : Hash(String, String)) : Array(String)
      paths = [] of String
      each_java_annotation(decl, content) do |name, args_node|
        next unless name == "MessageMapping"
        paths.concat(annotation_string_values(args_node, content, constants))
      end
      paths
    end

    private def method_call_name?(code : String, marker : Int32, name_size : Int32) : Bool
      before = marker.zero? ? '\0' : code[marker - 1]
      return false if before.ascii_alphanumeric? || before == '_'

      after_idx = marker + name_size
      while after_idx < code.size && code[after_idx].ascii_whitespace?
        after_idx += 1
      end
      after_idx < code.size && code[after_idx] == '('
    end

    # The method-level `@ModelAttribute` methods of every class in the
    # file, each with the `@PathVariable` names it binds: Spring runs them
    # before each handler of that class.
    private def model_attribute_methods_by_class(root : LibTreeSitter::TSNode,
                                                 content : String) : Hash(String, Array(Tuple(String, Array(String))))
      by_class = Hash(String, Array(Tuple(String, Array(String)))).new
      Noir::JavaCalleeExtractor.build_method_index(root, content).each do |(class_name, method_name), nodes|
        next unless node = nodes.find { |candidate| java_annotated?(candidate, content, "ModelAttribute") }
        (by_class[class_name] ||= [] of Tuple(String, Array(String))) << {method_name, java_path_variables(node, content)}
      end
      by_class
    end

    # `@PathVariable("id")` / `@PathVariable(name = "id")` name the
    # variable; a bare `@PathVariable Long id` binds the parameter name.
    private def java_path_variables(method : LibTreeSitter::TSNode, content : String) : Array(String)
      variables = [] of String
      return variables unless params = Noir::TreeSitter.field(method, "parameters")
      Noir::TreeSitter.each_named_child(params) do |param|
        each_java_annotation(param, content) do |name, args, _|
          next unless name == "PathVariable"
          explicit = args.try { |node| Noir::TreeSitter.node_text(node, content).match(/\A\(\s*(?:(?:name|value)\s*=\s*)?"([^"]+)"/).try(&.[1]) }
          if variable = explicit || Noir::TreeSitter.field(param, "name").try { |node| Noir::TreeSitter.node_text(node, content) }
            variables << variable
          end
        end
      end
      variables
    end

    private def java_annotated?(decl : LibTreeSitter::TSNode, content : String, wanted : String) : Bool
      each_java_annotation(decl, content) { |name, _, _| return true if name == wanted }
      false
    end

    private def each_java_annotation(decl : LibTreeSitter::TSNode,
                                     content : String,
                                     &)
      mods = java_modifiers(decl)
      return unless mods

      Noir::TreeSitter.each_named_child(mods) do |ann|
        type = Noir::TreeSitter.node_type(ann)
        next unless type == "annotation" || type == "marker_annotation"

        name_node = Noir::TreeSitter.field(ann, "name")
        next unless name_node

        name = simple_java_annotation_name(Noir::TreeSitter.node_text(name_node, content))
        args = Noir::TreeSitter.field(ann, "arguments")
        yield name, args, Noir::TreeSitter.node_start_row(ann)
      end
    end

    private def java_modifiers(decl : LibTreeSitter::TSNode) : LibTreeSitter::TSNode?
      count = LibTreeSitter.ts_node_named_child_count(decl)
      count.times do |i|
        child = LibTreeSitter.ts_node_named_child(decl, i.to_u32)
        return child if Noir::TreeSitter.node_type(child) == "modifiers"
      end
      nil
    end

    private def simple_java_annotation_name(name : String) : String
      if index = name.rindex('.')
        name[(index + 1)..]
      else
        name
      end
    end

    private def annotation_string_values(args_node : LibTreeSitter::TSNode?,
                                         content : String,
                                         constants : Hash(String, String)) : Array(String)
      return [] of String unless args_node

      text = Noir::TreeSitter.node_text(args_node, content).strip
      return [] of String unless text.starts_with?('(') && text.ends_with?(')')

      values = [] of String
      top_level_arguments(text[1...-1]).each do |arg|
        collect_annotation_argument_values(arg, constants, values)
      end
      values
    end

    private def collect_annotation_argument_values(argument : String,
                                                   constants : Hash(String, String),
                                                   values : Array(String))
      arg = argument.strip
      return if arg.empty?

      if equals = top_level_equals(arg)
        key = arg[...equals].strip
        return unless key == "value" || key == "path"
        arg = arg[(equals + 1)..].strip
      end

      if arg.starts_with?('{') && arg.ends_with?('}')
        top_level_arguments(arg[1...-1]).each do |entry|
          if value = resolve_router_path(entry, constants)
            values << value
          end
        end
      elsif value = resolve_router_path(arg, constants)
        values << value
      end
    end

    private def top_level_equals(expression : String) : Int32?
      depth = 0
      in_string = false
      escape = false

      expression.each_char_with_index do |char, index|
        if in_string
          if escape
            escape = false
          elsif char == '\\'
            escape = true
          elsif char == '"'
            in_string = false
          end
          next
        end

        case char
        when '"'
          in_string = true
        when '(', '[', '{'
          depth += 1
        when ')', ']', '}'
          depth -= 1 if depth > 0
        when '='
          return index if depth.zero?
        end
      end

      nil
    end

    # The registration position binds its handler and enclosing prefixes.
    # The predicate position attributes each alternative to its own line.
    # {registration, verb, path, handler, predicate, inline lambda, inherits}.
    private alias LoopValues = Noir::JavaLoopBinding::Iteration
    alias RouterCall = Tuple(Int32, String, String | LoopValues, String, Int32, String?, Bool)

    private def collect_router_route_calls(code : String,
                                           constants : Hash(String, String),
                                           predicates : Noir::JavaRouterPredicates,
                                           block_byte : Int32) : Array(RouterCall)
      calls = [] of RouterCall
      consumed = 0
      code.scan(REGEX_ROUTE_CALL) do |match|
        next if match.begin < consumed
        open_idx = match.end(0) - 1
        close_idx = JavaEngine.find_matching_paren(code, open_idx) || next
        args = code[(open_idx + 1)...close_idx]
        arg_list = top_level_arguments(args)
        first_arg = arg_list.first? || ""
        handler_arg = arg_list[1]?
        verb = match[1]?
        pos = verb ? match.begin(1) : match.begin
        # RequestPredicates.GET("/p") inside a nest is a predicate, not a builder call.
        if verb && arg_list.size == 1
          receiver = code[Math.max(0, match.begin - 64)...match.begin].rstrip
          next if receiver.ends_with?("RequestPredicates")
        end
        if verb && arg_list.size == 2 && handler_arg && (paths = predicates.table_values(block_byte + match.byte_end(0) - 1, first_arg))
          consumed = close_idx + 1
          next unless paths.is_a?(LoopValues)
          handler_ref = handler_method_reference(handler_arg)
          lambda = handler_arg if handler_ref.empty? && handler_arg.includes?("->")
          calls << {pos, verb, paths, handler_ref, pos, lambda, false}
          next
        end
        path = resolve_router_path(first_arg, constants) if verb
        # GET("/x", predicate, handler) and GET(predicate, handler)
        # both constrain the predicate to GET.
        predicate = path ? handler_arg : first_arg
        has_pattern = verb && arg_list.size >= (path ? 3 : 2) && predicate &&
                      !predicate.includes?("->") && (predicate.matches?(ROUTER_PREDICATE_RE) ||
                                                     predicates.named?(block_byte + match.byte_end(0) - 1, path ? 1_u32 : 0_u32))

        # A route predicate may contain several verbs. Consume the whole
        # expression once so a qualified .GET() inside an OR or a negation
        # never leaks into the independent builder scan.
        if !verb || has_pattern
          handler_arg = arg_list[2]? if path
          next unless handler_arg
          targets = predicates.targets(block_byte + match.byte_end(0) - 1, verb, path)
          consumed = close_idx + 1
          handler_ref = handler_method_reference(handler_arg)
          lambda = handler_arg if handler_ref.empty? && handler_arg.includes?("->")
          targets.each do |target|
            line_pos = verb ? pos : (code.byte_index_to_char_index(target.offset - block_byte) || pos)
            calls << {pos, target.verb, target.path.try(&.gsub(/\n/, "")) || "", handler_ref, line_pos, lambda, target.path.nil?}
          end
          next
        end

        inherits = path.nil? && pattern_less_verb_call?(code, match, arg_list)
        path = "" if inherits
        next unless path

        if inherits
          # Springdoc can follow a pattern-less handler with an operation
          # customizer. A predicate followed by a handler also takes two args.
          if arg_list.size == 1 || (first_arg.includes?("::") && handler_arg.try(&.matches?(OPERATION_CUSTOMIZER_RE)))
            handler_arg = first_arg
          end
        elsif arg_list.size >= 3 && handler_arg.try(&.matches?(PATTERN_LESS_PREDICATE_RE))
          handler_arg = arg_list[2]
        end
        handler_ref = handler_arg ? handler_method_reference(handler_arg) : ""
        lambda = handler_arg if handler_arg && handler_ref.empty? && handler_arg.includes?("->")
        calls << {pos, verb, path.gsub(/\n/, ""), handler_ref, pos, lambda, inherits}
      end
      calls
    end

    OPERATION_CUSTOMIZER_RE   = /\A\s*\(?\s*([\w$]+)\s*\)?\s*->\s*(?:\{\s*)?\1\s*\.\s*operationId\s*\(/
    PATTERN_LESS_PREDICATE_RE = /\A(?:RequestPredicates\s*\.\s*)?(?:accept|contentType|param|queryParam|headers|methods?|pathExtension|all)\s*\(/

    # A builder verb call `.GET(handler)` / `.GET(predicate, handler)` whose
    # predicate checks no path. The receiver is a chained call or a builder
    # lambda parameter (`b -> b.GET(...)`), so `RequestPredicates.GET(X)` or
    # an HTTP client's `client.GET(uri)` is not one.
    private def pattern_less_verb_call?(code : String, match : Regex::MatchData, arg_list : Array(String)) : Bool
      start = match.begin
      receiver = code[Math.max(0, start - 64)...start].rstrip
      unless receiver.ends_with?(')')
        return false unless name = receiver[/(?<![\w$.])([A-Za-z_$][\w$]*)\z/, 1]?
        return false unless code[0...start].matches?(/(?<![\w$.])#{Regex.escape(name)}\s*\)?\s*->/)
      end
      case arg_list.size
      when 1 then true
      when 2 then Spring.pattern_less_predicate?(arg_list[0])
      else        false
      end
    end

    # `accept(JSON)`, `RequestPredicates.param("v", "1")`, a lambda or
    # method reference, and their `.and(...)` / `.or(...)` / `.negate()`
    # chains: predicates that never carry a path pattern.
    def self.pattern_less_predicate?(expression : String, depth = 0) : Bool
      return false if depth > 8
      expr = expression.strip
      while expr.starts_with?('(') && JavaEngine.find_matching_paren(expr, 0) == expr.size - 1
        expr = expr[1...-1].strip
      end
      return true if expr.matches?(/\A(?:\([^()]*\)|[\w$]+)\s*->|\A[\w$.]+\s*::\s*[\w$]+\z/)
      return false unless found = expr.match(PATTERN_LESS_PREDICATE_RE)
      return false unless close = JavaEngine.find_matching_paren(expr, found.end(0) - 1)
      rest = expr[(close + 1)..].lstrip
      until rest.empty?
        if negate = rest.match(/\A\.\s*negate\s*\(\s*\)/)
          rest = rest[negate.end(0)..].lstrip
        elsif chain = rest.match(/\A\.\s*(?:and|or)\s*\(/)
          stop = JavaEngine.find_matching_paren(rest, chain.end(0) - 1)
          return false unless stop && pattern_less_predicate?(rest[chain.end(0)...stop], depth + 1)
          rest = rest[(stop + 1)..].lstrip
        else
          return false
        end
      end
      true
    end

    # Halo mounts what a `CustomEndpoint` bean's `endpoint()` returns under
    # `/apis/<group>/<version>`, the pair its `groupVersion()` names (the
    # interface's default when the class does not override it).
    CUSTOM_ENDPOINT_RE      = /\bclass\s+\w+[^{;]*\bimplements\s+[^{;]*\bCustomEndpoint\b[^{;]*\{/
    CUSTOM_GROUP_VERSION_RE = /\bgroupVersion\s*\(\s*\)\s*\{[^}]*?(parseAPIVersion|new\s+GroupVersion)\s*\(/m
    CUSTOM_ENDPOINT_DEFAULT = "api.console.halo.run/v1alpha1"

    # `{start, end, mount}` char ranges of the `CustomEndpoint` classes of
    # `code`. A `groupVersion()` whose arguments do not resolve to strings
    # leaves its class unmounted rather than mounted wrong.
    private def custom_endpoint_mounts(code : String, constants : Hash(String, String)) : Array({Int32, Int32, String})
      mounts = [] of {Int32, Int32, String}
      return mounts unless code.includes?("CustomEndpoint")
      code.scan(CUSTOM_ENDPOINT_RE) do |decl|
        open = decl.byte_end(0) - 1
        next unless close = Noir::JSLiteralScanner.find_matching_brace_at_byte(code, open)
        body = code.byte_slice(open, close - open)
        group_version = CUSTOM_ENDPOINT_DEFAULT
        if found = body.match(CUSTOM_GROUP_VERSION_RE)
          paren = found.end(0) - 1
          next unless stop = JavaEngine.find_matching_paren(body, paren)
          args = body[(paren + 1)...stop]
          group_version = if found[1] == "parseAPIVersion"
                            resolve_router_path(args, constants)
                          else
                            parts = Noir::TopLevelSplit.split(args, ',', Noir::TopLevelSplit::Rules::JAVA)
                            group, version = parts[0]?, parts[1]?
                            group && version && (g = resolve_router_path(group, constants)) && (v = resolve_router_path(version, constants)) ? "#{g}/#{v}" : nil
                          end
          next unless group_version
        end
        mounts << {decl.begin(0), code.byte_slice(0, close).size, "/apis/#{group_version}"}
      end
      mounts
    end

    # Each router statement in `code` with its offset: from a
    # `ROUTER_BLOCK_START_RE` match to the `;` that ends the statement at
    # depth 0 (or the `}` closing the enclosing block). A statement inside
    # a block lambda (`request -> { ...; }`) does not end it.
    #
    # A statement with no verb call of its own (`Builder b = route();`)
    # holds a builder the following `b.GET(...)` statements fill, so its
    # block runs to the end of the enclosing `{ }` instead.
    #
    # Works in byte offsets (every delimiter is ASCII, and UTF-8 never
    # reuses ASCII bytes); the char offset handed to the block is counted
    # incrementally, so a non-ASCII file is not re-indexed per block.

    private def each_router_block(code : String, & : String, Int32, Int32 ->) : Nil
      bytes = code.to_slice
      offset = 0
      char_offset = 0
      counted_to = 0
      while match = ROUTER_BLOCK_START_RE.match_at_byte_index(code, offset)
        start = match.byte_begin(0)
        open = match.byte_end(0) - 1
        stop = router_statement_end(bytes, open, true)
        if !code.byte_slice(start, stop - start).matches?(REGEX_ROUTE_CALL)
          stop = router_statement_end(bytes, open, false)
        end
        char_offset += utf8_char_count(bytes, counted_to, start)
        counted_to = start
        yield code.byte_slice(start, stop - start), char_offset, start
        offset = stop
      end
    end

    private def utf8_char_count(bytes : Bytes, from : Int32, to : Int32) : Int32
      count = 0
      (from...to).each { |index| count += 1 unless bytes[index] & 0xC0 == 0x80 }
      count
    end

    # Byte offset just past the statement that opens at `from`: its `;` at
    # depth 0, or the `}` closing the enclosing block (also where it ends
    # when `at_semicolon` is false).
    private def router_statement_end(bytes : Bytes, from : Int32, at_semicolon : Bool) : Int32
      depth = 0
      index = from
      while index < bytes.size
        byte = bytes[index]
        case byte
        when '"'.ord, '\''.ord
          index += 1
          while index < bytes.size && bytes[index] != byte
            index += 1 if bytes[index] == '\\'.ord
            index += 1
          end
        when '('.ord, '['.ord, '{'.ord
          depth += 1
        when ')'.ord, ']'.ord, '}'.ord
          depth -= 1
          return index if depth < 0
        when ';'.ord
          return index + 1 if depth.zero? && at_semicolon
        end
        index += 1
      end
      bytes.size
    end

    SERVER_REQUEST_PARAM_RE  = /\b(\w+)\s*\.\s*(queryParam|param)\s*\(\s*"([^"]+)"/
    SERVER_REQUEST_HEADER_RE = /\b(\w+)\s*\.\s*headers\s*\(\s*\)\s*\.\s*(?:firstHeader|header)\s*\(\s*"([^"]+)"/
    SERVER_REQUEST_BODY_RE   = /\b(\w+)\s*\.\s*(?:bodyToMono|bodyToFlux|body)\s*\(\s*([\w.]+)\s*\.\s*class\b/
    LAMBDA_RECEIVER_RE       = /\A\(?\s*(?:[\w.<>]+\s+)?(\w+)\s*\)?\s*->/

    # Query and header reads do not need a DTO index. Building one can
    # parse every sibling in the package, including unrelated routers.
    private def request_body_index(builder : Noir::TreeSitterJavaDtoIndex, path : String,
                                   content : String, root : LibTreeSitter::TSNode)
      builder.build_for_with_root(path, content, root) if content_matches?(content, SERVER_REQUEST_BODY_RE)
    end

    # `{method name => params}` for the wanted same-file handler methods:
    # what each reads off its `ServerRequest` parameter.
    private def reactive_handler_params(root : LibTreeSitter::TSNode,
                                        content : String,
                                        wanted : Set(String),
                                        dto_index : Noir::TreeSitterJavaDtoIndex::Index?,
                                        by_definition : Hash(UInt32, Array(Param))? = nil) : Hash(String, Array(Param))
      result = {} of String => Array(Param)
      # `users::get` / `orders::get` in one file: the bare name cannot say
      # which `get` a route uses, so neither lends its inputs.
      ambiguous = Set(String).new
      walk_reactive_method_declarations(root) do |method|
        name_node = Noir::TreeSitter.field(method, "name")
        next unless name_node
        method_name = Noir::TreeSitter.node_text(name_node, content)
        next unless wanted.includes?(method_name)
        ambiguous << method_name if result.has_key?(method_name)

        receiver = nil
        if parameters = Noir::TreeSitter.field(method, "parameters")
          Noir::TreeSitter.each_named_child(parameters) do |param|
            next unless receiver.nil? && Noir::TreeSitter.node_type(param) == "formal_parameter"
            type_node = Noir::TreeSitter.field(param, "type")
            param_name = Noir::TreeSitter.field(param, "name")
            next unless type_node && param_name
            next unless Noir::TreeSitter.node_text(type_node, content).ends_with?("ServerRequest")
            receiver = Noir::TreeSitter.node_text(param_name, content)
          end
        end
        body = Noir::TreeSitter.field(method, "body")
        unless receiver && body
          result[method_name] = [] of Param
          next
        end
        params = server_request_params(Noir::TreeSitter.node_text(body, content), dto_index, receiver)
        by_definition[LibTreeSitter.ts_node_start_byte(name_node)] = params if by_definition
        result[method_name] = params
      end
      ambiguous.each { |name| result.delete(name) }
      result
    end

    METHOD_REFERENCE_RE = /\b(\w+)\s*::\s*(\w+)/

    # `{method name => params}` for wanted handlers referenced as
    # `handler::get` on a bean of another class (`PersonHandler handler`) or
    # as `PersonHandler::get`, read from that class's file. A name referenced
    # on more than one class is left out, as same-file duplicates are.
    private def other_class_handler_params(path : String,
                                           content : String,
                                           root : LibTreeSitter::TSNode,
                                           wanted : Set(String),
                                           dto_builder : Noir::TreeSitterJavaDtoIndex) : Hash(String, Array(Param))
      result = {} of String => Array(Param)
      types_by_method = Hash(String, Set(String)).new
      content.scan(METHOD_REFERENCE_RE) do |match|
        receiver, name = match[1], match[2]
        next if receiver == "this" || !wanted.includes?(name)
        type = receiver[0].uppercase? ? receiver : content.match(/\b([A-Z][\w.]*)(?:<[^<>;]*>)?\s+#{Regex.escape(receiver)}\s*[,);=]/).try(&.[1])
        (types_by_method[name] ||= Set(String).new) << type.rpartition('.').last if type
      end
      return result if types_by_method.empty?

      package_name = Noir::TreeSitterJavaParameterExtractor.extract_package_name_from(root, content)
      imports = Noir::TreeSitterJavaParameterExtractor.extract_imports_from(root, content)
      files = {} of String => String
      Noir::ImportGraph.related_files(path, package_name, imports, "java") do |file|
        files[File.basename(file, ".java")] ||= file unless file == path
      end
      names_by_file = Hash(String, Set(String)).new
      types_by_method.each do |name, types|
        next unless types.size == 1 && (file = files[types.first]?)
        (names_by_file[file] ||= Set(String).new) << name
      end
      names_by_file.each do |file, names|
        source = read_file_content(file)
        Noir::TreeSitter.parse_java(source) do |handler_root|
          result.merge!(reactive_handler_params(handler_root, source, names, request_body_index(dto_builder, file, source, handler_root)))
        end
      end
      result
    end

    # Query, header and JSON body inputs `receiver` reads in `code`
    # (`r.queryParam("q")`, `r.headers().firstHeader("X")`,
    # `r.bodyToMono(Dto.class)`). Without a receiver, `code` is an inline
    # `request -> ...` lambda and its parameter is the receiver.
    private def server_request_params(code : String,
                                      dto_index : Noir::TreeSitterJavaDtoIndex::Index?,
                                      receiver : String? = nil) : Array(Param)
      params = [] of Param
      receiver ||= code.match(LAMBDA_RECEIVER_RE).try(&.[1])
      return params unless receiver

      code.scan(SERVER_REQUEST_PARAM_RE) do |match|
        params << Param.new(match[3], "", "query") if match[1] == receiver
      end
      code.scan(SERVER_REQUEST_HEADER_RE) do |match|
        params << Param.new(match[2], "", "header") if match[1] == receiver
      end
      return params unless dto_index
      code.scan(SERVER_REQUEST_BODY_RE) do |match|
        next unless match[1] == receiver
        next unless fields = dto_index[match[2].split('.').last]?
        fields.each { |field| params << Param.new(field.json_name, "", "json") unless field.json_ignored? }
      end
      params
    end

    # Extract the method name from a functional-handler argument when it
    # is a same-file method reference (`this::handle`, `Type::handle`,
    # `handler::handle`). Returns "" for lambdas and anything else — those
    # carry no resolvable same-file declaration to walk.
    private def handler_method_reference(arg : String) : String
      expr = arg.strip
      if idx = expr.rindex("::")
        name = expr[(idx + 2)..].strip
        return name if name.matches?(/\A[A-Za-z_][A-Za-z0-9_]*\z/)
      end
      ""
    end

    # Walk the already-parsed `root` and return `{handler_method_name =>
    # [Callee]}` for every wanted handler, mirroring the Vert.x analyzer's
    # method-reference callee resolution. Shares the caller's parse so a
    # reactive file is read once. Name collisions keep the first
    # declaration (reactive router configs rarely repeat handler names in
    # one file).
    private def build_reactive_method_callees(root : LibTreeSitter::TSNode,
                                              content : String,
                                              path : String,
                                              wanted : Set(String),
                                              by_definition : Hash(UInt32, Array(Callee))) : Hash(String, Array(Callee))
      result = {} of String => Array(Callee)
      return result if wanted.empty?

      walk_reactive_method_declarations(root) do |method|
        name_node = Noir::TreeSitter.field(method, "name")
        next unless name_node
        method_name = Noir::TreeSitter.node_text(name_node, content)
        next unless wanted.includes?(method_name)

        body = Noir::TreeSitter.field(method, "body")
        next unless body
        callees = Noir::JavaCalleeExtractor.callees_in_body(body, content, path).map do |(name, callee_path, callee_line)|
          Callee.new(name, path: callee_path, line: callee_line)
        end
        by_definition[LibTreeSitter.ts_node_start_byte(name_node)] = callees
        result[method_name] ||= callees
      end

      result
    end

    private def walk_reactive_method_declarations(node : LibTreeSitter::TSNode, &block : LibTreeSitter::TSNode ->)
      if Noir::TreeSitter.node_type(node) == "method_declaration"
        block.call(node)
        return
      end

      Noir::TreeSitter.each_named_child(node) do |child|
        walk_reactive_method_declarations(child, &block)
      end
    end

    # {start, end, prefixes} of a `nest(...)` / `.path(...)` argument range.
    # `prefixes` holds one alternative per value the prefix can take (a loop
    # over a literal table gives several) and is nil when a prefix exists
    # but cannot be evaluated.
    private alias NestBranch = Noir::JavaRouterPredicates::Branch
    alias NestRegion = Tuple(Int32, Int32, (Array(NestBranch) | LoopValues)?)

    NO_NEST        = [NestBranch.new]
    UNBOUND_ROUTER = {nil}

    # The innermost loop advances every step. Outer loops advance once
    # per complete inner cycle. A single loop needs no lookup table.
    private struct LoopSteps
      getter count = 1
      @inner : UInt32?
      @strides : Hash(UInt32, Int32)?

      def add?(loop : LoopValues) : Bool
        if @inner
          return true if loop.binder == @inner
          strides = @strides ||= {} of UInt32 => Int32
          return true if strides.has_key?(loop.binder)
          strides[loop.binder] = @count
        else
          @inner = loop.binder
        end
        @count *= loop.values.size
        @count.in?(1..Noir::JavaRouterPredicates::MAX_BRANCHES)
      end

      def value(loop : LoopValues, index : Int32) : String
        stride = @strides.try(&.[loop.binder]?) || 1
        loop.values[(index // stride) % loop.values.size]
      end
    end

    private def each_nested_path(regions : Array(NestRegion), pos : Int32, endpoint : String | LoopValues, &)
      steps = LoopSteps.new
      return if endpoint.is_a?(LoopValues) && !steps.add?(endpoint)
      regions.reverse_each do |start, stop, prefixes|
        next unless prefixes.is_a?(LoopValues) && start <= pos < stop
        return unless steps.add?(prefixes)
      end

      steps.count.times do |index|
        paths = nil
        unresolved = false
        regions.each do |start, stop, prefixes|
          next unless start <= pos < stop
          unless prefixes
            unresolved = true
            next
          end
          if prefixes.is_a?(LoopValues)
            prefixes = [NestBranch.new(path: steps.value(prefixes, index))]
          end
          paths = paths ? Noir::JavaRouterPredicates.nest(paths, prefixes) : prefixes
          break if paths.empty?
        end
        branches = paths || NO_NEST
        return if steps.count > 1 && branches.size * steps.count > Noir::JavaRouterPredicates::MAX_BRANCHES
        leaf = endpoint.is_a?(LoopValues) ? steps.value(endpoint, index) : endpoint
        branches.each { |branch| yield branch, leaf, unresolved }
      end
    end

    private def collect_nest_prefixes(code : String,
                                      constants : Hash(String, String),
                                      root : LibTreeSitter::TSNode,
                                      content : String,
                                      offset : Int32,
                                      predicates : Noir::JavaRouterPredicates,
                                      block_byte : Int32) : Array(NestRegion)
      regions = [] of NestRegion

      # `nest(path("/p"), …)` / `.andNest(path("/p"), …)` carry the prefix
      # in a predicate; the builder's `.path("/p", b -> …)` carries it as a
      # plain first argument.
      code.scan(NEST_CALL_RE) do |match|
        open_idx = (match.end || 0) - 1
        close_idx = JavaEngine.find_matching_paren(code, open_idx)
        next unless close_idx

        if match[1]?
          branches = predicates.prefixes(block_byte + match.byte_end(0) - 1)
          regions << {open_idx, close_idx, branches}
        else
          args = code[(open_idx + 1)...close_idx]
          next unless args.includes?("->")
          predicate = first_argument(args)
          if table = predicates.table_values(block_byte + match.byte_end(0) - 1, predicate)
            regions << {open_idx, close_idx, table.as?(LoopValues)}
            next
          end
          prefixes = resolve_router_path(predicate, constants).try { |prefix| [prefix] }
          unless prefixes
            arg_list = top_level_arguments(args)
            next unless arg_list.size == 2 && arg_list[1].matches?(/\A(?:\([^()]*\)|[\w$]+)\s*->/)
            prefixes = loop_bound_prefixes(predicate, root, content, offset + open_idx, constants)
          end
          regions << {open_idx, close_idx, prefixes.try &.map { |prefix| NestBranch.new(path: prefix) }}
        end
      end

      regions
    end

    # One prefix per element when the prefix is a loop variable (or a record
    # component of one) over a literal table; nil when not certain.
    private def loop_bound_prefixes(expression : String, root : LibTreeSitter::TSNode, content : String,
                                    position : Int32, constants : Hash(String, String)) : Array(String)?
      return unless byte = content.char_index_to_byte_index(position)
      return unless values = Noir::JavaLoopBinding.element_values(root, content, byte, expression)
      values.map { |value| resolve_router_path(value, constants) || return }.uniq!
    end

    NEST_CALL_RE = /(?<![\w$])(?:(nest|andNest)|(?<=\.)path)\s*\(/

    private def top_level_arguments(args : String) : Array(String)
      Noir::TopLevelSplit.split(JavaEngine.strip_comments(args), ',', Noir::TopLevelSplit::Rules::JVM_STRINGS).reject(&.empty?)
    end

    private def resolve_router_path(expression : String,
                                    constants : Hash(String, String),
                                    depth = 0) : String?
      return if depth > 16

      expr = strip_wrapping_parentheses(expression.strip)
      return if expr.empty?

      # One literal, not `"a" + X + "b"`, which also starts and ends in a quote.
      if expr.matches?(/\A"(?:[^"\\]|\\.)*"\z/)
        return decode_router_string(expr)
      end

      if expr.includes?("+")
        parts = Noir::TopLevelSplit.split(expr, '+', Noir::TopLevelSplit::Rules::JVM_STRINGS).reject(&.empty?)
        return if parts.empty?
        values = parts.compact_map { |part| resolve_router_path(part, constants, depth + 1) }
        return unless values.size == parts.size
        return values.join
      end

      resolve_router_constant(expr, constants)
    end

    private def resolve_router_constant(name : String,
                                        constants : Hash(String, String)) : String?
      cleaned = name.strip
      if value = constants[cleaned]?
        return value
      end

      if index = cleaned.rindex('.')
        short_name = cleaned[(index + 1)..]
        return constants[short_name]? if constants[short_name]?
      end

      nil
    end

    private def strip_wrapping_parentheses(expression : String) : String
      result = expression
      while result.starts_with?('(') && result.ends_with?(')')
        close_idx = JavaEngine.find_matching_paren(result, 0)
        break unless close_idx == result.size - 1
        result = result[1...-1].strip
      end
      result
    end

    private def decode_router_string(raw : String) : String
      return raw unless raw.size >= 2 && raw.starts_with?('"') && raw.ends_with?('"')
      raw[1...-1].gsub(/\\(["\\])/, "\\1")
    end

    private def collect_stomp_application_prefixes(content : String,
                                                   constants : Hash(String, String)) : Array(String)
      prefixes = [] of String
      offset = 0

      while marker = content.index("setApplicationDestinationPrefixes", offset)
        offset = marker + 33
        next unless method_call_name?(content, marker, 33)

        open_idx = content.index('(', marker)
        next unless open_idx
        close_idx = JavaEngine.find_matching_paren(content, open_idx)
        next unless close_idx

        args = content[(open_idx + 1)...close_idx]
        top_level_arguments(args).each do |arg|
          if arg.starts_with?('{') && arg.ends_with?('}')
            top_level_arguments(arg[1...-1]).each do |entry|
              if prefix = resolve_router_path(entry, constants)
                prefixes << prefix
              end
            end
          elsif prefix = resolve_router_path(arg, constants)
            prefixes << prefix
          end
        end
      end

      prefixes
    end
  end
end
