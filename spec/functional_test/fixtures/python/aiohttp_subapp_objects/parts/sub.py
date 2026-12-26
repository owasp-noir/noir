from aiohttp import web


async def h(request):
    return web.Response(text="ok")


billing_routes = web.RouteTableDef()


@billing_routes.get("/invoices/{invoice_id}")
async def get_invoice(request):
    return web.Response(text=request.match_info["invoice_id"])


def create_billing():
    billing = web.Application()
    billing.router.add_get("/invoices", h)
    billing.add_routes(billing_routes)
    return billing


def setup_admin(app):
    app.router.add_get("/users", h)


async def make_async():
    app = web.Application()
    app.router.add_get("/coroutine", h)
    return app


sub = web.Application()
sub.router.add_get("/module", h)

table = web.RouteTableDef()


@table.get("/table")
async def in_table(request):
    return web.Response(text="ok")


route_list = [web.get("/list", h)]


def get_routes():
    return [web.get("/returned", h)]


def make_twice():
    app = web.Application()
    app.router.add_get("/twice", h)
    return app


def setup_shared(application):
    application.router.add_get("/common", h)


def setup_router(router):
    router.add_get("/routed", h)


def setup_keyword(name, target=None):
    target.router.add_get("/named", h)


def setup_wired(app):
    app.router.add_get("/through", h)
