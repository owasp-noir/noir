from fastmcp import FastMCP


def first(a: int) -> int:
    return a


def second(b: int) -> int:
    return b


class Registry:
    """Not a server. Its add_tool only stores what it is given."""

    def __init__(self):
        self.items = []

    def add_tool(self, component):
        self.items.append(component)

    def collect(self, component):
        self.add_tool(component)


class Toolbox(FastMCP):
    def install(self, extra):
        self.add_tool(extra)

        @self.tool
        def ping(target: str) -> str:
            return target


toolbox = Toolbox("Toolbox Server")
for fn in (first, second):
    toolbox.add_tool(fn)
