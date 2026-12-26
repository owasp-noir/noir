from aiohttp import web


async def h(request):
    return web.Response(text="ok")


def make_service():
    app = web.Application()
    app.router.add_get("/nested-project", h)
    return app
