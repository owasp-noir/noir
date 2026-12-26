from aiohttp import web


async def h(request):
    return web.Response(text="ok")


sub = web.Application()
sub.router.add_get("/attribute", h)


def make():
    app = web.Application()
    app.router.add_get("/made", h)
    return app
