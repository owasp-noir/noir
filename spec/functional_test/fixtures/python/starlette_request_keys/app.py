from types import SimpleNamespace

from starlette.applications import Starlette
from starlette.endpoints import HTTPEndpoint
from starlette.routing import Route

PREFIX = "X-"
TRACE = PREFIX + "Trace"
PAGE = "stale"
PAGE = "page"
req = SimpleNamespace(headers={})


async def read(req, fallback=req.headers.get("static")):
    return req.query_params.get(PAGE, fallback), req.headers[TRACE]


async def scoped(req):
    PAGE = "session"
    return req.cookies.get(PAGE)


async def dynamic(req):
    key = req.query_params.get("field")
    return req.headers.get(key)


class Detail(HTTPEndpoint):
    async def get(self, request):
        return request.headers[TRACE]


app = Starlette(routes=[
    Route("/read", read),
    Route("/scoped", scoped),
    Route("/dynamic", dynamic),
    Route("/detail", Detail),
])
