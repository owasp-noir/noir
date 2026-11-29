from mcp.server.lowlevel import Server
from mcp import Tool
import mcp.types as types

server = Server("low-level")


@server.list_tools()
async def list_tools():
    return [
        Tool(
            name="older",
            description="Uses inputSchema",
            inputSchema={
                "type": "object",
                "properties": {"text": {"type": "string"}, "limit": {"type": "integer"}},
            },
        ),
        types.Tool(
            name="newer",
            description="Uses input_schema",
            input_schema={"properties": {"value": {"type": "number"}}},
        ),
        types.Tool(name="opaque_schema", input_schema=make_schema()),
        Tool(name=tool_name, input_schema={"properties": {"ignored": {}}}),
    ]
