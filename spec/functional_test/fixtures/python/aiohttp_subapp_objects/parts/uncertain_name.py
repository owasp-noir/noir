"""An app that may be the one mounted under its name keeps that prefix."""

from aiohttp import web


async def h(request):
    return web.Response(text="ok")


def mount(root, app):
    root.add_subapp("/maybe", app)


def create_uncertain():
    app = web.Application()
    app.router.add_get("/listed", h)
    root = web.Application()
    root.router.add_get("/uncertain-root", h)
    for each in [mount]:
        each(root, app)
    return root
