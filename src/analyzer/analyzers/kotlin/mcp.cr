require "../../engines/kotlin_engine"
require "../../engines/mcp_endpoint_support"
require "../../../miniparsers/kotlin_mcp_extractor"

module Analyzer::Kotlin
  class Mcp < Analyzer
    include McpEndpointSupport
    analyzer_for "kotlin_mcp"

    def analyze
      ordered_scan_files(get_files_by_extension(".kt")) do |path|
        next if KotlinEngine.test_path?(base_relative_path(path))
        source = read_file_content(path)
        next unless Noir::KotlinMcpExtractor.potential_source?(source)
        Noir::KotlinMcpExtractor.extract(source).map do |entry|
          params = entry.params.map { |name| Param.new(name, "", "json") }
          mcp_endpoint(entry.kind, entry.name, path, entry.line, params: params, server: entry.server, uri: entry.uri,
            name_resolved: entry.resolved)
        end
      end.each { |endpoints| @result.concat(endpoints) }
      @result
    end
  end
end
