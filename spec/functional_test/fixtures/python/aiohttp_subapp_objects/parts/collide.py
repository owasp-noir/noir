from aiohttp import web


async def h(request):
    return web.Response(text="ok")


def make_left():
    sub = web.Application()
    sub.router.add_get("/make-left", h)
    return sub


def make_right():
    sub = web.Application()
    sub.router.add_get("/make-right", h)
    return sub


def mount_left(app):
    child = web.Application()
    child.router.add_get("/mount-left", h)
    app.add_subapp("/l", child)


def mount_right(app):
    child = web.Application()
    child.router.add_get("/mount-right", h)
    app.add_subapp("/r", child)


def rebound(app):
    part = web.Application()
    part.router.add_get("/before", h)
    app.add_subapp("/part-a", part)
    part = web.Application()
    part.router.add_get("/after", h)
    app.add_subapp("/part-b", part)
