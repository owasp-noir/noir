from litestar import Litestar, asgi
from starlette.applications import Starlette
from starlette.routing import Route


async def index(request):
    return None


inline = asgi(path="/sites/{site}", is_mount=True)(
    Starlette(routes=[Route("/hello", index)])
)
named = Starlette(routes=[Route("/status", index)])
public = asgi(path="/public", is_mount=True)(named)
app = Litestar(route_handlers=[inline, public])
