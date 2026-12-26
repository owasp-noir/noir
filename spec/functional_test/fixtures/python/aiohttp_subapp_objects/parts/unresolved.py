"""Mounts whose prefix or object is not certain keep the plain path."""

from aiohttp import web

from .helpers import make_cached, make_dynamic, setup_loose

PREFIX = "/constant"


async def h(request):
    return web.Response(text="ok")


def attach(root, routes):
    app = web.Application()
    app.add_routes(routes)
    root.add_subapp("/attached", app)


def mount_unresolved(app):
    # One name, one known prefix: it says nothing about the second object.
    item = web.Application()
    item.router.add_get("/known-prefix", h)
    app.add_subapp("/known", item)
    item = web.Application()
    item.router.add_get("/constant-prefix", h)
    app.add_subapp(PREFIX, item)

    looped = web.Application()
    looped.router.add_get("/looped", h)
    for prefix, entry in [("/loop", looped)]:
        app.add_subapp(prefix, entry)

    app.add_subapp("/decorated", make_cached())
    app.add_subapp("/dynamic", getattr(app, "make")(make_dynamic))
    options = {"target": app}
    setup_loose(**options)

    # The same function links a different pair on each call.
    left, right = web.Application(), web.Application()
    attach(left, [web.get("/pair-one", h)])
    attach(right, [web.get("/pair-two", h)])
    app.add_subapp("/pairs-l", left)
    app.add_subapp("/pairs-r", right)
