require "../../../models/analyzer"
require "../../engines/spring_annotation_support"
require "../../../miniparsers/kotlin_route_extractor_ts"
require "../../../miniparsers/kotlin_parameter_extractor_ts"
require "../../../miniparsers/kotlin_callee_extractor"
require "../../../miniparsers/kotlin_source_mask"
require "../../engines/java_engine"
require "../../engines/kotlin_engine"
require "../../../utils/utils.cr"
require "../../../utils/path_scope"
require "../../../utils/url_path"
require "../../../utils/jvm_literal"
require "../../../utils/spring_property_path"

module Analyzer::Kotlin
  class Spring < Analyzer
    analyzer_for "kotlin_spring"

    include Analyzer::Java::JavaEngine
    include Analyzer::Java::SpringAnnotationSupport

    KOTLIN_EXTENSION = "kt"
    alias SpringRoute = Noir::TreeSitterKotlinRouteExtractor::Route

    # Constructor-injected receiver types by (file, class): each lookup
    # walks the whole tree, and every handler in a controller asks for
    # the same class.
    @injected_receiver_types = Hash(Tuple(String, String), Hash(String, String)).new
    # Composed mappings by simple name, for names one annotation type
    # declares; names several share resolve per file through its imports.
    @meta_mappings = Noir::TreeSitterKotlinRouteExtractor::MetaMappings.new
    @meta_candidates = Noir::TreeSitterKotlinRouteExtractor::MetaCandidates.new
    @jvm_source_files : Array(String)? = nil
    @jvm_identifier_index : Hash(String, Tuple(Int32, String))? = nil

    SPRING_FRAMEWORK_CALLEE_NAMES = Set{
      "ok", "created", "accepted", "noContent", "notFound", "badRequest",
      "status", "body", "build", "buildAndAwait", "bodyValueAndAwait",
      "linkTo", "methodOn", "println", "toString", "toLong", "toInt",
      "toDouble", "toFloat", "toBoolean", "Integer.parseInt", "Long.parseLong",
      "UUID.fromString", "UUID.randomUUID", "uriBuilder.path", "let", "also", "apply", "run", "with", "listOf",
      "isEmpty", "isNotEmpty", "mutableListOf", "mutableSetOf", "mutableMapOf", "setOf", "mapOf",
      "emptyList", "emptySet", "emptyMap", "compareByDescending", "require", "requireNotNull", "check",
      "checkNotNull",
      "Instant.now", "LocalDate.now", "LocalDateTime.now", "OffsetDateTime.now", "ZonedDateTime.now",
      "SecurityContextHolder.getContext", "Thread.sleep", "Random.nextLong", "ResponseEntity",
      "coroutineScope", "async", "await",
      "incrementAndGet", "getAndIncrement", "delay",
      "Optional.of", "Optional.ofNullable", "Optional.empty",
      "java.util.Optional.of", "java.util.Optional.ofNullable", "java.util.Optional.empty",
    }

    SPRING_FRAMEWORK_CALLEE_PREFIXES = [
      "log.",
      "logger.",
      "req.",
      "request.",
      "response.",
      "ServerResponse.",
      "ResponseEntity.",
      "BodyInserters.",
      "CollectionModel.",
      "URI.",
      "Mono.",
      "Flux.",
    ]

    # File-classification gates use one precompiled regex scan instead
    # of several `String#includes?` calls per Kotlin source.
    SPRING_MAPPING_ANNOTATION_RE = Regex.union(
      "@RequestMapping", "@GetMapping", "@PostMapping", "@PutMapping", "@DeleteMapping", "@PatchMapping"
    )
    STOMP_ROUTE_MARKER_RE       = Regex.union("addEndpoint", "addHandler", "@MessageMapping", "@SubscribeMapping")
    GRAPHQL_ROUTE_MARKER_RE     = Regex.union("@QueryMapping", "@MutationMapping", "@SubscriptionMapping", "@SchemaMapping")
    FUNCTIONAL_ROUTER_MARKER_RE = /(?:coRouter|\brouter\s*[({\/]|RouterFunctions)/
    CONTROLLER_ANNOTATION_RE    = Regex.union("RestController", "Controller")
    CLASS_OR_OBJECT_RE          = Regex.union("class", "object")
    SPRING_ROUTE_MARKER_RE      = Regex.union(
      [SPRING_MAPPING_ANNOTATION_RE, STOMP_ROUTE_MARKER_RE, GRAPHQL_ROUTE_MARKER_RE,
       FUNCTIONAL_ROUTER_MARKER_RE, CONTROLLER_ANNOTATION_RE, "PredicateSpec.", ".path("] of Regex | String
    )
    JVM_SOURCE_IDENTIFIER_RE = /\b([A-Za-z_][A-Za-z0-9_]*)\b/
    SIMPLE_IDENTIFIER_RE     = /\A[A-Za-z_][A-Za-z0-9_]*\z/

    def self.spring_route_marker_in_code?(content : String) : Bool
      content.matches?(SPRING_ROUTE_MARKER_RE)
    end

    def self.source_has_route_marker?(content : String) : Bool
      return false unless spring_route_marker_in_code?(content)
      spring_route_marker_in_code?(Noir::KotlinSourceMask.visible(content))
    end

    def self.potential_functional_router_file?(content : String) : Bool
      return false unless content.matches?(FUNCTIONAL_ROUTER_MARKER_RE)
      Noir::KotlinSourceMask.visible(content).matches?(FUNCTIONAL_ROUTER_MARKER_RE)
    end

    def self.companion_object_names(content : String) : Array(String)
      return [] of String unless content.includes?("companion")
      names = [] of String
      Noir::KotlinSourceMask.visible(content).scan(COMPANION_NAME_RE) { |match| names << match[1] }
      names
    end

    def self.potential_kotlin_annotation_declaration?(content : String) : Bool
      return false unless content.includes?("annotation")
      Noir::KotlinSourceMask.visible(content).matches?(/\bannotation\s+class\b/)
    end

    private struct SpringInterfaceRouteEntry
      getter route : SpringRoute
      getter path : String
      getter source : String
      getter package_name : String

      def initialize(@route, @path, @source, @package_name)
      end
    end

    private struct SpringMethodEntry
      getter path : String
      getter source : String
      getter package_name : String
      getter class_name : String
      getter method_name : String
      getter line : Int32

      def initialize(@path, @source, @package_name, @class_name, @method_name, @line)
      end
    end

    private struct SpringMethodIndex
      getter by_package : Hash(String, Hash(String, Hash(String, Array(SpringMethodEntry))))
      getter by_fqcn : Hash(String, Hash(String, Array(SpringMethodEntry)))
      getter by_supertype : Hash(String, Hash(String, Array(SpringMethodEntry)))
      getter by_supertype_fqcn : Hash(String, Hash(String, Array(SpringMethodEntry)))

      def initialize
        @by_package = Hash(String, Hash(String, Hash(String, Array(SpringMethodEntry)))).new
        @by_fqcn = Hash(String, Hash(String, Array(SpringMethodEntry))).new
        @by_supertype = Hash(String, Hash(String, Array(SpringMethodEntry))).new
        @by_supertype_fqcn = Hash(String, Hash(String, Array(SpringMethodEntry))).new
      end

      def add(package_name : String,
              class_name : String,
              method_name : String,
              entry : SpringMethodEntry,
              supertype_names : Array(String) = [] of String,
              supertype_fqcns : Array(String) = [] of String)
        package_classes = @by_package[package_name] ||= Hash(String, Hash(String, Array(SpringMethodEntry))).new
        class_methods = package_classes[class_name] ||= Hash(String, Array(SpringMethodEntry)).new
        class_methods[method_name] ||= [] of SpringMethodEntry
        class_methods[method_name] << entry

        unless package_name.empty?
          fqcn_methods = @by_fqcn["#{package_name}.#{class_name}"] ||= Hash(String, Array(SpringMethodEntry)).new
          fqcn_methods[method_name] ||= [] of SpringMethodEntry
          fqcn_methods[method_name] << entry
        end

        supertype_names.each do |supertype|
          next if supertype.empty?
          methods = @by_supertype[supertype] ||= Hash(String, Array(SpringMethodEntry)).new
          methods[method_name] ||= [] of SpringMethodEntry
          methods[method_name] << entry
        end

        supertype_fqcns.each do |supertype|
          next if supertype.empty?
          methods = @by_supertype_fqcn[supertype] ||= Hash(String, Array(SpringMethodEntry)).new
          methods[method_name] ||= [] of SpringMethodEntry
          methods[method_name] << entry
        end
      end
    end

    private struct SpringInterfaceRouteIndex
      getter by_package : Hash(String, Hash(String, Array(SpringInterfaceRouteEntry)))
      getter by_fqcn : Hash(String, Array(SpringInterfaceRouteEntry))

      def initialize
        @by_package = Hash(String, Hash(String, Array(SpringInterfaceRouteEntry))).new
        @by_fqcn = Hash(String, Array(SpringInterfaceRouteEntry)).new
      end

      def add(package_name : String, interface_name : String, entry : SpringInterfaceRouteEntry)
        package_routes = @by_package[package_name] ||= Hash(String, Array(SpringInterfaceRouteEntry)).new
        package_routes[interface_name] ||= [] of SpringInterfaceRouteEntry
        package_routes[interface_name] << entry

        unless package_name.empty?
          @by_fqcn["#{package_name}.#{interface_name}"] ||= [] of SpringInterfaceRouteEntry
          @by_fqcn["#{package_name}.#{interface_name}"] << entry
        end
      end
    end

    def analyze
      string_constants_by_base = Hash(String, Hash(String, String)).new do |hash, key|
        hash[key] = Hash(String, String).new
      end
      local_string_constants = Hash(String, Hash(String, String)).new
      dto_builder = Noir::TreeSitterKotlinDtoIndex.new
      include_callee = callees_needed?
      handler_reference_possible = false

      file_list = spring_kotlin_files(get_files_by_extension(".kt"))
      path_configs = path_configs_for(file_list)
      file_list.each do |path|
        content = read_file_content(path)
        # Without callee enrichment, only a callable reference can need
        # another file's handler. Inline routers use their own syntax tree.
        handler_reference_possible ||= !include_callee && content.includes?("::") && kotlin_functional_router_file?(content)
        constants = Noir::TreeSitterKotlinRouteExtractor.extract_string_constants(content)
        local_string_constants[path] = constants
        self.class.companion_object_names(content).each { |name| @companion_names << name }
        base_constants = string_constants_by_base[configured_base_for(path)]
        constants.each do |name, value|
          base_constants[name] ||= value
        end
      end

      # Kotlin reads Java `static final String`s too (`BaseService.GROUP`,
      # or `GROUP` through an import). Those keys are always qualified, so
      # they only fill names no Kotlin file declared.
      referenced_java_constants(file_list).each do |path, constants|
        next unless base_constants = string_constants_by_base[configured_base_for(path)]?
        constants.each do |name, value|
          base_constants[name] ||= value if name.includes?('.')
        end
      end

      # Resolve `$OTHER_CONST` interpolations now that every file's
      # constants are collected, so a shared `Paths.kt` chain like
      # `const val STATIC_URL = "$PUBLIC_URL/static"` yields `/public/static`.
      # Constants stay scoped per configured base so a monorepo's modules do
      # not leak path constants into one another (#1940).
      string_constants_by_base.each do |base, constants|
        string_constants_by_base[base] = Noir::TreeSitterKotlinRouteExtractor.expand_constant_interpolations(constants)
      end
      owners_by_base = string_constants_by_base.transform_values { |constants| constants_by_owner(constants) }
      # Each file's own map is consulted first, so it needs the cross-file
      # values too: `const val ITEM = "$BASE/item"` with `BASE` declared in
      # another file is still `$BASE/item` there.
      local_string_constants = local_string_constants.to_h do |path, constants|
        base_constants = string_constants_by_base[configured_base_for(path)]
        expanded = Noir::TreeSitterKotlinRouteExtractor.expand_constant_interpolations(constants, base_constants)
        seed_imported_constants(read_file_content(path), base_constants, owners_by_base[configured_base_for(path)], expanded)
        {path, expanded}
      end

      # Cross-module indexes (interface inheritance, STOMP destinations)
      # legitimately span build modules, so they resolve against the merged
      # view of every base; in a single-base scan this is just the one map.
      string_constants = merge_string_constants(string_constants_by_base)
      collect_meta_mappings(file_list, string_constants, local_string_constants)
      interface_route_index, method_index = collect_spring_indexes(
        file_list, string_constants, local_string_constants, include_callee || handler_reference_possible
      )
      stomp_prefixes = stomp_application_prefixes_for(file_list, string_constants, local_string_constants)
      graphql_paths = graphql_paths_for(file_list, path_configs)

      spring_properties = path_configs.keys.to_h { |root| {root, spring_config_values_for(root)} }
      path_configs.each do |root, config|
        @result.concat(spring_provided_endpoints(root, spring_properties[root], config.web_base_path))
      end

      file_list.each do |path|
        project_root = project_root_for(path)
        base_constants = string_constants_by_base[configured_base_for(path)]? || Hash(String, String).new
        @result.concat(spring_security_endpoints(path, (path_configs[project_root]? || SpringPathConfig.new).filter_base_path))
        process_kotlin_file(
          path, dto_builder, path_configs, base_constants, local_string_constants[path]?,
          interface_route_index, method_index, stomp_prefixes[project_root]? || [""], graphql_paths[project_root]? || "/graphql",
          spring_properties[project_root]? || {} of String => String
        )
      end

      resolve_spring_annotations
      Fiber.yield
      @result
    end

    # Merge the per-base constant maps into a single lookup for cross-module
    # resolution. First value wins, matching the per-base accumulation order;
    # in the common single-base scan this is a cheap copy of the one map.
    private def merge_string_constants(by_base : Hash(String, Hash(String, String))) : Hash(String, String)
      merged = Hash(String, String).new
      by_base.each_value do |constants|
        constants.each do |name, value|
          merged[name] ||= value
        end
      end
      merged
    end

    KOTLIN_IMPORT_RE  = /^[ \t]*import[ \t]+([\w.]+)(\*)?(?:[ \t]+as[ \t]+(\w+))?/m
    KOTLIN_PACKAGE_RE = /^[ \t]*package[ \t]+([\w.]+)/m

    # Puts the constants the file can read unqualified into its own map,
    # ranked the way Kotlin resolves a simple name: the file's declarations,
    # explicit imports (`import com.ex.BaseService.GROUP`, a Java
    # `static final` or a Kotlin `const val`), the file's package, then star
    # imports (`import com.ex.Paths.*`). Binding each name to its owner beats
    # whichever file happened to declare a `GROUP` first. A package or star
    # scope can hold thousands of constants, so only the names this file
    # spells are copied.
    private def seed_imported_constants(content : String,
                                        project_constants : Hash(String, String),
                                        owners : Hash(String, Hash(String, String)),
                                        constants : Hash(String, String)) : Nil
      return if owners.empty?
      scopes = [] of Hash(String, String)
      code = Noir::KotlinSourceMask.visible_declarations(content)
      code.scan(KOTLIN_IMPORT_RE) do |match|
        qualified = match[1]
        if match[2]?
          owners[qualified.rchop('.')]?.try { |scope| scopes << scope }
        elsif (dot = qualified.rindex('.')) && (value = imported_constant(qualified, project_constants))
          constants[match[3]? || qualified[(dot + 1)..]] ||= value
        end
      end
      if scope = code.match(KOTLIN_PACKAGE_RE).try { |match| owners[match[1]]? }
        scopes.unshift(scope)
      end
      return if scopes.empty?

      spelled = Set(String).new
      code.scan(KOTLIN_IDENTIFIER_RE) { |match| spelled << match[0] }
      spelled.each do |name|
        next if constants.has_key?(name)
        scopes.each do |candidates|
          if value = candidates[name]?
            constants[name] = value
            break
          end
        end
      end
    end

    KOTLIN_IDENTIFIER_RE = /\b[A-Za-z_][A-Za-z0-9_]*/

    # A companion's constants are indexed under its class, so
    # `Holder.Companion.NAME` / `Holder.Named.NAME` (declared
    # `companion object Named`) falls back to `Holder.NAME`.
    private def imported_constant(qualified : String, table : Hash(String, String)) : String?
      if value = table[qualified]?
        return value
      end
      return unless (last = qualified.rindex('.')) && last > 0 && (prev = qualified.rindex('.', last - 1))
      return unless @companion_names.includes?(qualified[(prev + 1)...last])
      table["#{qualified[0...prev]}#{qualified[last..]}"]?
    end

    COMPANION_NAME_RE = /\bcompanion[ \t]+object[ \t]+([A-Za-z_][A-Za-z0-9_]*)/
    @companion_names = Set{"Companion"}

    # The constants each owner declares: `com.ex.Paths` for
    # `com.ex.Paths.BASE`, `com.ex` for a top-level `com.ex.TOP`.
    private def constants_by_owner(constants : Hash(String, String)) : Hash(String, Hash(String, String))
      owners = Hash(String, Hash(String, String)).new
      constants.each do |key, value|
        next unless dot = key.rindex('.')
        (owners[key[0...dot]] ||= Hash(String, String).new)[key[(dot + 1)..]] ||= value
      end
      owners
    end

    # Constants of the Java classes some Kotlin file names (an import
    # segment or a `Type.` reference), by Java file. Only those are parsed:
    # a Kotlin module beside thousands of Java files names few of them.
    private def referenced_java_constants(kotlin_files : Array(String)) : Hash(String, Hash(String, String))
      result = Hash(String, Hash(String, String)).new
      java_by_name = Hash(String, Array(String)).new
      get_files_by_extension(".java").each do |file|
        next if Analyzer::Java::JavaEngine.test_path?(base_relative_path(file))
        (java_by_name[File.basename(file, ".java")] ||= [] of String) << file
      end
      return result if java_by_name.empty?

      wanted = Set(String).new
      kotlin_files.each do |path|
        KotlinEngine.referenced_java_type_names(read_file_content(path)).each do |name|
          java_by_name[name]?.try { |files| wanted.concat(files) }
        end
      end
      wanted.each do |file|
        content = read_file_content(file)
        next unless content_matches?(content, JAVA_STRING_CONSTANT_RE)
        result[file] = Noir::TreeSitterJavaRouteExtractor.extract_string_constants(content)
      end
      result
    end

    private def spring_kotlin_files(files : Array(String)) : Array(String)
      files.select do |path|
        path.ends_with?(".#{KOTLIN_EXTENSION}") &&
          !KotlinEngine.test_path?(base_relative_path(path))
      end
    end

    # The interface and method indexes often inspect the same Kotlin source.
    # Collect both from one tree-sitter parse instead of walking the file list
    # twice and parsing overlapping files twice.
    private def collect_spring_indexes(file_list : Array(String),
                                       string_constants : Hash(String, String),
                                       local_string_constants : Hash(String, Hash(String, String)),
                                       collect_methods : Bool) : Tuple(SpringInterfaceRouteIndex, SpringMethodIndex)
      interface_index = SpringInterfaceRouteIndex.new
      method_index = SpringMethodIndex.new

      file_list.each do |path|
        content = read_file_content(path)
        interface_candidate = (content.includes?("interface") || content.includes?("abstract")) && kotlin_spring_mapping_route_file?(content)
        method_candidate = collect_methods && content.includes?("fun") && content.matches?(CLASS_OR_OBJECT_RE)
        next unless interface_candidate || method_candidate

        code = Noir::KotlinSourceMask.visible(content)
        interface_candidate = (code.includes?("interface") || code.includes?("abstract")) && kotlin_spring_mapping_route_file?(code)
        method_candidate = collect_methods && code.includes?("fun") && code.matches?(CLASS_OR_OBJECT_RE)
        next unless interface_candidate || method_candidate

        Noir::TreeSitter.parse_kotlin(content) do |root|
          package_name = Noir::TreeSitterKotlinParameterExtractor.extract_package_name_from(root, content)

          if interface_candidate
            Noir::TreeSitterKotlinRouteExtractor.extract_interface_routes_from(
              root, content, string_constants, local_string_constants[path]?, meta_mappings_for(content)
            ).each do |interface_name, routes|
              routes.each do |route|
                interface_index.add(package_name, interface_name, SpringInterfaceRouteEntry.new(route, path, content, package_name))
              end
            end
          end

          if method_candidate
            imports = Noir::TreeSitterKotlinParameterExtractor.extract_imports_from(root, content)
            supertypes_by_class = class_supertypes_by_name(root, content, package_name, imports)
            Noir::TreeSitterKotlinParameterExtractor.index_functions_from(root, content).each do |key, node|
              parts = key.split("#", 2)
              next unless parts.size == 2
              class_name = parts[0]
              method_name = parts[1]
              next if class_name.empty? || method_name.empty? || method_name.includes?('@')

              supertype_fqcns = supertypes_by_class[class_name]? || [] of String
              supertype_names = supertype_fqcns.map(&.split('.').last)
              supertype_names.uniq!
              entry = SpringMethodEntry.new(
                path, content, package_name, class_name, method_name,
                Noir::TreeSitter.node_start_row(node) + 1
              )
              method_index.add(package_name, class_name, method_name, entry, supertype_names, supertype_fqcns)
            end
          end
        end
      end

      {interface_index, method_index}
    end

    private def class_supertypes_by_name(root : LibTreeSitter::TSNode,
                                         source : String,
                                         package_name : String,
                                         imports : Array(Noir::ImportGraph::ImportRef)) : Hash(String, Array(String))
      results = Hash(String, Array(String)).new
      walk_kotlin_nodes(root) do |node|
        next unless {"class_declaration", "object_declaration"}.includes?(Noir::TreeSitter.kotlin_node_type(node))
        class_name = kotlin_type_identifier_text(node, source)
        next if class_name.empty?

        supertypes = kotlin_supertype_names(node, source).map do |supertype|
          resolve_kotlin_type_name(supertype, package_name, imports)
        end
        results[class_name] = supertypes.uniq unless supertypes.empty?
      end
      results
    end

    private def kotlin_supertype_names(node : LibTreeSitter::TSNode, source : String) : Array(String)
      names = [] of String
      Noir::TreeSitter.each_named_child(node) do |child|
        next unless Noir::TreeSitter.kotlin_node_type(child).includes?("delegation")

        # Kotlin represents implemented interfaces as bare `user_type`
        # delegation specifiers. Constructor invocations (`Base()`)
        # are superclass calls and are not useful for DI-interface
        # method expansion here.
        Noir::TreeSitter.each_named_child(child) do |sub|
          next unless Noir::TreeSitter.kotlin_node_type(sub) == "user_type"
          names << simple_kotlin_type_name(Noir::TreeSitter.node_text(sub, source))
        end
      end
      names.reject!(&.empty?)
      names.uniq!
      names
    end

    private def simple_kotlin_type_name(type_name : String) : String
      type_name
        .gsub(/\s+/, "")
        .split('<').first
        .split('(').first
    end

    private def resolve_kotlin_type_name(type_name : String,
                                         package_name : String,
                                         imports : Array(Noir::ImportGraph::ImportRef)) : String
      return type_name if type_name.includes?(".")

      imports.each do |import_name|
        next if import_name.wildcard?
        return import_name.path if import_name.path.ends_with?(".#{type_name}")
      end

      "#{package_name}.#{type_name}"
    end

    private def visible_interface_routes(index : SpringInterfaceRouteIndex,
                                         package_name : String,
                                         imports : Array(Noir::ImportGraph::ImportRef),
                                         interface_name : String) : Array(SpringInterfaceRouteEntry)
      routes = [] of SpringInterfaceRouteEntry
      seen = Set(String).new

      add_interface_routes(routes, seen, index.by_package[package_name]?.try(&.[interface_name]?))

      imports.each do |import_name|
        path = import_name.path
        if import_name.wildcard?
          add_interface_routes(routes, seen, index.by_package[path]?.try(&.[interface_name]?))
        elsif path.ends_with?(".#{interface_name}")
          add_interface_routes(routes, seen, index.by_fqcn[path]?)
        end
      end

      routes
    end

    private def visible_method_entries(index : SpringMethodIndex,
                                       package_name : String,
                                       imports : Array(Noir::ImportGraph::ImportRef),
                                       class_name : String,
                                       method_name : String) : Array(SpringMethodEntry)
      entries = [] of SpringMethodEntry
      seen = Set(String).new

      add_method_entries(entries, seen, index.by_package[package_name]?.try(&.[class_name]?).try(&.[method_name]?))

      imports.each do |import_name|
        path = import_name.path
        if import_name.wildcard?
          add_method_entries(entries, seen, index.by_package[path]?.try(&.[class_name]?).try(&.[method_name]?))
        elsif path.ends_with?(".#{class_name}")
          add_method_entries(entries, seen, index.by_fqcn[path]?.try(&.[method_name]?))
        end
      end

      if entries.empty?
        add_method_entries(entries, seen, index.by_supertype[resolve_kotlin_type_name(class_name, package_name, imports).split('.').last]?.try(&.[method_name]?))
        imports.each do |import_name|
          path = import_name.path
          if import_name.wildcard?
            add_method_entries(entries, seen, index.by_supertype_fqcn["#{path}.#{class_name}"]?.try(&.[method_name]?))
          elsif path.ends_with?(".#{class_name}")
            add_method_entries(entries, seen, index.by_supertype_fqcn[path]?.try(&.[method_name]?))
          end
        end
      end

      entries
    end

    private def add_method_entries(target : Array(SpringMethodEntry),
                                   seen : Set(String),
                                   entries : Array(SpringMethodEntry)?)
      return unless entries

      entries.each do |entry|
        key = "#{entry.path}:#{entry.class_name}##{entry.method_name}:#{entry.line}"
        next if seen.includes?(key)
        seen << key
        target << entry
      end
    end

    # Whether `name` appears in any Kotlin or Java source but `path`, where it
    # may mount a route-builder helper under a prefix this file cannot see.
    private def name_used_in_other_source?(name : String, path : String) : Bool
      sources = @jvm_source_files ||= get_files_by_extensions([".kt", ".kts", ".java"]).select do |file|
        next false unless file.ends_with?(".kt") || file.ends_with?(".kts") || file.ends_with?(".java")
        relative_path = base_relative_path(file)
        !KotlinEngine.test_path?(relative_path) && !Analyzer::Java::JavaEngine.test_path?(relative_path)
      end

      if name.matches?(SIMPLE_IDENTIFIER_RE)
        count, first_path = jvm_identifier_index(sources)[name]? || return false
        count > 1 || first_path != path
      else
        word = /\b#{Regex.escape(name)}\b/
        sources.any? { |file| file != path && read_file_content(file).matches?(word) }
      end
    end

    # Router builder names are checked for every file that declares one.
    # Index source identifiers once so a project with many builder files
    # does not rescan every source file for each name.
    private def jvm_identifier_index(sources : Array(String)) : Hash(String, Tuple(Int32, String))
      @jvm_identifier_index ||= begin
        index = Hash(String, Tuple(Int32, String)).new
        sources.each do |file|
          identifiers = Set(String).new
          source = Noir::KotlinSourceMask.visible(read_file_content(file))
          source.scan(JVM_SOURCE_IDENTIFIER_RE) { |match| identifiers << match[1] }
          identifiers.each do |identifier|
            if entry = index[identifier]?
              index[identifier] = {entry[0] + 1, entry[1]}
            else
              index[identifier] = {1, file}
            end
          end
        end
        index
      end
    end

    private def stomp_route_file?(content : String) : Bool
      content.matches?(STOMP_ROUTE_MARKER_RE)
    end

    private def graphql_route_file?(content : String) : Bool
      content.matches?(GRAPHQL_ROUTE_MARKER_RE)
    end

    private def kotlin_functional_router_file?(content : String) : Bool
      self.class.potential_functional_router_file?(content)
    end

    private def kotlin_spring_route_candidate_file?(content : String) : Bool
      dynamic_candidate = @meta_mappings.each_key.any? { |name| content.includes?("@#{name}") } ||
                          @meta_candidates.each_key.any? { |name| content.includes?("@#{name}") }
      return false unless self.class.spring_route_marker_in_code?(content) || dynamic_candidate

      code = Noir::KotlinSourceMask.visible(content)
      self.class.spring_route_marker_in_code?(code) ||
        @meta_mappings.each_key.any? { |name| code.includes?("@#{name}") } ||
        @meta_candidates.each_key.any? { |name| code.includes?("@#{name}") }
    end

    private def collect_meta_mappings(file_list : Array(String),
                                      string_constants : Hash(String, String),
                                      local_string_constants : Hash(String, Hash(String, String)))
      declared = Noir::TreeSitterKotlinRouteExtractor::MetaCandidates.new
      file_list.each do |path|
        content = read_file_content(path)
        next unless self.class.potential_kotlin_annotation_declaration?(content)
        code = Noir::KotlinSourceMask.visible(content)
        package, names = Noir::TreeSitterKotlinRouteExtractor.annotation_declarations(content)
        mappings = Noir::TreeSitterKotlinRouteExtractor::MetaMappings.new
        if code.matches?(/\bannotation\s+class\b/) && code.matches?(SPRING_MAPPING_ANNOTATION_RE)
          Noir::TreeSitter.parse_kotlin(content) do |root|
            Noir::TreeSitterKotlinRouteExtractor.extract_meta_mappings_from(
              root, content, mappings, string_constants, local_string_constants[path]? || Hash(String, String).new
            )
          end
        end
        (names | mappings.keys).each { |name| (declared[name] ||= [] of Tuple(String, Noir::TreeSitterKotlinRouteExtractor::MetaMapping?)) << {package, mappings[name]?} }
      end
      return if declared.each_value.all?(&.all?(&.[1].nil?))
      # A Kotlin use can name a Java annotation type too.
      get_files_by_extension(".java").each do |path|
        next if Analyzer::Java::JavaEngine.test_path?(base_relative_path(path))
        content = read_file_content(path)
        next unless content.includes?("@interface")
        package, names = Noir::TreeSitterKotlinRouteExtractor.annotation_declarations(content)
        names.each { |name| declared[name] << {package, nil} if declared.has_key?(name) }
      end
      declared.each do |name, entries|
        first = entries.first[1]
        if entries.all? { |entry| entry[1] == first }
          @meta_mappings[name] = first if first
        else
          @meta_candidates[name] = entries
        end
      end
    end

    private def kotlin_spring_mapping_route_file?(content : String) : Bool
      content.matches?(SPRING_MAPPING_ANNOTATION_RE) ||
        @meta_mappings.each_key.any? { |name| content.includes?("@#{name}") } ||
        @meta_candidates.each_key.any? { |name| content.includes?("@#{name}") }
    end

    private def meta_mappings_for(content : String) : Noir::TreeSitterKotlinRouteExtractor::MetaMappings
      Noir::TreeSitterKotlinRouteExtractor.meta_mappings_for_source(content, @meta_mappings, @meta_candidates)
    end

    private def spring_gateway_route_file?(content : String) : Bool
      content.includes?("PredicateSpec.") && content.includes?(".path(")
    end

    private def spring_controller_interface_candidate_file?(content : String) : Bool
      content.matches?(CONTROLLER_ANNOTATION_RE)
    end

    private def stomp_application_prefixes_for(file_list : Array(String),
                                               string_constants : Hash(String, String),
                                               local_string_constants : Hash(String, Hash(String, String))) : Hash(String, Array(String))
      prefixes = Hash(String, Array(String)).new

      file_list.each do |path|
        content = read_file_content(path)
        next unless content.includes?("setApplicationDestinationPrefixes")

        collected = Noir::TreeSitterKotlinRouteExtractor.extract_stomp_application_prefixes(
          content, string_constants, local_string_constants[path]?
        )
        next if collected.empty?

        root = project_root_for(path)
        prefixes[root] ||= [] of String
        prefixes[root].concat(collected)
        prefixes[root] = prefixes[root].uniq
      end

      prefixes
    end

    private def path_configs_for(file_list : Array(String)) : Hash(String, SpringPathConfig)
      configs = Hash(String, SpringPathConfig).new
      project_roots = Set(String).new

      file_list.each do |path|
        project_roots << project_root_for(path)
      end

      project_roots.each do |root|
        configs[root] = spring_path_config(spring_config_values_for(root))
      end

      configs
    end

    private def graphql_paths_for(file_list : Array(String), path_configs : Hash(String, SpringPathConfig)) : Hash(String, String)
      paths = Hash(String, String).new
      roots = Set(String).new
      file_list.each do |path|
        roots << project_root_for(path)
      end

      roots.each do |root|
        graphql_path = graphql_path_from_resources(root) || "/graphql"
        path_config = path_configs[root]? || SpringPathConfig.new
        paths[root] = Noir::URLPath.join_rooted(path_config.web_base_path, graphql_path)
      end

      paths
    end

    private def graphql_path_from_resources(root : String) : String?
      properties_path = File.join(root, "src/main/resources/application.properties")
      if CodeLocator.instance.source_file?(properties_path)
        begin
          read_file_content(properties_path).each_line do |line|
            if match = line.match(/^\s*spring\.graphql\.path\s*=\s*(\S+)/)
              return Noir::URLPath.normalize(match[1].strip, empty: "/graphql")
            end
          end
        rescue
        end
      end

      yml_path = File.join(root, "src/main/resources/application.yml")
      yaml_path = File.join(root, "src/main/resources/application.yaml")
      [yml_path, yaml_path].each do |path|
        next unless CodeLocator.instance.source_file?(path)
        begin
          config = YAML.parse(read_file_content(path))
          spring = config["spring"]
          next unless spring
          graphql = spring["graphql"]
          next unless graphql
          configured_path = graphql["path"]
          return Noir::URLPath.normalize(configured_path.as_s.strip, empty: "/graphql") if configured_path
        rescue
        end
      end

      nil
    end

    private def graphql_params(route : Noir::TreeSitterKotlinRouteExtractor::GraphqlRoute,
                               class_fields : Hash(String, Array(Noir::TreeSitterKotlinParameterExtractor::FieldInfo))) : Array(Param)
      params = [] of Param
      route.arguments.each do |arg|
        type_name = graphql_argument_type_name(arg[:type])
        if fields = class_fields[type_name]?
          fields.each do |field|
            next if field.server_managed?
            push_param_once(params, graphql_input_field_param(field, arg[:name]))
          end
        else
          push_param_once(params, Param.new(arg[:name], "", "json"))
        end
      end

      doc_param_name = "graphql_#{route.operation_keyword}_#{route.field_name}"
      params << Param.new(doc_param_name, graphql_operation_document(route), "json")
      params
    end

    private def graphql_argument_type_name(raw_type : String) : String
      type_name = raw_type.strip
      3.times do
        match = type_name.match(/^(?:[A-Za-z_][A-Za-z0-9_.]*\.)?(?:List|MutableList|Set|MutableSet|Collection|Iterable|Array|Sequence|Flow)\s*<\s*(.+)\s*>\??$/)
        break unless match
        type_name = match[1].strip
      end

      type_name
        .split('.').last
        .gsub(/[^A-Za-z0-9_]/, "")
    end

    private def push_param_once(params : Array(Param), param : Param)
      return if params.any? { |existing| existing.name == param.name && existing.param_type == param.param_type }
      params << param
    end

    private def graphql_input_field_param(field : Noir::TreeSitterKotlinParameterExtractor::FieldInfo,
                                          argument_name : String) : Param
      name = argument_name == "input" ? field.name : "#{argument_name}.#{field.name}"
      param = Param.new(name, field.literal_default, "json")
      param.add_tag(Tag.new("graphql-input-field", argument_name, "kotlin_spring_graphql_analyzer"))
      param
    end

    private def graphql_operation_document(route : Noir::TreeSitterKotlinRouteExtractor::GraphqlRoute) : String
      if route.operation_keyword == "field"
        if route.arguments.empty?
          "field #{route.root_kind}.#{route.field_name}"
        else
          var_decls = route.arguments.map { |arg| "$#{arg[:name]}: #{arg[:type]}" }.join(", ")
          "field #{route.root_kind}.#{route.field_name}(#{var_decls})"
        end
      elsif route.arguments.empty?
        "#{route.operation_keyword} { #{route.field_name} }"
      else
        var_decls = route.arguments.map { |arg| "$#{arg[:name]}: #{arg[:type]}" }.join(", ")
        call_args = route.arguments.map { |arg| "#{arg[:name]}: $#{arg[:name]}" }.join(", ")
        "#{route.operation_keyword}(#{var_decls}) { #{route.field_name}(#{call_args}) }"
      end
    end

    # Tree-sitter pipeline: route discovery, parameter extraction,
    # `consumes = ...`, and DTO cross-file resolution all run on the
    # vendored Kotlin grammar — no `KotlinParser` / `KotlinLexer`.
    private def process_kotlin_file(path : String,
                                    dto_builder : Noir::TreeSitterKotlinDtoIndex,
                                    path_configs : Hash(String, SpringPathConfig),
                                    string_constants : Hash(String, String),
                                    local_string_constants : Hash(String, String)?,
                                    interface_route_index : SpringInterfaceRouteIndex,
                                    method_index : SpringMethodIndex,
                                    stomp_application_prefixes : Array(String),
                                    graphql_path : String,
                                    spring_properties : Hash(String, String))
      include_callee = callees_needed?
      content = read_file_content(path)
      return unless kotlin_spring_route_candidate_file?(content)

      # Single tree-sitter parse for the whole file — every
      # extraction below pulls from the same root so a controller
      # with N routes pays for 1 parse instead of the previous
      # 4 + 2N. Same shape as the Java Spring analyzer's
      # parse-once pipeline.
      Noir::TreeSitter.parse_kotlin(content) do |root|
        package_name = Noir::TreeSitterKotlinParameterExtractor.extract_package_name_from(root, content)
        imports = Noir::TreeSitterKotlinParameterExtractor.extract_imports_from(root, content)

        project_root = project_root_for(path)
        webflux_base_path = (path_configs[project_root]? || SpringPathConfig.new).web_base_path
        file_meta_mappings = meta_mappings_for(content)

        routes = Noir::TreeSitterKotlinRouteExtractor.extract_routes_from(
          root, content, string_constants, local_string_constants,
          spring6_module?(project_root) ? spring_inert_annotations(path) : nil, file_meta_mappings,
          ->(name : String) { name_used_in_other_source?(name, path) },
          include_inline_callees: include_callee
        )
        implementations = Noir::TreeSitterKotlinRouteExtractor.extract_controller_interface_implementations_from(
          root, content, string_constants, local_string_constants, file_meta_mappings
        )
        stomp_routes =
          if stomp_route_file?(content)
            Noir::TreeSitterKotlinRouteExtractor.extract_stomp_routes_from(
              root, content, string_constants, local_string_constants, stomp_application_prefixes,
              spring_inert_annotations(path)
            )
          else
            [] of SpringRoute
          end
        graphql_routes =
          if graphql_route_file?(content)
            Noir::TreeSitterKotlinRouteExtractor.extract_graphql_routes_from(
              root, content, string_constants, local_string_constants
            )
          else
            [] of Noir::TreeSitterKotlinRouteExtractor::GraphqlRoute
          end
        next if routes.empty? && implementations.empty? && stomp_routes.empty? && graphql_routes.empty?

        index_spring_annotations(root, content, path)
        dto_index = with_jackson_defaults(dto_builder.build_for_with_root(path, content, root), path)
        method_nodes = Noir::TreeSitterKotlinParameterExtractor.index_functions_from(root, content)
        file_callees = Noir::KotlinCalleeExtractor::FileCallees.new(root, content, path)

        stomp_routes.each do |route|
          route_path = route.verb == "GET" ? Noir::URLPath.join_rooted(webflux_base_path, route.path) : route.path
          line = route.line + 1
          method = route_method_node(method_nodes, route.class_name, route.method_name, route.line)
          parameters =
            if method
              Noir::TreeSitterKotlinParameterExtractor.extract_method_parameters_from_method(
                method, content, "POST", "json", dto_index, string_constants, local_string_constants || Hash(String, String).new,
                resolver_injected_annotations(path), resolver_injected_types(path)
              )
            else
              [] of Param
            end
          endpoint = spring_endpoint(spring_properties, route_path, route.verb, parameters, Details.new(@annotations.bind(PathInfo.new(path, line), route.method_name)))
          endpoint.protocol = "ws"
          route.messaging_destinations.each do |destination|
            endpoint.add_tag(Tag.new("stomp-send-to", destination, "kotlin_spring_stomp_analyzer"))
          end
          attach_method_security_tags(endpoint, method, content, path)

          if include_callee && !(route.class_name.empty? || route.method_name.empty?)
            before_callee_count = endpoint.callees.size
            attach_method_callees(
              endpoint, file_callees, route.class_name, route.method_name, line, method_nodes,
              method_index, package_name, imports
            )
            if endpoint.callees.size == before_callee_count
              handler_line = method ? Noir::TreeSitter.node_start_row(method) + 1 : line
              push_spring_callee(endpoint, "#{route.class_name}.#{route.method_name}", path, handler_line)
            end
          end
          if include_callee && route.verb == "GET" && route.class_name.empty? && route.method_name.empty?
            push_spring_callee(endpoint, route.handler_reference || "StompEndpointRegistry.addEndpoint", path, line)
          end

          @result << endpoint
        end

        graphql_routes.each do |route|
          params = graphql_params(route, dto_index)
          line = route.line + 1
          endpoint = Endpoint.new("#{graphql_path}##{route.root_kind}.#{route.field_name}", "POST", params, Details.new(@annotations.bind(PathInfo.new(path, line), route.method_name)))
          endpoint.mark_resolution("prefix") if graphql_path.includes?("${")
          endpoint.protocol = "ws" if route.root_kind == "Subscription"
          endpoint.add_tag(Tag.new("graphql", "#{route.root_kind}.#{route.field_name}", "kotlin_spring_graphql_analyzer"))
          endpoint.add_tag(Tag.new("graphql-root", route.root_kind, "kotlin_spring_graphql_analyzer"))
          method = route_method_node(method_nodes, route.class_name, route.method_name, route.line)
          attach_method_security_tags(endpoint, method, content, path)

          if include_callee && !(route.class_name.empty? || route.method_name.empty?)
            before_callee_count = endpoint.callees.size
            attach_method_callees(
              endpoint, file_callees, route.class_name, route.method_name, line, method_nodes,
              method_index, package_name, imports
            )
            if endpoint.callees.size == before_callee_count
              resolver_line = method ? Noir::TreeSitter.node_start_row(method) + 1 : line
              push_spring_callee(endpoint, "#{route.class_name}.#{route.method_name}", path, resolver_line)
            end
          end

          @result << endpoint
        end

        # Keep the first verb's binding format for multi-verb mappings.
        # Expanded paths are adjacent. Keep only the last annotated handler
        # and never share the cache across files or functional references.
        first_verb = Hash(UInt32 | Tuple(String, String), String).new
        local_constants = local_string_constants || Hash(String, String).new
        previous = nil.as(HandlerInputs?)
        model_attribute_functions = nil.as(Hash(String, Array(String))?)
        routes.each do |route|
          method = unless route.method_name.empty?
            route_method_node(method_nodes, route.class_name, route.method_name, route.line)
          end
          offset = method.try { |node| LibTreeSitter.ts_node_start_byte(node) }
          # Functional handlers can serve both GET and POST. Only an
          # annotation mapping shares a single constraint format.
          format_verb = if route.handler_reference || route.method_name.empty?
                          route.verb
                        else
                          first_verb[offset || {route.class_name, route.method_name}] ||= route.verb
                        end
          conditions = nil
          parameter_format = nil
          if span = route.inline_span
            parameters = Noir::TreeSitterKotlinParameterExtractor.extract_server_request_parameters_from_lambda(
              root, span, content, route.verb, dto_index, string_constants, local_constants
            )
          elsif route.method_name.empty? || (route.handler_reference && !method)
            # Inline and cross-file handlers cannot have a local mapping.
            parameters = [] of Param
          elsif !route.handler_reference && (cached = previous) && cached.offset == offset
            # Endpoint.new detaches parameters. Conditions are assigned separately.
            parameters = cached.parameters
            conditions = cached.conditions.map(&.detached_copy)
          elsif method
            parameter_format = Noir::TreeSitterKotlinParameterExtractor.extract_consumes_from_method(method, content)
            parameters = Noir::TreeSitterKotlinParameterExtractor.extract_method_parameters_from_method(
              method, content, format_verb, parameter_format, dto_index, string_constants, local_constants,
              resolver_injected_annotations(path), resolver_injected_types(path)
            )
            conditions = Noir::TreeSitterKotlinParameterExtractor.extract_route_conditions_from_method(
              method, content, format_verb, string_constants, local_constants
            )
            if route.handler_reference
              parameters.concat(
                Noir::TreeSitterKotlinParameterExtractor.extract_server_request_parameters_from_method(
                  method, content, format_verb, parameter_format, dto_index, string_constants, local_constants
                )
              )
            elsif offset
              previous = HandlerInputs.new(offset, parameters, conditions)
            end
          else
            parameter_format = Noir::TreeSitterKotlinParameterExtractor.extract_consumes_from(
              root, content, route.class_name, route.method_name
            )
            parameters = Noir::TreeSitterKotlinParameterExtractor.extract_method_parameters_from(
              root, content, route.class_name, route.method_name, format_verb, parameter_format, dto_index,
              string_constants, local_constants, resolver_injected_annotations(path), resolver_injected_types(path)
            )
          end

          base_path = webflux_base_path

          line = route.line + 1
          details = Details.new(@annotations.bind(PathInfo.new(path, line), route.method_name, offset: route.declaration_byte))
          endpoint = spring_endpoint(spring_properties, Noir::URLPath.join_rooted(base_path, route.path), route.verb, parameters, details)
          endpoint.mark_resolution("prefix") if route.prefix_unresolved?
          endpoint.handler = jvm_route_handler(route, path)
          endpoint.route_conditions = conditions if conditions
          attach_method_security_tags(endpoint, method, content, path)

          # Functional router method references can point at a handler
          # class in another file; those are resolved below when callee /
          # AI context enrichment is requested.
          if include_callee && (handler_reference = route.handler_reference)
            endpoint.push_callee(Callee.new(handler_reference, path: path, line: line))
          end
          if include_callee
            before_inline_callee_count = endpoint.callees.size
            route.inline_callees.each do |inline_callee|
              push_spring_callee(endpoint, inline_callee[:name], path, inline_callee[:line])
            end
            if endpoint.callees.size == before_inline_callee_count
              route.inline_callees.each do |inline_callee|
                next unless webflux_response_builder_callee?(inline_callee[:name])

                push_framework_fallback_callee(endpoint, inline_callee[:name], path, inline_callee[:line])
                break
              end
            end
          end

          if include_callee && !(route.class_name.empty? || route.method_name.empty?)
            before_callee_count = endpoint.callees.size
            attach_method_callees(
              endpoint, file_callees, route.class_name, route.method_name, line, method_nodes,
              method_index, package_name, imports
            )
            if !route.handler_reference && endpoint.callees.size == before_callee_count
              handler_line = method ? Noir::TreeSitter.node_start_row(method) + 1 : line
              push_spring_callee(endpoint, "#{route.class_name}.#{route.method_name}", path, handler_line)
            end
            # `@ModelAttribute` functions run before every handler of their
            # controller, so their callees (the lookup a handler then edits)
            # belong to every route of the class.
            model_attribute_functions ||= model_attribute_functions_by_class(method_nodes, content)
            model_attribute_functions[route.class_name]?.try &.each do |function_name|
              next if function_name == route.method_name
              attach_method_callees(
                endpoint, file_callees, route.class_name, function_name, nil, method_nodes,
                method_index, package_name, imports
              )
            end
          end
          attach_cross_file_handler_details(
            endpoint, method_index, package_name, imports, path, route, format_verb, parameter_format, dto_builder, include_callee
          ) if route.handler_reference

          @result << endpoint
        end

        # Group inherited interface routes by their interface source so each
        # interface file is parsed (and its DTO index built) once, even when the
        # interface backs several routes or is implemented by multiple
        # controllers, instead of re-parsing it per inherited route.
        interface_work = Hash(String, Array(Tuple(Noir::TreeSitterKotlinRouteExtractor::ControllerInterfaceImplementation, SpringInterfaceRouteEntry))).new
        implementations.each do |implementation|
          implementation.interface_names.each do |interface_name|
            visible_interface_routes(interface_route_index, package_name, imports, interface_name).each do |entry|
              (interface_work[entry.path] ||= [] of Tuple(Noir::TreeSitterKotlinRouteExtractor::ControllerInterfaceImplementation, SpringInterfaceRouteEntry)) << {implementation, entry}
            end
          end
        end

        interface_work.each_value do |pairs|
          interface_source = pairs.first[1].source
          interface_path = pairs.first[1].path

          Noir::TreeSitter.parse_kotlin(interface_source) do |interface_root|
            index_spring_annotations(interface_root, interface_source, interface_path)
            interface_dto_index = with_jackson_defaults(dto_builder.build_for_with_root(interface_path, interface_source, interface_root), interface_path)

            pairs.each do |implementation, entry|
              entry_route = entry.route
              inherited_path = Noir::URLPath.join_rooted(implementation.path, entry_route.path)

              parameter_format = Noir::TreeSitterKotlinParameterExtractor.extract_consumes_from(
                interface_root, interface_source, entry_route.class_name, entry_route.method_name
              )
              parameters = Noir::TreeSitterKotlinParameterExtractor.extract_method_parameters_from(
                interface_root, interface_source, entry_route.class_name, entry_route.method_name,
                entry_route.verb, parameter_format, interface_dto_index,
                string_constants, local_string_constants || Hash(String, String).new, resolver_injected_annotations(interface_path),
                resolver_injected_types(interface_path)
              )

              base_path = webflux_base_path
              if base_path.ends_with?("/") && inherited_path.starts_with?("/")
                base_path = base_path[..-2]
              end

              implementation_location = PathInfo.new(path, implementation.line + 1)
              declaration = @annotations.bind(PathInfo.new(entry.path, entry_route.line + 1), entry_route.method_name, implementation_location, entry_route.declaration_byte)
              implementation_location.route_evidence = declaration.route_evidence
              details = Details.new(declaration)
              details.add_path(implementation_location)
              endpoint = spring_endpoint(spring_properties, Noir::URLPath.join_rooted(base_path, inherited_path), entry_route.verb, parameters, details)
              endpoint.mark_resolution("prefix") if entry_route.prefix_unresolved? || implementation.prefix_unresolved?
              method_key = "#{implementation.class_name}##{entry_route.method_name}"
              impl_function = method_nodes[method_key]?
              attach_method_security_tags(endpoint, impl_function, content, path)
              # The body lives on the `override fun`, not the interface function.
              if impl_function && (impl_row = Noir::TreeSitterKotlinRouteExtractor.function_name_row(impl_function))
                endpoint.mark_resolution("handler", Endpoint::RESOLUTION_HEURISTIC) if method_nodes.any? { |key, _| key.starts_with?("#{method_key}@") }
                endpoint.handler = Handler.new("#{implementation.class_name}.#{entry_route.method_name}", path, impl_row + 1)
              end

              if include_callee && !(implementation.class_name.empty? || entry_route.method_name.empty?)
                attach_method_callees(
                  endpoint, file_callees, implementation.class_name, entry_route.method_name, nil, method_nodes,
                  method_index, package_name, imports
                )
              end

              @result << endpoint
            end
          end
        end
      end
    end

    # Names of the `@ModelAttribute` functions of every class in the file:
    # Spring runs them before each handler of that class.
    private def model_attribute_functions_by_class(method_nodes : Hash(String, LibTreeSitter::TSNode),
                                                   content : String) : Hash(String, Array(String))
      by_class = Hash(String, Array(String)).new
      method_nodes.each do |key, node|
        next unless Noir::TreeSitterKotlinRouteExtractor.annotated?(node, content, "ModelAttribute")
        class_name, _, function_name = key.partition('#')
        function_name = function_name.partition('@')[0]
        functions = by_class[class_name] ||= [] of String
        functions << function_name unless functions.includes?(function_name)
      end
      by_class
    end

    # The function a route's annotation sits on. Overloads share
    # `Class#name`, so when the first one's span does not hold the
    # annotation line, take the `Class#name@row` overload that does.
    private def route_method_node(method_nodes : Hash(String, LibTreeSitter::TSNode),
                                  class_name : String, method_name : String, line : Int32) : LibTreeSitter::TSNode?
      key = "#{class_name}##{method_name}"
      method = method_nodes[key]?
      return method if method.nil? || node_spans_line?(method, line)
      prefix = "#{key}@"
      method_nodes.each do |name, node|
        return node if name.starts_with?(prefix) && node_spans_line?(node, line)
      end
      method
    end

    private def node_spans_line?(node : LibTreeSitter::TSNode, line : Int32) : Bool
      Noir::TreeSitter.node_start_row(node) <= line <= Noir::TreeSitter.node_end_row(node)
    end

    private record HandlerInputs, offset : UInt32, parameters : Array(Param), conditions : Array(Param)

    # Preserve the analyzer's method-only tags (also used without -T) and
    # their display order. Use the same declaration data as the auth tagger.
    private def attach_method_security_tags(endpoint : Endpoint, method : LibTreeSitter::TSNode?, source : String, path : String)
      return unless method
      annotations = @annotations.direct_annotations(path, method) || Noir::TreeSitterKotlinRouteExtractor.declaration_annotations(method, source, path)
      expressions = [] of String
      roles = [] of String
      annotations.each do |ann|
        value = ann.argument.try(&.strip) || next
        case name = ann.name.split('.').last
        when "PreAuthorize", "PostAuthorize"
          expressions << "@#{name}(#{value[1...-1]})" if value.starts_with?('"') && value.ends_with?('"')
        when "Secured", "RolesAllowed"
          roles << "@#{name}(#{value.gsub(/\s+/, " ")})"
        end
      end
      descriptions = (expressions + roles).uniq!
      endpoint.add_tag(Tag.new("auth", "Protected by #{descriptions.join("; ")}", "kotlin_spring_security_analyzer")) unless descriptions.empty?
    end

    private def attach_cross_file_handler_details(endpoint : Endpoint,
                                                  method_index : SpringMethodIndex,
                                                  package_name : String,
                                                  imports : Array(Noir::ImportGraph::ImportRef),
                                                  current_path : String,
                                                  route : SpringRoute,
                                                  verb : String,
                                                  parameter_format : String?,
                                                  dto_builder : Noir::TreeSitterKotlinDtoIndex,
                                                  include_callee : Bool)
      return unless route.handler_reference
      return if route.class_name.empty? || route.method_name.empty?

      entries = visible_method_entries(method_index, package_name, imports, route.class_name, route.method_name)
        .reject { |entry| entry.path == current_path }
      return unless entries.size == 1

      entry = entries.first
      location = PathInfo.new(entry.path, entry.line)
      endpoint.details.add_path(location)

      Noir::TreeSitter.parse_kotlin(entry.source) do |handler_root|
        handler_dto_index = with_jackson_defaults(dto_builder.build_for_with_root(entry.path, entry.source, handler_root), entry.path)
        method_nodes = Noir::TreeSitterKotlinParameterExtractor.index_functions_from(handler_root, entry.source)
        if method = method_nodes["#{entry.class_name}##{entry.method_name}"]?
          index_spring_annotations(handler_root, entry.source, entry.path)
          endpoint.details.code_paths[-1] = @annotations.bind(location, entry.method_name, offset: LibTreeSitter.ts_node_start_byte(method))
          Noir::TreeSitterKotlinParameterExtractor.extract_server_request_parameters_from_method(
            method, entry.source, verb, parameter_format, handler_dto_index
          ).each do |param|
            endpoint.push_param(param)
          end
        end

        if include_callee
          handler_imports = Noir::TreeSitterKotlinParameterExtractor.extract_imports_from(handler_root, entry.source)
          attach_method_callees(
            endpoint, Noir::KotlinCalleeExtractor::FileCallees.new(handler_root, entry.source, entry.path), entry.class_name, entry.method_name, entry.line, method_nodes,
            method_index, entry.package_name, handler_imports
          )
        end
      end
    rescue e
      @logger.debug "Failed to resolve Kotlin Spring functional handler #{route.class_name}##{route.method_name}: #{e.message}"
    end

    private def attach_method_callees(endpoint : Endpoint,
                                      file_callees : Noir::KotlinCalleeExtractor::FileCallees,
                                      class_name : String,
                                      method_name : String,
                                      route_line : Int32?,
                                      method_nodes : Hash(String, LibTreeSitter::TSNode),
                                      method_index : SpringMethodIndex? = nil,
                                      package_name : String = "",
                                      imports : Array(Noir::ImportGraph::ImportRef) = [] of Noir::ImportGraph::ImportRef,
                                      expansion_depth : Int32 = 0,
                                      expansion_seen : Set(String)? = nil)
      direct_entries = file_callees.callees_in_method(class_name, method_name, route_line)
      expansion_entries = [] of Tuple(String, String, Int32)
      direct_entries.each do |entry|
        name, callee_path, callee_line = entry
        push_spring_callee(endpoint, name, callee_path, callee_line)
        expansion_entries << entry
      end

      expanded_helpers = Set(String).new
      direct_entries.each do |entry|
        helper_name = entry[0]
        next unless same_class_helper_callee?(helper_name)
        next unless expanded_helpers.add?(helper_name)
        helper_key = "#{class_name}##{helper_name}"
        helper_node = method_nodes[helper_key]?
        next unless helper_node

        helper_line = Noir::TreeSitter.node_start_row(helper_node) + 1
        add_code_path_once(endpoint, file_callees.file_path, helper_line)
        file_callees.callees_in_method(class_name, helper_name, helper_line).each do |helper_entry|
          name, callee_path, callee_line = helper_entry
          push_spring_callee(endpoint, name, callee_path, callee_line)
          expansion_entries << helper_entry
        end
      end

      expand_injected_receiver_callees(
        endpoint, method_index, package_name, imports, file_callees, class_name, expansion_entries,
        expansion_depth, expansion_seen || Set(String).new
      )
    end

    private def expand_injected_receiver_callees(endpoint : Endpoint,
                                                 method_index : SpringMethodIndex?,
                                                 package_name : String,
                                                 imports : Array(Noir::ImportGraph::ImportRef),
                                                 file_callees : Noir::KotlinCalleeExtractor::FileCallees,
                                                 class_name : String,
                                                 entries : Array(Tuple(String, String, Int32)),
                                                 expansion_depth : Int32,
                                                 expansion_seen : Set(String))
      return unless method_index
      return if expansion_depth >= 2

      receiver_types = @injected_receiver_types[{file_callees.file_path, class_name}] ||=
        constructor_injected_receiver_types(file_callees.root, file_callees.source, class_name)
      return if receiver_types.empty?

      entries.each do |entry|
        callee_name = entry[0]
        match = callee_name.match(/^([a-z_][A-Za-z0-9_]*)\.([A-Za-z_][A-Za-z0-9_]*)$/)
        next unless match

        receiver = match[1]
        method_name = match[2]
        receiver_type = receiver_types[receiver]?
        next unless receiver_type

        resolved_entries = visible_method_entries(method_index, package_name, imports, receiver_type, method_name)
        resolved = unique_method_entry_for_path(resolved_entries, entry[1])
        next unless resolved

        seen_key = "#{resolved.path}:#{resolved.class_name}##{resolved.method_name}:#{resolved.line}"
        next unless expansion_seen.add?(seen_key)

        add_code_path_once(endpoint, resolved.path, resolved.line)
        Noir::TreeSitter.parse_kotlin(resolved.source) do |resolved_root|
          resolved_imports = Noir::TreeSitterKotlinParameterExtractor.extract_imports_from(resolved_root, resolved.source)
          resolved_method_nodes = Noir::TreeSitterKotlinParameterExtractor.index_functions_from(resolved_root, resolved.source)
          attach_method_callees(
            endpoint, Noir::KotlinCalleeExtractor::FileCallees.new(resolved_root, resolved.source, resolved.path), resolved.class_name, resolved.method_name,
            resolved.line, resolved_method_nodes, method_index, resolved.package_name, resolved_imports,
            expansion_depth + 1, expansion_seen
          )
        end
      end
    end

    private def unique_method_entry_for_path(entries : Array(SpringMethodEntry), current_path : String) : SpringMethodEntry?
      return entries.first if entries.size == 1

      current_root = project_root_for(current_path)
      scoped_entries = entries.select { |entry| project_root_for(entry.path) == current_root }
      return scoped_entries.first if scoped_entries.size == 1

      nil
    end

    private def constructor_injected_receiver_types(root : LibTreeSitter::TSNode,
                                                    source : String,
                                                    class_name : String) : Hash(String, String)
      types = Hash(String, String).new
      walk_kotlin_nodes(root) do |node|
        next unless {"class_declaration", "object_declaration"}.includes?(Noir::TreeSitter.kotlin_node_type(node))
        next unless kotlin_type_identifier_text(node, source) == class_name

        Noir::TreeSitter.each_named_child(node) do |child|
          next unless Noir::TreeSitter.kotlin_node_type(child) == "primary_constructor"
          Noir::TreeSitter.each_named_child(child) do |param|
            next unless Noir::TreeSitter.kotlin_node_type(param) == "class_parameter"
            text = Noir::TreeSitter.node_text(param, source)
            if match = text.match(/\b(?:val|var)\s+([A-Za-z_][A-Za-z0-9_]*)\s*:\s*([A-Za-z_][A-Za-z0-9_.]*)/)
              types[match[1]] = match[2].split('.').last
            end
          end
        end
      end
      types
    end

    private def walk_kotlin_nodes(node : LibTreeSitter::TSNode, &block : LibTreeSitter::TSNode ->)
      block.call(node)
      Noir::TreeSitter.each_named_child(node) do |child|
        walk_kotlin_nodes(child, &block)
      end
    end

    private def kotlin_type_identifier_text(decl : LibTreeSitter::TSNode, source : String) : String
      Noir::TreeSitter.each_named_child(decl) do |child|
        if Noir::TreeSitter.kotlin_node_type(child) == "type_identifier"
          return Noir::TreeSitter.node_text(child, source)
        end
      end
      ""
    end

    private def same_class_helper_callee?(name : String) : Bool
      return false if name.includes?(".") || name.includes?("::")
      return false if spring_framework_callee?(name)
      !!name.match(/^[a-z_][A-Za-z0-9_]*$/)
    end

    # Same-class private helpers whose names denote a pure local transform or
    # thin wrapper (`filterBy…`, `sortBy…`, `withDetails`). They carry no review
    # signal of their own — the analyzer already expands into their body and
    # surfaces the deeper callees — so suppress the bare helper name itself.
    private def same_class_low_signal_helper_callee?(name : String) : Bool
      return false if name.includes?(".")
      !!name.match(/^(?:filter|sort|with)[A-Z]/)
    end

    private def add_code_path_once(endpoint : Endpoint, path : String, line : Int32)
      return if endpoint.details.code_paths.any? { |code_path| code_path.path == path && code_path.line == line }
      endpoint.details.add_path(PathInfo.new(path, line))
    end

    private def push_spring_callee(endpoint : Endpoint, name : String, path : String, line : Int32)
      if expiry_validation_callee?(name)
        add_code_path_once(endpoint, path, line)
        return
      end
      return if same_class_low_signal_helper_callee?(name)
      return if spring_framework_callee?(name, endpoint.method)
      callee = Callee.new(name, path: path, line: line)
      return if endpoint.callees.any? { |existing| existing == callee }
      return if duplicate_spring_callee?(endpoint, callee)
      if endpoint.callees.size >= Callee::MAX_PER_ENDPOINT
        if replace_index = lower_priority_callee_index(endpoint.callees, callee)
          endpoint.callees[replace_index] = callee
        end
        return
      end
      endpoint.callees << callee
    end

    private def push_framework_fallback_callee(endpoint : Endpoint, name : String, path : String, line : Int32)
      callee = Callee.new(name, path: path, line: line)
      return if endpoint.callees.any? { |existing| existing == callee }
      endpoint.callees << callee
    end

    private def webflux_response_builder_callee?(name : String) : Bool
      name.matches?(/^ServerResponse\.(?:ok|created|accepted|noContent|notFound|badRequest|status)$/)
    end

    private def duplicate_spring_callee?(endpoint : Endpoint, callee : Callee) : Bool
      return false if uri_sensitive_callee?(callee.name)

      endpoint.callees.any? do |existing|
        existing.name == callee.name && existing.path == callee.path
      end
    end

    private def uri_sensitive_callee?(name : String) : Bool
      parts = name.split('.')
      return false if parts.size < 2

      receiver = parts[-2].downcase
      leaf = parts.last.downcase
      return true if receiver.ends_with?("client") || receiver.ends_with?("template") || receiver.ends_with?("gateway")

      {"get", "post", "put", "patch", "delete"}.includes?(leaf)
    end

    private def lower_priority_callee_index(existing : Array(Callee), incoming : Callee) : Int32?
      incoming_priority = spring_callee_priority(incoming.name)
      candidate = nil
      candidate_priority = incoming_priority

      existing.each_with_index do |callee, index|
        priority = spring_callee_priority(callee.name)
        next unless priority <= 45
        next unless priority < candidate_priority

        candidate = index
        candidate_priority = priority
      end

      candidate
    end

    private def spring_callee_priority(name : String) : Int32
      parts = name.split('.')
      receiver = parts.size > 1 ? parts[-2].downcase : ""
      leaf = parts.last
      normalized_leaf = leaf.downcase

      return 95 if normalized_leaf.matches?(/^(save|delete|deletebyid|remove|revoke|revokeall|revokeallusertokens|rotate|update|create|send|generate|encode|matches)$/)
      return 92 if normalized_leaf.starts_with?("save") || normalized_leaf.starts_with?("delete") || normalized_leaf.starts_with?("revoke")
      return 90 if normalized_leaf.starts_with?("create") || normalized_leaf.starts_with?("generate") || normalized_leaf.starts_with?("rotate")
      return 88 if receiver.includes?("passwordencoder") || name.includes?("PasswordEncoder")
      return 86 if receiver.ends_with?("service")
      return 84 if receiver.ends_with?("client") || receiver.ends_with?("template") || receiver.ends_with?("gateway")
      return 82 if parts.size == 1 && normalized_leaf.matches?(/^(extract|add|delete|get|create|generate|validate|verify)/)
      return 78 if normalized_leaf.matches?(/^(validate|verify|exists|existsbyid|isbefore|isafter)$/)
      return 78 if normalized_leaf.starts_with?("validate") || normalized_leaf.starts_with?("verify")
      return 72 if normalized_leaf.starts_with?("findby") || normalized_leaf.starts_with?("exists")
      return 45 if normalized_leaf.starts_with?("findall") || normalized_leaf.starts_with?("getall")

      60
    end

    private def spring_framework_callee?(name : String, endpoint_method : String? = nil) : Bool
      return false if name.includes?("::")
      return true if SPRING_FRAMEWORK_CALLEE_NAMES.includes?(name)

      leaf = name.split('.').last
      return true if SPRING_FRAMEWORK_CALLEE_NAMES.includes?(leaf)
      return true if name == leaf && leaf.ends_with?("Exception")
      return true if name == leaf && !!leaf.match(/^[A-Z][A-Za-z0-9_]*$/)
      return true if response_wrapper_callee?(name)
      return true if domain_factory_callee?(name)
      return true if kotlin_data_copy_callee?(name)
      return true if presentation_callee?(name)
      return true if higher_order_parameter_callee?(name)
      return true if query_dsl_builder_callee?(name)
      return true if random_generator_callee?(name)
      return true if expiry_validation_callee?(name)
      return true if collection_transform_callee?(name, state_changing_endpoint_method?(endpoint_method))
      return true if kotlin_string_utility_callee?(name)
      return true if optional_unwrap_callee?(name)
      return true if optional_wrapper_transform_callee?(name)
      return true if token_config_getter_callee?(name)

      SPRING_FRAMEWORK_CALLEE_PREFIXES.any? { |prefix| name.starts_with?(prefix) }
    end

    private def response_wrapper_callee?(name : String) : Bool
      parts = name.split('.')
      return false if parts.size < 2

      receiver = parts.first
      leaf = parts.last
      (receiver.ends_with?("Response") || receiver.ends_with?("ResponseDto")) &&
        !!leaf.match(/^(build|create|from|of|ok|success|error)/i)
    end

    private def domain_factory_callee?(name : String) : Bool
      parts = name.split('.')
      return false if parts.size < 2

      receiver = parts[-2]
      leaf = parts.last
      return false unless receiver.matches?(/^[A-Z][A-Za-z0-9_]*$/)
      return false if business_callee_receiver?(receiver)

      {"create", "of", "from", "build", "new"}.includes?(leaf)
    end

    private def kotlin_data_copy_callee?(name : String) : Bool
      parts = name.split('.')
      return false if parts.size < 2 || parts.last != "copy"

      receiver = parts[-2]
      !business_callee_receiver?(receiver)
    end

    private def presentation_callee?(name : String) : Bool
      return true if response_projection_callee?(name)

      parts = name.split('.')
      return false if parts.size < 2

      receiver = parts[-2]
      leaf = parts.last
      return true if receiver == "model" && leaf == "addAttribute"

      leaf == "add" && {"resource", "resources", "entityModel", "collectionModel", "links"}.includes?(receiver)
    end

    private def response_projection_callee?(name : String) : Bool
      parts = name.split('.')
      leaf = parts.last
      return true if parts.size == 1 && !!leaf.match(/^mapTo(Dto|Response)$/i)
      return false if parts.size < 2

      receiver = parts[-2]
      return true if !!leaf.match(/^(to|from)(Dto|Domain|Entity)$/i) && !business_callee_receiver?(receiver)
      return true if receiver.ends_with?("Resource") && !!leaf.match(/^from(Dto|Domain|Entity)?$/i)
      return true if receiver.ends_with?("Dto") && !!leaf.match(/^(to|from)(Dto|Domain|Entity)$/i)
      return true if receiver.ends_with?("Entity") && !!leaf.match(/^(to|from)(Dto|Domain)$/i)
      return true if receiver.ends_with?("Mapper") && !!leaf.match(/^(to|from)(Dto|Domain|Entity|Response)$/i)

      false
    end

    private def higher_order_parameter_callee?(name : String) : Bool
      name == "mapping"
    end

    private def query_dsl_builder_callee?(name : String) : Bool
      return true if {"node", "match", "literalOf", "where", "count", "query"}.includes?(name)

      parts = name.split('.')
      return false if parts.size < 2

      receiver = parts[-2]
      leaf = parts.last
      leaf == "property" && receiver.downcase.starts_with?("node")
    end

    private def random_generator_callee?(name : String) : Bool
      parts = name.split('.')
      return false if parts.size < 2

      receiver = parts[-2]
      leaf = parts.last
      return false unless {"nextInt", "nextLong", "nextDouble", "nextFloat", "nextBoolean", "nextBytes"}.includes?(leaf)

      normalized = receiver.downcase
      normalized == "random" || normalized.ends_with?("random")
    end

    private def expiry_validation_callee?(name : String) : Bool
      parts = name.split('.')
      return false if parts.size < 2

      receiver = parts[-2]
      leaf = parts.last
      return false unless {"isBefore", "isAfter"}.includes?(leaf)

      !!receiver.match(/(?:expiry|expires?|expired|validUntil|notAfter)/i)
    end

    private def optional_unwrap_callee?(name : String) : Bool
      parts = name.split('.')
      return false if parts.size < 2 || parts.last != "get"

      receiver = parts[-2]
      !business_callee_receiver?(receiver)
    end

    private def optional_wrapper_transform_callee?(name : String) : Bool
      parts = name.split('.')
      return false if parts.size < 2

      receiver = parts[-2]
      leaf = parts.last
      return false unless {"map", "flatMap", "filter", "orElse", "orElseGet", "orElseThrow", "ifPresent"}.includes?(leaf)
      return false if business_callee_receiver?(receiver)

      normalized = receiver.downcase
      normalized.starts_with?("optional") ||
        normalized.starts_with?("maybe") ||
        normalized.starts_with?("nullable") ||
        normalized.starts_with?("existing")
    end

    private def token_config_getter_callee?(name : String) : Bool
      parts = name.split('.')
      return false if parts.size < 2

      receiver = parts[-2].downcase
      leaf = parts.last
      return false unless receiver.includes?("jwt") || receiver.includes?("token")

      !!leaf.match(/^get.*(?:CookieName|ExpirationTime)$/)
    end

    private def collection_transform_callee?(name : String, preserve_domain_mutation : Bool = false) : Bool
      parts = name.split('.')
      return false if parts.size < 2

      receiver = parts[-2]
      leaf = parts.last
      return false unless {
                            "map", "mapNotNull", "flatMap", "filter", "filterNotNull", "forEach",
                            "sortedWith", "distinctBy", "maxByOrNull", "minByOrNull", "indexOfFirst",
                            "toMutableList", "toMutableSet", "toList",
                            "toSet", "asFlow", "find", "first", "firstOrNull", "last", "lastOrNull",
                            "single", "singleOrNull", "none", "add", "addAll", "remove", "removeAll", "removeIf", "clear",
                          }.includes?(leaf)
      return false if business_callee_receiver?(receiver)
      return false if preserve_domain_mutation && domain_collection_mutation_callee?(receiver, leaf)

      # Plural/collection-shaped receivers (`results`, `items`, `tags`, …) are
      # all covered by the trailing-`s`/`list` checks; only the singular
      # `result` needs to be named explicitly.
      normalized = receiver.downcase
      normalized == "result" ||
        normalized.ends_with?("s") ||
        normalized.ends_with?("list")
    end

    private def domain_collection_mutation_callee?(receiver : String, leaf : String) : Bool
      return false unless {"add", "addAll", "remove", "removeAll", "removeIf", "clear"}.includes?(leaf)

      normalized = receiver.downcase
      return false if normalized.starts_with?("new") || normalized.starts_with?("pending") || normalized.starts_with?("temp")
      return false if {"result", "results", "items", "entities", "dtos", "roles", "tags", "cookies"}.includes?(normalized)

      normalized.ends_with?("s") || normalized.ends_with?("list")
    end

    private def state_changing_endpoint_method?(method : String?) : Bool
      return false unless method

      {"POST", "PUT", "PATCH", "DELETE"}.includes?(method.upcase)
    end

    private def kotlin_string_utility_callee?(name : String) : Bool
      parts = name.split('.')
      return false if parts.size < 2

      receiver = parts[-2]
      leaf = parts.last
      return false unless {"isBlank", "isNullOrBlank", "lowercase", "uppercase", "trim"}.includes?(leaf)

      !business_callee_receiver?(receiver)
    end

    private def business_callee_receiver?(receiver : String) : Bool
      normalized = receiver.downcase
      {"service", "repository", "repo", "client", "template", "gateway", "dao", "mapper"}.any? do |suffix|
        normalized.ends_with?(suffix)
      end
    end

    private def project_root_for(path : String) : String
      Noir::PathScope.marker_root(path, configured_base_for(path), {"/src/main/kotlin/", "/src/"}) || File.dirname(path)
    end
  end
end
