from aiohttp import web

from parts import modattr
from parts.classes import Builder, Module, Server, SubApp
from parts.collide import make_left, make_right, mount_left, mount_right, rebound
from parts.outer import make_outer
from parts.sub import create_billing, get_routes, make_async, make_twice, route_list, setup_admin
from parts.sub import setup_keyword, setup_router, setup_shared, table
from parts.sub import sub as imported
from parts.unresolved import mount_unresolved
from wiring import wire


async def h(request):
    return web.Response(text="ok")


def make_same():
    app = web.Application()
    app.router.add_get("/factory", h)
    return app


def setup_same(target):
    target.router.add_get("/setup", h)


def mount(parent, child):
    parent.add_subapp("/pair", child)


async def create_app():
    app = web.Application()
    app.router.add_get("/", h)

    # Sub-apps on their own variables, nested: always worked.
    reports = web.Application()
    reports.add_routes([web.get("/reports", h)])
    api = web.Application()
    api.router.add_get("/status", h)
    api.add_subapp("/v1/", reports)
    app.add_subapp("/api/", api)

    # Built or set up by a function, here or in another module.
    app.add_subapp("/billing/", create_billing())
    admin = web.Application()
    setup_admin(admin)
    app.add_subapp("/admin", admin)
    same_app = make_same()
    app.add_subapp("/same", same_app)
    set_up = web.Application()
    setup_same(set_up)
    app.add_subapp("/same2", set_up)
    app.add_subapp("/async", await make_async())
    app.add_subapp("/outer", make_outer())

    # Imported objects.
    app.add_subapp("/imported", imported)
    app.add_subapp("/attr", modattr.sub)
    app.add_subapp("/attrcall", modattr.make())
    tables = web.Application()
    tables.add_routes(table)
    tables.add_routes(route_list)
    tables.add_routes(get_routes())
    app.add_subapp("/tables", tables)

    # One function, several apps.
    app.add_subapp("/twice-a", make_twice())
    app.add_subapp("/twice-b", make_twice())
    shared = web.Application()
    setup_shared(app)
    setup_shared(shared)
    app.add_subapp("/shared", shared)

    # The router or a keyword argument.
    routed = web.Application()
    setup_router(routed.router)
    app.add_subapp("/router", routed)
    named = web.Application()
    setup_keyword("k", target=named)
    app.add_subapp(prefix="/keyword", subapp=named)

    # One name, several objects.
    app.add_subapp("/left", make_left())
    app.add_subapp("/right", make_right())
    mount_left(app)
    mount_right(app)
    rebound(app)

    # Each call mounts its own pair.
    one = web.Application()
    two = web.Application()
    first = web.Application()
    first.router.add_get("/first", h)
    second = web.Application()
    second.router.add_get("/second", h)
    mount(one, first)
    mount(two, second)
    app.add_subapp("/one", one)
    app.add_subapp("/two", two)

    # Objects.
    module = Module()
    app.add_subapp("/object", module.app)
    app.add_subapp("/method", Builder().build())
    app.add_subapp("/class", SubApp())
    server = Server()
    server.routes()
    app.add_subapp("/server", server.app)

    wired = web.Application()
    wire(wired)
    app.add_subapp("/wired", wired)
    mount_unresolved(app)
    return app


if __name__ == "__main__":
    web.run_app(create_app())
