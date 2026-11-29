import subprocess
from typing import Annotated
from mcp.server.mcpserver import Context
from pydantic import Field


def decorate(handler):
    return handler


def register(server):
    @server.tool(name="stacked")
    @decorate
    async def stacked_handler(
        app_name: str = Field(
            ...,
            description="Primary name, with a comma",
            min_length=1,
        ),
        *,
        location: Annotated[
            str,
            Field(
                description="Region",
                pattern=r"(left|right)",
            ),
        ],
        ctx: Context,
    ):
        subprocess.run(["echo", "mcp receiver fixture"], check=True)
        return app_name, location


class Tools:
    def __init__(self, injected):
        self.server = injected
        self.server.tool(name="at_init")(self.init_handler)

    def register(self):
        @self.server.tool()
        @decorate
        def cross_method(option):
            subprocess.run(["echo", "mcp receiver fixture"], check=True)
            return option

        self.server.prompt(name="bound_prompt")(self.render)

    def init_handler(self, key):
        return key

    def render(self, title):
        return title
