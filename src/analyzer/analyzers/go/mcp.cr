require "../../engines/go_engine"
require "../../engines/mcp_endpoint_support"
require "../../../miniparsers/go_mcp_extractor"

module Analyzer::Go
  class Mcp < GoEngine
    include McpEndpointSupport
    analyzer_for "go_mcp"

    def analyze
      sources = get_files_by_extension(".go").reject { |path| go_test_path?(path) }.to_h do |path|
        {path, read_file_content(path)}
      end
      scope = named_handler_scope(sources, infer_module: true)
      wrappers = Noir::GoMcpExtractor.discover_wrappers(sources)
      sources.each do |path, source|
        next unless source.includes?(Noir::GoMcpExtractor::SDK) ||
                    Noir::GoMcpExtractor.may_call_wrapper?(path, source, wrappers, scope.import_dirs)
        Noir::GoMcpExtractor.extract(source, path, scope.structs, wrappers: wrappers, import_dirs: scope.import_dirs).each do |registration|
          params = registration.params.map { |name| Param.new(name, "", "json") }
          endpoint = mcp_endpoint(registration.kind, registration.name, path, registration.line,
            params: params, server: registration.server, server_fallback: registration.receiver, uri: registration.uri,
            name_resolved: registration.name_resolved)
          @result << endpoint
        end
      end
      @result
    end
  end
end
