def register(server):
    @server.tool
    def no_sdk(value):
        return value
