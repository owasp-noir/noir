from mcp.server import MCPServer


def create_server():
    return MCPServer("factory")


app = create_server()


@app.tool
def factory_tool(text: str):
    return text


@app.custom_route("/official-health", methods=["GET"])
async def health(request):
    return request
