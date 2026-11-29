from mcp.server import Server
from mcp.types import Tool as McpTool

primary = Server("primary")
secondary = Server(name="secondary")

tool = McpTool(name="unassigned", input_schema={})
