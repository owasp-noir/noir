from agents import Agent, tool
from fastmcp import FastMCP
from mcp import ClientSession
from mcp.client import Client

agent = Agent()
mcp = SomethingElse()


@agent.tool
def agent_tool(value):
    return value


@tool
def bare_tool(value):
    return value


@mcp.tool()
def fake_server(value):
    return value


def use_client(session: ClientSession, client: Client):
    session.call_tool("x", {"value": 1})
    client.list_tools()


class OtherApplication:
    def __init__(self):
        self.mcp = SomethingElse()

    def register(self):
        self.mcp.tool(name="other_object")(self.method)

    def method(self, value):
        return value
