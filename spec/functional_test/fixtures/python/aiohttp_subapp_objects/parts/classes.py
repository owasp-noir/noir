from aiohttp import web


async def h(request):
    return web.Response(text="ok")


class Module:
    def __init__(self):
        self.app = web.Application()
        self.app.router.add_get("/init", h)


class Builder:
    def build(self):
        app = web.Application()
        app.router.add_get("/built", h)
        return app


class SubApp(web.Application):
    def __init__(self):
        super().__init__()
        self.router.add_get("/subclass", h)


class Server:
    def __init__(self):
        self.app = web.Application()
        self.admin = web.Application()
        self.app.add_subapp("/panel", self.admin)

    def routes(self):
        self.admin.router.add_get("/later", h)
