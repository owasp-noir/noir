require "../../engines/mcp_endpoint_support"
require "../../../miniparsers/csharp_mcp_extractor"
require "./common"

module Analyzer::CSharp
  class Mcp < Analyzer
    include McpEndpointSupport
    analyzer_for "cs_mcp"

    alias Extractor = Noir::CSharpMcpExtractor

    def analyze
      projects = get_files_by_extension(".csproj")
      roots = Common.project_roots(projects)
      scopes = ordered_scan_files(get_files_by_extension(".cs")) do |path|
        next if Common.csharp_test_path?(base_relative_path(path))
        source = read_file_content(path)
        next unless source.includes?("McpServer") || source.includes?("ModelContextProtocol.Server") || source.includes?("WithTools") || source.includes?("WithPrompts") || source.includes?("WithResources")
        {path, Noir::CSharpLexer.new(source)}
      end.group_by { |path, _| Common.project_root_for(path, roots) }

      scopes.each do |root, files|
        registrations = files.flat_map { |_, lexer| Extractor.registrations(lexer) }
        registrations.uniq!
        next if registrations.empty?
        global_import = files.any? { |_, lexer| lexer.masked_source.matches?(/\bglobal\s+using\s+ModelContextProtocol\.Server\s*;/) }
        project = projects.find { |path| File.dirname(path) == root }
        server = project.try { |path| File.basename(path, ".csproj") }
        files.each do |path, lexer|
          next unless lexer.masked_source.includes?("McpServer")
          sdk_imported = global_import || lexer.masked_source.matches?(Extractor::IMPORT)
          Extractor.extract(lexer, registrations, sdk_imported).each do |capability|
            params = capability.params.map { |name| Param.new(name, "", "json") }
            @result << mcp_endpoint(capability.kind, capability.name, path, capability.line,
              params: params, server_fallback: server, uri: capability.uri, name_resolved: capability.resolved)
          end
        end
      end
      @result
    end
  end
end
