from fastmcp import FastMCP

mcp = FastMCP("tests")


@mcp.tool
def test_only(value):
    return value
