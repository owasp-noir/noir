require "../../../models/analyzer"
require "../../../miniparsers/java_route_extractor_ts"
require "../../../miniparsers/http4k_extractor_ts"
require "../../engines/java_engine"
require "../../engines/kotlin_constant_index"
require "../../engines/kotlin_engine"
require "../../../miniparsers/kotlin_source_mask"
require "../../../utils/path_scope"

module Analyzer::Kotlin
  class Http4k < Analyzer
    analyzer_for "kotlin_http4k"

    HTTP4K_MARKER = "org.http4k"

    def analyze
      include_callee = callees_needed?
      kotlin_files = get_files_by_extension(".kt").reject do |path|
        KotlinEngine.test_path?(base_relative_path(path))
      end
      # Constants may live in any source file, but only files with http4k
      # routes or contract helpers need their contents in the later passes.
      kotlin_sources = [] of Tuple(String, String, String)
      route_sources = [] of Tuple(String, String, String)
      contract_sources = [] of Tuple(String, String, String)
      local_constants_by_path = Hash(String, Hash(String, String)).new
      project_constants = ConstantIndex.new
      contract_routes_by_base = Hash(String, Hash(String, Array({Noir::TreeSitterHttp4kExtractor::Route, String}))).new do |hash, key|
        hash[key] = Hash(String, Array({Noir::TreeSitterHttp4kExtractor::Route, String})).new
      end
      kotlin_files.each do |path|
        base = configured_base_for(path)
        content = read_file_content(path)
        kotlin_sources << {path, base, content}
        constants = Noir::TreeSitterHttp4kExtractor.extract_string_constants(content)
        project_constants.add(base, content, constants)
        if content.includes?(HTTP4K_MARKER) || content.includes?("bindContract")
          code = Noir::KotlinSourceMask.visible(content)
          source = {path, base, content}
          is_route_source = code.includes?(HTTP4K_MARKER)
          is_contract_source = code.includes?("bindContract")
          route_sources << source if is_route_source
          contract_sources << source if is_contract_source
          local_constants_by_path[path] = constants if is_route_source || is_contract_source
        end
      end
      KotlinEngine.referenced_java_files(kotlin_sources) { |path| configured_base_for(path) }.each do |path|
        next if Analyzer::Java::JavaEngine.test_path?(base_relative_path(path))
        content = read_file_content(path)
        next unless content.matches?(Analyzer::Java::JavaEngine::JAVA_STRING_CONSTANT_RE)
        project_constants.add_qualified(configured_base_for(path), Noir::TreeSitterJavaRouteExtractor.extract_string_constants(content))
      end
      project_constants.finalize

      contract_sources.each do |path, base, content|
        module_root = Noir::PathScope.marker_root(path, base, {"/src/main/kotlin/", "/src/"}) || File.dirname(path)
        string_constants = project_constants.constants_for(base)
        local_constants = project_constants.for_source(
          base, content, local_constants_by_path[path]? || Hash(String, String).new
        )
        Noir::TreeSitterHttp4kExtractor.extract_contract_route_functions(
          content, string_constants, include_callees: include_callee, local_constants: local_constants
        ).each do |name, routes|
          contract_routes_by_base[base][name] ||= [] of {Noir::TreeSitterHttp4kExtractor::Route, String}
          routes.each { |route| contract_routes_by_base[base][name] << {route, module_root} }
        end
      end

      routes_by_base = Hash(String, Array({Noir::TreeSitterHttp4kExtractor::Route, String, String})).new do |hash, key|
        hash[key] = [] of {Noir::TreeSitterHttp4kExtractor::Route, String, String}
      end
      mounts_by_base = Hash(String, Array({Noir::TreeSitterHttp4kExtractor::Mount, String})).new do |hash, key|
        hash[key] = [] of {Noir::TreeSitterHttp4kExtractor::Mount, String}
      end
      contract_routes_by_module = Hash(Tuple(String, String), Hash(String, Array(Noir::TreeSitterHttp4kExtractor::Route))).new
      route_sources.each do |path, base, content|
        module_root = Noir::PathScope.marker_root(path, base, {"/src/main/kotlin/", "/src/"}) || File.dirname(path)
        string_constants = project_constants.constants_for(base)
        local_constants = project_constants.for_source(
          base, content, local_constants_by_path[path]? || Hash(String, String).new
        )
        contract_candidates = contract_routes_by_base[base]? || Hash(String, Array({Noir::TreeSitterHttp4kExtractor::Route, String})).new
        contract_key = {base, module_root}
        contract_routes = contract_routes_by_module[contract_key]? || begin
          contract_routes_by_module[contract_key] = contract_routes_for_module(contract_candidates, module_root)
        end
        local_mounts = [] of Noir::TreeSitterHttp4kExtractor::Mount
        Noir::TreeSitterHttp4kExtractor.extract_routes(
          content, string_constants, include_callees: include_callee, contract_routes: contract_routes,
          mounts: local_mounts, local_constants: local_constants
        ).each do |route|
          routes_by_base[base] << {route, path, module_root}
        end
        local_mounts.each { |mount| mounts_by_base[base] << {mount, module_root} }
      end

      routes_by_base.each do |base, routes|
        if mounts_by_base[base].empty?
          routes.each { |route, path, _module_root| @result << build_endpoint(route, path) }
          next
        end

        sites = Hash(String, Array({Noir::TreeSitterHttp4kExtractor::Mount, String})).new
        mounts_by_base[base].each do |mount, module_root|
          (sites[mount.name] ||= [] of {Noir::TreeSitterHttp4kExtractor::Mount, String}) << {mount, module_root}
        end
        route_modules = Hash(String, Set(String)).new
        routes.each do |route, _path, module_root|
          if owner = route.owner
            (route_modules[owner] ||= Set(String).new) << module_root
          end
        end
        memo = Hash(Tuple(String, String), Array(String)).new
        routes.each do |route, path, module_root|
          prefixes = route.owner.try do |owner|
            mount_prefixes(owner, module_root, sites, route_modules, memo, Set(Tuple(String, String)).new, 0)
          end || [""]
          prefixes.each do |prefix|
            @result << build_endpoint(prefix.empty? ? route : route.with_path(mounted_path(prefix, route.path)), path)
          end
        end
      end

      Fiber.yield
      @result
    end

    MAX_MOUNT_DEPTH    =   64
    MAX_MOUNT_PREFIXES = 1024

    private def contract_routes_for_module(
      candidates : Hash(String, Array({Noir::TreeSitterHttp4kExtractor::Route, String})),
      module_root : String,
    ) : Hash(String, Array(Noir::TreeSitterHttp4kExtractor::Route))
      routes = Hash(String, Array(Noir::TreeSitterHttp4kExtractor::Route)).new
      candidates.each do |name, entries|
        local = entries.select { |_, root| root == module_root }
        selected = if local.empty?
                     roots = entries.map(&.[1])
                     roots.uniq!
                     roots.size == 1 ? entries : [] of {Noir::TreeSitterHttp4kExtractor::Route, String}
                   else
                     local
                   end
        routes[name] = selected.map(&.[0]) unless selected.empty?
      end
      routes
    end

    # Every prefix the router declared as `name` is served under: one per
    # `"/p" bind name` site, under the prefixes of the router holding that
    # site. Unmounted, on a cycle or past the caps, it keeps its own URLs.
    # If the name is declared in several modules, local mounts win; a unique
    # cross-module mount remains usable for shared routing libraries.
    private def mount_prefixes(name : String,
                               module_root : String,
                               sites : Hash(String, Array({Noir::TreeSitterHttp4kExtractor::Mount, String})),
                               route_modules : Hash(String, Set(String)),
                               memo : Hash(Tuple(String, String), Array(String)),
                               visiting : Set(Tuple(String, String)),
                               depth : Int32) : Array(String)
      node = {name, module_root}
      if cached = memo[node]?
        return cached
      end
      root = [""]
      found = sites[name]?
      return root unless found && depth < MAX_MOUNT_DEPTH && visiting.add?(node)
      selected = found
      if modules = route_modules[name]?
        if modules.size > 1
          local = found.select { |_, site_root| site_root == module_root }
          selected = local unless local.empty?
        end
      end
      prefixes = selected.flat_map do |mount, site_root|
        outer = mount.owner.try do |owner|
          mount_prefixes(owner, site_root, sites, route_modules, memo, visiting, depth + 1)
        end || root
        outer.map { |head| head.empty? ? mount.prefix : Noir::URLPath.join_trimmed(head, mount.prefix) }
      end.uniq!
      visiting.delete(node)
      memo[node] = prefixes.size > MAX_MOUNT_PREFIXES ? root : prefixes
    end

    # `"/users" bind userRoutes` with `"/" bind GET` inside serves `/users`.
    private def mounted_path(prefix : String, path : String) : String
      path == "/" ? prefix : Noir::URLPath.join_trimmed(prefix, path)
    end

    private def build_endpoint(route : Noir::TreeSitterHttp4kExtractor::Route, path : String) : Endpoint
      params = [] of Param
      route.query_params.each { |name| params << Param.new(name, "", "query") }
      route.header_params.each { |name| params << Param.new(name, "", "header") }
      route.form_params.each { |name| params << Param.new(name, "", "form") }
      params << Param.new("body", "", "json") if route.has_body?

      details = Details.new(PathInfo.new(path, route.line + 1))
      endpoint = Endpoint.new(route.path, route.verb, params, details)

      # 1-hop callees out of the handler expression. The Route
      # extractor doesn't carry the file path, so attach it here.
      route.callees.each do |entry|
        name, line = entry
        endpoint.push_callee(Callee.new(name, path: path, line: line))
      end

      endpoint
    end
  end
end
