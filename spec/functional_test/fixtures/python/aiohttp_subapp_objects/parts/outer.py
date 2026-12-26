from aiohttp import web

from .inner import make_inner, setup_inner


async def h(request):
    return web.Response(text="ok")


def make_outer():
    app = web.Application()
    app.router.add_get("/own", h)
    setup_inner(app)
    app.add_subapp("/inner", make_inner())
    return app
