from mcp import ClientSession
from mcp import types
from another_library import Tool

Tool(name="unrelated", inputSchema={"properties": {"ignored": {}}})
Tool(name="other_library", func=lambda: None)
types.Tool(name="no_schema", func=lambda: None)


def shadowed_types(types):
    return types.Tool(name="unrelated_module", input_schema={})


def query(session: ClientSession):
    return session.call_tool("client_call", {"value": 1})
