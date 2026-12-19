require "../../engines/rust_engine"
require "../../engines/mcp_endpoint_support"
require "../../../miniparsers/rust_mcp_extractor"

module Analyzer::Rust
  class Mcp < RustEngine
    include McpEndpointSupport
    analyzer_for "rust_mcp"

    protected def crate_dependencies : Array(String)
      ["rmcp"]
    end

    protected def analyze_file(path : String) : Array(Endpoint)
      source = read_file_content(path)
      return [] of Endpoint unless source.includes?("rmcp")
      test_regions = RustEngine.collect_cfg_test_regions(source)
      Noir::RustMcpExtractor.extract(source, test_regions).map do |entry|
        params = entry.params.map { |name| Param.new(name, "", "json") }
        mcp_endpoint(entry.kind, entry.name, path, entry.line, params: params, server_fallback: entry.server, uri: entry.uri,
          name_resolved: entry.resolved)
      end
    end
  end
end
