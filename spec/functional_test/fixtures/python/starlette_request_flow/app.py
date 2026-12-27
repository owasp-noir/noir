from starlette.applications import Starlette
from starlette.endpoints import HTTPEndpoint
from starlette.routing import Route


async def ordered(req):
    payload = {"before": 1}
    payload.get("before")
    payload = await req.json()
    result = payload.get("name")
    payload = {}
    return result, payload.get("after")
    req.headers["unreachable"]


async def aliases(req):
    reader = req
    options = reader.query_params
    cookies = req.cookies
    headers = reader.headers
    return options.getlist("tag"), cookies["session"], headers.get("X-Trace")


async def local(request):
    if False:
        await request.json()
        request.query_params["dead"]
    other.request.headers.get("foreign")
    request = other
    return request.cookies.get("local")


async def inline(request):
    return (await request.json()).get("item"), (await request.form(max_fields=32))["token"]


async def branches(request):
    values = request.cookies
    if enabled:
        values = request.headers
        values.get("X-Client")
    else:
        values = request.query_params
        values["page"]
    return values.get("key")


async def upload(request):
    async with request.form(max_files=1) as data:
        return data.getlist("file")


class Scoped(HTTPEndpoint):
    async def get(self, request):
        options = request.query_params
        selected = [options.get("shadowed") for options in items]
        return options.get("term"), self.request.headers.get("X-App")


routes = [
    Route("/ordered", ordered, methods=["POST"]),
    Route("/aliases", aliases),
    Route("/local", local),
    Route("/inline", inline, methods=["POST"]),
    Route("/branches", branches),
    Route("/upload", upload, methods=["POST"]),
    Route("/scoped", Scoped),
]
app = Starlette(routes=routes)
