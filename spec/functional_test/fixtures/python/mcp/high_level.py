from mcp.server.mcpserver import MCPServer as OfficialServer
from mcp.server.fastmcp import FastMCP
from mcp.types import Tool

mcp = OfficialServer("official")
compat = FastMCP("compat")


@compat.tool
def compatibility_tool(text: str):
    return text


@mcp.tool
def summarize(text: str, ctx: Context):
    return text


def convert(number):
    return str(number)


mcp.tool(name="conversion")(convert)
mcp.add_tool(convert, name="added")


@mcp.prompt("intro")
async def intro_prompt(name: str):
    return name


@mcp.resource(uri="docs://{doc_id}", name="document")
def doc(doc_id: str, ignored):
    return doc_id


Tool(name="no_schema", description="Not a declared tool")
