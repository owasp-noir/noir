require "../../../miniparsers/python_mcp_extractor_ts"
require "../../engines/mcp_endpoint_support"
require "./starlette_endpoint_support"

module Analyzer::Python::McpSupport
  include McpEndpointSupport
  include StarletteEndpointSupport

  alias McpExtractor = Noir::TreeSitterPythonMcpExtractor
  record McpImport, path : ::String, declarations : McpExtractor::FileDeclarations
  alias McpImports = Hash(Tuple(::String, McpExtractor::Import), McpImport?)
  alias ProjectNames = Hash(Tuple(::String, McpExtractor::SDK), ::String?)
  record SourceDeclarations, source : ::String, declarations : McpExtractor::FileDeclarations
  record McpScan, project_names : ProjectNames, files : Hash(::String, SourceDeclarations)

  @@scans = {} of Array(::String) => McpScan
  @@scan_mutex = Mutex.new

  Noir::ExtractionResultCache.register_clearer do
    @@scan_mutex.synchronize { @@scans.clear }
  end

  def self.scan(bases : Array(::String), & : -> McpScan) : McpScan
    @@scan_mutex.synchronize { @@scans[bases] ||= yield }
  end

  def analyze
    scan = McpSupport.scan(base_paths) { build_mcp_scan }
    ordered_parallel_analyze(scan.files.keys) do |path|
      python_mcp_endpoints(path, python_base_path_for(path), scan.files[path], scan.project_names)
    end.each { |endpoints| result.concat(endpoints) }
    result
  end

  private def build_mcp_scan : McpScan
    # Both SDK adapters use the same file declarations and constructor totals.
    # Keep just the files with registrations for the endpoint pass.
    files = ordered_parallel_analyze(python_source_files) do |path|
      source = read_file_content(path)
      next unless source.includes?("fastmcp") || source.includes?("mcp.server") || source.includes?(".FastMCP") || source.matches?(
                    /\.\s*(?:tool|prompt|resource|add_tool|custom_route)\b|\binput(?:Schema|_schema)\b|(?m:^[ \t]*class[ \t]+\w+\s*\()/)

      declarations = McpExtractor.extract(source)
      next if declarations.constructors.empty? && declarations.registrations.empty? && declarations.custom_routes.empty?
      names = constructor_names(declarations.constructors, path)
      {path, SourceDeclarations.new(source, declarations), names}
    end

    names = ProjectNames.new
    sources = {} of ::String => SourceDeclarations
    files.each do |path, source, entries|
      entries.each { |key, name| names[key] = names.has_key?(key) ? nil : name }
      declarations = source.declarations
      sources[path] = source unless declarations.registrations.empty? && declarations.custom_routes.empty?
    end
    McpScan.new(names, sources)
  end

  private def constructor_names(constructors : Array(McpExtractor::Server), path : ::String)
    project = nil
    imports = McpImports.new
    constructors.compact_map do |constructor|
      sdk = resolve_mcp_sdk(constructor, imports, path)
      if sdk && !sdk.low_level? && (name = constructor.name)
        project ||= python_project_root(path)
        { {project, sdk}, name }
      end
    end
  end

  private def python_mcp_endpoints(path : ::String, base_path : ::String, parsed : SourceDeclarations,
                                   project_names : ProjectNames) : Array(Endpoint)
    source = parsed.source
    declarations = parsed.declarations
    lines = source.lines
    imports = McpImports.new
    project = nil
    endpoints = declarations.registrations.compact_map do |registration|
      resolved = resolve_mcp_server(registration.server, imports, path, base_path) || next
      server, declaration_path = resolved
      next unless mcp_owner?(server, imports, declaration_path)

      params = registration.schema_params.map { |name| Param.new(name, "", "json") }
      def_line = registration.def_line
      params = mcp_function_params(lines, def_line) if def_line && registration.kind != "resource"
      name = server.name
      if server.injected
        project ||= python_project_root(path)
        name = project_names[{project, mcp_sdk}]?
      end

      endpoint = mcp_endpoint(registration.kind, registration.name, path, registration.line,
        params: params, server: name, server_fallback: server.binding, uri: registration.uri,
        name_resolved: registration.name_resolved)

      if def_line
        endpoint.handler = handler_at(lines, def_line, path)
        if callees_needed?
          push_callees_from(endpoint, parse_code_block(lines[def_line..]) || "", def_line, path,
            definition_base_path: base_path, source: source)
        end
      end
      endpoint
    end

    declarations.custom_routes.each do |route|
      resolved = resolve_mcp_server(route.server, imports, path, base_path) || next
      server, declaration_path = resolved
      next unless mcp_owner?(server, imports, declaration_path)
      endpoints.concat(mcp_custom_route_endpoints(route, path, base_path, source, lines))
    end
    endpoints
  end

  private def mcp_custom_route_endpoints(route : McpExtractor::CustomRoute, path : ::String, base_path : ::String,
                                         source : ::String, lines : Array(::String)) : Array(Endpoint)
    handler_params = [] of Param
    callees = [] of Callee
    if request = parse_function_def(lines, route.def_line).try(&.params.find { |param| param.name != "self" && param.name != "cls" })
      handler_params, callees = starlette_handler_context(lines, route.def_line, request.name, path,
        definition_base_path: base_path, source: source)
    end

    url = normalize_route_url("", route.path)
    route.methods.uniq.map do |method|
      params = extract_path_params(route.path)
      handler_params.each { |param| add_unique(params, param) }
      endpoint = Endpoint.new(url, method, params, Details.new(PathInfo.new(path, route.line)))
      endpoint.handler = handler_at(lines, route.def_line, path)
      callees.each { |callee| endpoint.push_callee(callee) }
      endpoint
    end
  end

  private def mcp_function_params(lines : Array(::String), def_line : Int32) : Array(Param)
    signature = parse_function_def(lines, def_line) || return [] of Param
    signature.params.compact_map do |param|
      next if param.name.empty? || {"self", "cls", "/"}.includes?(param.name) || param.name.starts_with?('*')
      next if param.type.matches?(/(?<![\w])Context(?![\w.])/) ||
              param.default.matches?(/\A(?:\w+\.)*(?:Depends|CurrentContext)\s*\(/)
      Param.new(param.name, "", "json")
    end
  end

  private def resolve_mcp_server(server : McpExtractor::Server | McpExtractor::Import,
                                 imports : McpImports, path : ::String, base_path : ::String) : Tuple(McpExtractor::Server, ::String)?
    return {server, path} if server.is_a?(McpExtractor::Server)
    imported = imported_mcp_declarations(server, imports, path, base_path) || return
    binding = imported.declarations.servers[server.name]? || return
    {binding, imported.path}
  end

  private def resolve_mcp_sdk(server : McpExtractor::Server, imports : McpImports,
                              path : ::String) : McpExtractor::SDK?
    sdk = server.sdk
    return sdk if sdk.is_a?(McpExtractor::SDK)
    base_path = python_base_path_for(path)
    sdk.each do |base|
      resolved = imported_mcp_declarations(base, imports, path, base_path).try(&.declarations.classes[base.name]?)
      return resolved if resolved.is_a?(McpExtractor::SDK)
    end
    nil
  end

  private def mcp_owner?(server : McpExtractor::Server, imports : McpImports, path : ::String) : Bool
    sdk = resolve_mcp_sdk(server, imports, path)
    sdk == mcp_sdk || (sdk == McpExtractor::SDK::LowLevel && !server.binding && mcp_sdk.mcp_server?)
  end

  private def imported_mcp_declarations(import : McpExtractor::Import, imports : McpImports,
                                        path : ::String, base_path : ::String) : McpImport?
    key = {path, import}
    imports.fetch(key) { imports[key] = read_mcp_import(import, path, base_path) }
  end

  private def read_mcp_import(import : McpExtractor::Import, path : ::String, base_path : ::String) : McpImport?
    # Absolute imports in a monorepo often start at the Python project or its
    # src layout. Resolve the single statement to preserve local alias scope.
    project = python_project_root(path)
    statement = import.statement
    roots = [project, File.join(project, "src"), base_path].uniq
    locator = CodeLocator.instance
    roots.each do |root|
      target = find_imported_modules(root, path, statement)[import.local]?.try(&.first.presence) unless import.mod.starts_with?("...")
      target ||= Noir::ImportGraph::Python.find_imported_symbols(root, path, statement)[import.local]?.try(&.first)
      next unless target && (registered = locator.source_path?(target))
      next if python_test_path?(registered)
      return McpImport.new(registered, McpExtractor.extract(read_file_content(registered)))
    end
    nil
  end
end
