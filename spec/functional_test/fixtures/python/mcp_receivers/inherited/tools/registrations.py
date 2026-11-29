from fastmcp import FastMCP
from mcp.server import (
    Server,
    FastMCP as ReexportedFastMCP,
)
from ..server import app as imported_server

fast = FastMCP("review")
legacy = ReexportedFastMCP("re-exported")

TOOL = "const_tool"
FACTORY_NAME = "string_factory_only"
DYNAMIC_FACTORY_NAME = choose_name()
DYNAMIC_DECORATOR_NAME = choose_name()


@imported_server.tool()
def nested_search(query: str):
    return query


@legacy.tool
def reexported(value: str):
    return value


class Actions:
    def install(self):
        fast.tool(self.selected)

    def selected(self, item_id: str):
        return item_id


def plain(value: int):
    return value


fast.tool(plain)
fast.tool(plain, name="plain2")


def describe(topic: str):
    return topic


fast.prompt(describe, name="review_prompt")


def install(handler):
    fast.tool(handler)


@fast.tool(name=TOOL)
def from_constant(x: int):
    return x


fast.tool("literal_factory_only")
fast.tool(FACTORY_NAME)
fast.tool(f"formatted-{TOOL}")


def local_factory():
    label = "local_factory_only"
    return fast.tool(label)


def chained(query: str):
    return query


fast.tool(DYNAMIC_FACTORY_NAME)(chained)


@fast.tool(DYNAMIC_DECORATOR_NAME)
def decorated(limit: int):
    return limit
