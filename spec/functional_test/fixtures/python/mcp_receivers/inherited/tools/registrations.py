import builtins
import mcp.server
import settings

from fastmcp import FastMCP
from mcp import server
from mcp.server import (
    Server,
    FastMCP as ReexportedFastMCP,
)
from ..server import app as imported_server
from operator import neg as imported_handler

fast = FastMCP("review")
legacy = ReexportedFastMCP("re-exported")
qualified = mcp.server.FastMCP("qualified")
module_server = server.FastMCP("module-server")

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

    def install_on(self, mcp):
        mcp.tool(self.selected)

    @classmethod
    def install_class(cls, mcp):
        mcp.tool(cls.load)

    @classmethod
    def load(cls, key: str):
        return key


def plain(value: int):
    return value


fast.tool(plain)
fast.tool(plain, name="plain2")
qualified.tool(plain, name="qualified_tool")
module_server.tool(plain, name="module_tool")
fast.tool(imported_handler)
fast.tool(builtins.str)
fast.tool(lambda value: value, name="direct_lambda")
fast.tool(Actions, name="constructor_tool")


def describe(topic: str):
    return topic


fast.prompt(describe, name="review_prompt")


def install(handler):
    fast.tool(handler)


def returned_factory(name: str):
    return fast.tool(name)


def returned_callable_factory():
    return fast.tool(plain, name="returned_callable_factory")


deco = fast.tool(settings.SEARCH_NAME)
assigned = fast.tool(plain, name="assigned_factory")
consume(fast.tool(plain, name="passed_factory"))


def summarize(llm, text):
    return llm.prompt(text)


def run(agent, spec):
    agent.tool(spec)


callback = plain
fast.tool(callback)
for candidate in [plain]:
    fast.tool(candidate)

fast.tool(unknown_handler.direct_member)
fast.add_tool(unknown_handler.runtime_member)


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
