require "../../engines/python_engine"
require "./mcp_support"

module Analyzer::Python
  class MCP < PythonEngine
    include McpSupport
    analyzer_for "python_mcp"

    private def mcp_sdk : McpExtractor::SDK
      McpExtractor::SDK::MCPServer
    end
  end
end
