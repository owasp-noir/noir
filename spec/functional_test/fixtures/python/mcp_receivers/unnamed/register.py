from mcp.server.context import ServerRequestContext


class Plugin:
    def __init__(self, server):
        self.host = server

    def register(self):
        @self.host.prompt("fallback_prompt")
        def fallback(value):
            return value
