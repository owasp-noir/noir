from .server import mcp as service


@service.tool
def relative_call(value):
    return value
