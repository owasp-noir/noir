"""Parameters and other objects that share the name of a root app."""

from aiohttp import web

import plugin


async def h(request):
    return web.Response(text="ok")


def mount(root, app):
    root.add_subapp("/a", app)


def mount_made(root, app):
    root.add_subapp("/made", app)


def mount_sub(root, sub):
    root.add_subapp("/passed", sub)


# Never mounted, unlike the `sub` that mount_sub() gets.
sub = web.Application()
sub.router.add_get("/module-sub", h)


def make_app():
    app = web.Application()
    app.router.add_get("/made-invoices", h)
    return app


def make_aliased():
    part = web.Application()
    part.router.add_get("/aliased", h)
    return part


def make_escaped():
    part = web.Application()
    part.router.add_get("/escaped", h)
    return part


def make_first():
    part = web.Application()
    part.router.add_get("/first-build", h)
    return part


def make_second():
    part = web.Application()
    part.router.add_get("/second-build", h)
    return part


build = make_aliased
build_escaped = make_escaped


class Setup:
    def wire(self, target):
        target.router.add_get("/by-method", h)


def create_plain():
    app = web.Application()
    app.router.add_get("/health", h)
    billing = web.Application()
    billing.router.add_get("/invoices", h)
    mount(app, billing)
    return app


def create_made():
    app = web.Application()
    app.router.add_get("/made-health", h)
    mount_made(app, make_app())
    app.add_subapp("/plugin", plugin.app)
    return app


def create_passed():
    main = web.Application()
    other = web.Application()
    other.router.add_get("/other", h)
    mount_sub(main, other)
    by_method = web.Application()
    Setup().wire(by_method)
    main.add_subapp("/method-call", by_method)
    main.add_subapp("/alias", build())
    # plugin.run() may serve the app of build_escaped() on its own.
    main.add_subapp("/escaped-too", build_escaped())
    plugin.run(build_escaped)
    # One name for two functions is not followed.
    rebuilt = make_first
    main.add_subapp("/rebuilt-one", rebuilt())
    rebuilt = make_second
    main.add_subapp("/rebuilt-two", rebuilt())
    return main
