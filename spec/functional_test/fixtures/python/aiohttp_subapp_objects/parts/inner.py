from aiohttp import web


async def h(request):
    return web.Response(text="ok")


def make_inner():
    app = web.Application()
    app.add_routes([web.get("/deep", h)])
    return app


def setup_inner(app):
    app.router.add_get("/from-setup", h)
