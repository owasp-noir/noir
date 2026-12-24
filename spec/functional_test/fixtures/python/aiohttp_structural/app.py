from aiohttp import web

app = web.Application()
sub = web.Application()
routes = web.RouteTableDef()
example = """app.router.add_get('/fake', pretend)"""


@routes.route(
    "POST",
    "/items/{id}",
)
async def create(request):
    """request.query.get("not-a-field")"""
    data = await request.json()
    return web.json_response({"name": data.get(
        "name",
    )})


async def ping(request):
    return web.Response(text=request.headers["X-Check"])


register = sub.router.add_route
register(
    handler=ping, path="/ping", method="GET",
)
sub.add_routes(routes)
app.add_subapp(
    "/api", sub,
)
