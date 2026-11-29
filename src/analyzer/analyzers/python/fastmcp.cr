require "../../engines/python_engine"
require "./mcp_support"

module Analyzer::Python
  class FastMCP < PythonEngine
    include McpSupport
    analyzer_for "python_fastmcp"

    private def mcp_sdk : McpExtractor::SDK
      McpExtractor::SDK::FastMCP
    end
  end
end
