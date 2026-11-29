from mcp.types import ToolAnnotations


def register(server):
    @server.tool(annotations=ToolAnnotations())
    def types_only(value):
        return value
