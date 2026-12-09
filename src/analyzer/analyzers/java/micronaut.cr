require "../../../models/analyzer"
require "../../engines/java_engine"
require "../../../miniparsers/micronaut_extractor_ts"
require "../../../miniparsers/kotlin_route_extractor_ts"
require "yaml"
require "../../../utils/url_path"

module Analyzer::Java
  class Micronaut < Analyzer
    analyzer_for "java_micronaut"

    include JavaEngine

    MICRONAUT_MARKERS = ["io.micronaut", "micronaut.io"]
    alias PackageScopeKey = Tuple(String, String)

    private struct MicronautPathConfig
      getter context_path : String
      getter static_resource_mappings : Array(String)

      def initialize(@context_path = "", @static_resource_mappings = [] of String)
      end
    end

    private struct MicronautInterfaceRouteEntry
      getter route : Noir::TreeSitterMicronautExtractor::Route
      getter path : String
      getter source : String
      getter package_name : String

      def initialize(@route, @path, @source, @package_name)
      end
    end

    private struct MicronautInterfaceRouteIndex
      getter by_package : Hash(PackageScopeKey, Hash(String, Array(MicronautInterfaceRouteEntry)))
      getter by_fqcn : Hash(PackageScopeKey, Array(MicronautInterfaceRouteEntry))

      def initialize
        @by_package = Hash(PackageScopeKey, Hash(String, Array(MicronautInterfaceRouteEntry))).new
        @by_fqcn = Hash(PackageScopeKey, Array(MicronautInterfaceRouteEntry)).new
      end

      def add(project_root : String, package_name : String, interface_name : String, entry : MicronautInterfaceRouteEntry)
        package_routes = @by_package[{project_root, package_name}] ||= Hash(String, Array(MicronautInterfaceRouteEntry)).new
        package_routes[interface_name] ||= [] of MicronautInterfaceRouteEntry
        package_routes[interface_name] << entry

        unless package_name.empty?
          key = {project_root, "#{package_name}.#{interface_name}"}
          @by_fqcn[key] ||= [] of MicronautInterfaceRouteEntry
          @by_fqcn[key] << entry
        end
      end
    end

    def analyze
      include_callee = callees_needed?
      dto_builder = Noir::TreeSitterJavaDtoIndex.new
      kotlin_dto_builder = Noir::TreeSitterKotlinDtoIndex.new

      file_list = all_files()
      path_configs = path_configs_for(file_list)
      interface_route_index = collect_interface_route_index(file_list, dto_builder, include_callee)

      path_configs.each do |_project_root, config|
        config.static_resource_mappings.each do |mapping|
          @result << Endpoint.new(Noir::URLPath.join_trimmed(config.context_path, mapping), "GET")
        end
      end

      file_list.each do |path|
        next unless jvm_source?(path)
        next if JavaEngine.test_path?(base_relative_path(path))
        next unless File.exists?(path)

        content = read_file_content(path)
        next unless MICRONAUT_MARKERS.any? { |marker| content.includes?(marker) }

        base_path = (path_configs[JavaEngine.project_root_for(path, configured_base_for(path))]? || MicronautPathConfig.new).context_path
        if path.ends_with?(".kt")
          analyze_kotlin_file(path, content, kotlin_dto_builder, base_path, include_callee)
          next
        end

        imports = java_imports(content)
        Noir::TreeSitter.parse_java(content) do |root|
          package_name = Noir::TreeSitterJavaParameterExtractor.extract_package_name_from(root, content)
          next if package_name.empty?

          dto_index = dto_builder.build_for_with_root(path, content, root)
          project_constants = java_project_constants(path)
          Noir::TreeSitterMicronautExtractor.extract_routes_from(root, content, dto_index,
            include_callees: include_callee, project_constants: project_constants).each do |route|
            @result << jvm_route_endpoint(route, Noir::URLPath.join_trimmed(base_path, route.path), path)
          end

          Noir::TreeSitterMicronautExtractor.extract_controller_interface_implementations_from(root, content, project_constants).each do |implementation|
            implementation.interface_names.each do |interface_name|
              visible_interface_routes(interface_route_index, path, package_name, imports, interface_name).each do |entry|
                entry_route = entry.route
                implementation.paths.each do |implementation_path|
                  inherited_path = Noir::URLPath.join_trimmed(implementation_path, entry_route.path)
                  endpoint = jvm_route_endpoint(entry_route, Noir::URLPath.join_trimmed(base_path, inherited_path), entry.path)
                  # The body lives on the `@Override`, not the interface method.
                  endpoint.handler = implementation.method_rows[entry_route.method_name]?.try do |row|
                    Handler.new("#{implementation.class_name}.#{entry_route.method_name}", path, row + 1)
                  end
                  @result << endpoint
                end
              end
            end
          end
        end
      end

      Fiber.yield
      @result
    end

    private def analyze_kotlin_file(path : String,
                                    content : String,
                                    dto_builder : Noir::TreeSitterKotlinDtoIndex,
                                    base_path : String,
                                    include_callee : Bool)
      Noir::TreeSitter.parse_kotlin(content) do |root|
        dto_index = dto_builder.build_for_with_root(path, content, root)
        Noir::TreeSitterKotlinRouteExtractor.extract_micronaut_routes_from(root, content, dto_index, include_callees: include_callee).each do |route|
          @result << jvm_route_endpoint(route, Noir::URLPath.join_trimmed(base_path, route.path), path)
        end
      end
    end

    private def collect_interface_route_index(file_list : Array(String),
                                              dto_builder : Noir::TreeSitterJavaDtoIndex,
                                              include_callee : Bool) : MicronautInterfaceRouteIndex
      index = MicronautInterfaceRouteIndex.new

      file_list.each do |path|
        next unless path.ends_with?(".java")
        next if JavaEngine.test_path?(base_relative_path(path))
        next unless File.exists?(path)

        content = read_file_content(path)
        next unless MICRONAUT_MARKERS.any? { |marker| content.includes?(marker) }

        Noir::TreeSitter.parse_java(content) do |root|
          package_name = Noir::TreeSitterJavaParameterExtractor.extract_package_name_from(root, content)
          next if package_name.empty?

          dto_index = dto_builder.build_for_with_root(path, content, root)
          project_constants = java_project_constants(path)
          Noir::TreeSitterMicronautExtractor.extract_interface_routes_from(root, content, dto_index,
            include_callees: include_callee, project_constants: project_constants).each do |interface_name, routes|
            routes.each do |route|
              index.add(JavaEngine.project_root_for(path, configured_base_for(path)), package_name, interface_name, MicronautInterfaceRouteEntry.new(route, path, content, package_name))
            end
          end
        end
      end

      index
    end

    private def visible_interface_routes(index : MicronautInterfaceRouteIndex,
                                         path : String,
                                         package_name : String,
                                         imports : Array(String),
                                         interface_name : String) : Array(MicronautInterfaceRouteEntry)
      routes = [] of MicronautInterfaceRouteEntry
      seen = Set(String).new
      project_root = JavaEngine.project_root_for(path, configured_base_for(path))

      add_interface_routes(routes, seen, index.by_package[{project_root, package_name}]?.try(&.[interface_name]?))

      imports.each do |import_name|
        if import_name.ends_with?(".*")
          add_interface_routes(routes, seen, index.by_package[{project_root, import_name[...-2]}]?.try(&.[interface_name]?))
        elsif import_name.ends_with?(".#{interface_name}")
          add_interface_routes(routes, seen, index.by_fqcn[{project_root, import_name}]?)
        end
      end

      routes
    end

    private def java_imports(content : String) : Array(String)
      imports = [] of String
      content.scan(/^\s*import\s+(?!static\s)([A-Za-z_][A-Za-z0-9_.]*(?:\.\*)?)\s*;/m) do |match|
        imports << match[1]
      end
      imports
    end

    private def path_configs_for(file_list : Array(String)) : Hash(String, MicronautPathConfig)
      configs = Hash(String, MicronautPathConfig).new
      project_roots = Set(String).new

      file_list.each do |path|
        next unless jvm_source?(path)
        next if JavaEngine.test_path?(base_relative_path(path))
        next unless File.exists?(path)
        project_roots << JavaEngine.project_root_for(path, configured_base_for(path))
      end

      project_roots.each do |root|
        configs[root] = path_config_for(root)
      end

      configs
    end

    private def path_config_for(project_root : String) : MicronautPathConfig
      values = Hash(String, String).new

      resource_dirs_for(project_root).each do |dir|
        properties_path = File.join(dir, "application.properties")
        values.merge!(read_properties(properties_path)) if File.exists?(properties_path)

        yml_path = File.join(dir, "application.yml")
        yaml_path = File.join(dir, "application.yaml")
        merge_yaml_path_config(values, yml_path) if File.exists?(yml_path)
        merge_yaml_path_config(values, yaml_path) if File.exists?(yaml_path)
      end

      MicronautPathConfig.new(
        normalize_optional_path(values["micronaut.server.context-path"]?),
        static_resource_mappings(values)
      )
    end

    private def merge_yaml_path_config(values : Hash(String, String), path : String)
      flatten_yaml_values(values, YAML.parse(read_file_content(path)))
    rescue
      nil
    end

    private def flatten_yaml_values(values : Hash(String, String), node : YAML::Any, prefix = [] of String)
      if hash = node.as_h?
        hash.each do |key, value|
          flatten_yaml_values(values, value, prefix + [key.to_s])
        end
      elsif array = node.as_a?
        values[prefix.join(".")] = array.map(&.to_s).join(",") unless prefix.empty?
      elsif !prefix.empty?
        values[prefix.join(".")] = node.to_s
      end
    end

    private def static_resource_mappings(values : Hash(String, String)) : Array(String)
      mappings = [] of String

      values.each do |key, value|
        next unless key.starts_with?("micronaut.router.static-resources.")
        next unless key.ends_with?(".mapping")

        name = key["micronaut.router.static-resources.".size...-".mapping".size]
        enabled = values["micronaut.router.static-resources.#{name}.enabled"]?
        next if enabled && enabled.strip.downcase == "false"

        mapping = normalize_static_mapping(value)
        next if mapping.empty?
        next if mappings.includes?(mapping)

        mappings << mapping
      end

      mappings
    end

    private def normalize_static_mapping(mapping : String) : String
      normalized = mapping.strip
      return "" if normalized.empty?

      normalized.starts_with?("/") ? normalized : "/#{normalized}"
    end
  end
end
