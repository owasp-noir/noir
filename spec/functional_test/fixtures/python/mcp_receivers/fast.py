from typing import Optional

from fastmcp import FastMCP as FastServer
from mcp.server.mcpserver import MCPServer as OfficialServer


class LocalFastServer(FastServer):
    pass


def register_fast(receiver: Optional[FastServer]):
    @receiver.tool("optional_fast")
    async def tool(app_name: str):
        return app_name


def register_union(receiver: FastServer | None):
    @receiver.resource("items://{item}")
    def from_union(item: str):
        return item


def register_official(receiver: "Optional[OfficialServer]"):
    @receiver.prompt()
    def official_prompt(subject):
        return subject


def register_subclass(receiver: "LocalFastServer | None"):
    @receiver.tool
    def subclass_tool(keyword):
        return keyword


def register_unknown(receiver: UnknownType):
    @receiver.tool()
    def unknown_type(value):
        return value


def register_untyped(receiver):
    @receiver.tool
    def untyped_fast(topic):
        return topic


class MixedTools:
    def __init__(self, receiver: "OfficialServer | None"):
        self.services = receiver

    def register(self):
        @self.services.tool
        def typed_attribute(value):
            return value
