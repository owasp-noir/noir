from functools import wraps

from aiohttp import web


async def h(request):
    return web.Response(text="ok")


def cached(make):
    return wraps(make)(lambda: make())


@cached
def make_cached():
    app = web.Application()
    app.router.add_get("/cached", h)
    return app


def make_dynamic():
    app = web.Application()
    app.router.add_get("/called-elsewhere", h)
    return app


def setup_loose(target):
    target.router.add_get("/loose", h)
