from mcp.server.mcpserver import MCPServer

mcp = MCPServer("tests")


@mcp.tool
def test_only(value):
    return value
