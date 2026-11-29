import subprocess
from fastmcp import Context, FastMCP
from fastmcp.dependencies import CurrentContext, Depends
from fastmcp.tools import Tool
from typing import Optional

from external import imported_tool

SERVER_NAME = "Example Server"
mcp = FastMCP(name=SERVER_NAME)
TOOL_NAME = choose_name()


@mcp.tool
def bare(value, /, *args, active=True, **kwargs):
    return value, active


@mcp.tool()
def empty_tool():
    pass


@mcp.tool(name="fixed_command", description="Run a fixed example command")
def run_example(label: str, *, ctx: Context, default_ctx=CurrentContext()):
    subprocess.run(["echo", "mcp fixture"], check=True)
    return label


@mcp.tool("positional_tool")
def renamed_tool(value: str, ctx: Context[None], dependency=Depends(get_dependency)):
    return value


@mcp.prompt
def bare_prompt(topic: str, context: Optional[Context]):
    return topic


@mcp.prompt()
def empty_prompt(topic: str, context: Context | None):
    return topic


@mcp.prompt(name="named_prompt", description="A named prompt")
def keyword_prompt(subject, extra: RequestContext):
    return subject


@mcp.prompt("positional_prompt")
def renamed_prompt(person):
    return person


@mcp.resource("item://{item_id}")
def item(item_id, ignored):
    return item_id


@mcp.resource(uri="search://items{?q,page}", name="search")
def search_items(q, page, ignored):
    return q


def call_empty(value):
    return value


def call_named(value):
    return value


def call_prompt(topic):
    return topic


mcp.tool()(call_empty)
mcp.tool(
    name="call_named_tool",
)(call_named)
mcp.prompt("call_prompt")(call_prompt)
mcp.tool(name="external_tool")(imported_tool)


def add_plain(amount):
    return amount


def add_named(amount):
    return amount


def add_wrapped(object_id):
    return object_id


mcp.add_tool(add_plain)
mcp.add_tool(add_named, name="added_name")
mcp.add_tool(Tool.from_function(add_wrapped, name="wrapped_name"))
mcp.add_tool(imported_tool)


@mcp.tool(name=TOOL_NAME)
def unresolved(value):
    return value


@mcp.prompt(f"prompt-{TOOL_NAME}")
def unresolved_prompt(topic):
    return topic


class Application:
    def __init__(self):
        self.mcp = FastMCP()

    def register(self):
        self.mcp.tool(name="method_tool")(self.method)

        @self.mcp.tool
        def nested(value):
            return value

    def method(self, key: str):
        return key


def create_app():
    local = FastMCP("factory")

    @local.tool
    def factory_tool(parameter):
        return parameter

    return local
