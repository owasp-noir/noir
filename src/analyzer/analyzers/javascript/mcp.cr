require "json"
require "../../engines/javascript_engine"
require "../../engines/mcp_endpoint_support"
require "../../../miniparsers/js_handler_resolver"
require "../../../miniparsers/js_route_extractor"
require "../../../miniparsers/mcp_extractor_ts"

module Analyzer::Javascript
  class Mcp < JavascriptEngine
    include McpEndpointSupport
    analyzer_for "js_mcp"

    alias Extractor = Noir::TreeSitterMcpExtractor

    SDK_PACKAGES      = %w[@modelcontextprotocol/sdk @modelcontextprotocol/server]
    DEPENDENCY_FIELDS = %w[dependencies devDependencies peerDependencies optionalDependencies]

    def analyze
      owners, package_names, workspace_dirs = package_scopes
      include_callees = callees_needed?
      files = ordered_scan_files(get_files_by_extensions(DEFAULT_EXTENSIONS)) do |path|
        next if file_role(path, Noir::FileRole::TYPESCRIPT_ROUTER_TEST).test?
        source = read_file_content(path)
        next if Noir::JSRouteExtractor.test_file?(path, source)
        dir = js_package_dir(path, owners)
        in_package = dir ? owners[dir] : false
        via_workspace = dir ? workspace_dirs.includes?(dir) : false
        if extracted = Extractor.extract(source, path, in_package, include_callees, import_callback(source, path), via_workspace: via_workspace)
          {path, dir, extracted}
        end
      end

      server_names = Hash(String, Set(String)).new { |hash, dir| hash[dir] = Set(String).new }
      files.each do |_, dir, extracted|
        server_names[dir].concat(extracted.server_names) if dir
      end
      files.each do |path, dir, extracted|
        names = extracted.server_names
        package_servers = dir ? server_names[dir] : nil
        server = names.first if names.size == 1
        server ||= package_servers.first if package_servers && package_servers.size == 1
        fallback = dir ? package_names[dir]? : nil

        extracted.registrations.each do |registration|
          params = registration.params.map { |name| Param.new(name, "", "json") }
          endpoint = mcp_endpoint(registration.kind, registration.name, path, registration.line,
            params: params, server: server, server_fallback: fallback, uri: registration.uri,
            name_resolved: registration.name_resolved)
          endpoint.handler = registration.handler
          attach_js_callees(endpoint, registration.callees) if include_callees
          @result << endpoint
        end
      end
      @result
    end

    private def package_scopes
      owners = {} of String => Bool
      package_names = {} of String => String
      dependencies = {} of String => Array(String)
      get_files_by_basename("package.json").each do |path|
        dir = File.dirname(Noir::PathScope.expand(path))
        manifest = package_manifest(path)
        manifest.try(&.["name"]?).try(&.as_s?).try { |name| package_names[dir] = name }
        names = dependency_names(manifest)
        dependencies[dir] = names
        owners[dir] = SDK_PACKAGES.any? { |sdk| names.includes?(sdk) }
      end

      # Only direct SDK dependents can give another package workspace scope.
      sdk_package_names = package_names.compact_map { |dir, name| name if owners[dir] }.to_set
      workspace_dirs = dependencies.compact_map do |dir, names|
        dir if !owners[dir] && names.any? { |name| sdk_package_names.includes?(name) }
      end.to_set
      {owners, package_names, workspace_dirs}
    end

    private def package_manifest(path : String) : Hash(String, JSON::Any)?
      JSON.parse(read_file_content(path)).as_h?
    rescue JSON::ParseException
      nil
    end

    private def dependency_names(manifest : Hash(String, JSON::Any)?) : Array(String)
      return [] of String unless manifest
      DEPENDENCY_FIELDS.flat_map do |field|
        manifest[field]?.try(&.as_h?).try(&.keys) || [] of String
      end
    end

    private def import_callback(source : String, path : String) : Proc(String, Extractor::Import?)
      imports = nil.as(Noir::JSHandlerResolver::Imports?)
      ->(name : String) do
        imports ||= Noir::JSHandlerResolver.imports_of(source, path)
        if binding = imports.try(&.[name]?)
          specifier, exported = binding
          if target = Noir::JSHandlerResolver.resolve_specifier(path, specifier)
            Extractor::Import.new(read_file_content(target), target, exported)
          end
        end
      end
    end
  end
end
