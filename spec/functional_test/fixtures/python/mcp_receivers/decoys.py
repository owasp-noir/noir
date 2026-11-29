from agents import Agent
from mcp.server.mcpserver import Context


class Plugin:
    pass


def setup(agent: Agent):
    @agent.tool
    def unrelated(value):
        return value


def known_local(plugin: "Plugin | None"):
    @plugin.tool
    def local_decoy(value):
        return value


def known_builtin(value: str):
    @value.tool
    def builtin_decoy():
        pass


def overwritten(server):
    server = Agent()

    @server.tool
    def rebound_receiver(value):
        return value


def unpacked(server):
    server, other = Agent(), None

    @server.tool
    def rebound_via_unpacking(value):
        return value


class Overwritten:
    def __init__(self, server):
        server = Plugin()
        self.receiver = server

    def register(self):
        @self.receiver.tool
        def rebound_attribute():
            pass
