import os

from litestar import Litestar, asgi
from starlette.applications import Starlette
from starlette.routing import Route

SITES = "/sites/{site}"


async def index(request):
    return None


inline = asgi(path=SITES, is_mount=True)(Starlette(routes=[Route("/hello", index)]))
unread = asgi(path=os.environ["PREFIX"], is_mount=True)(Starlette(routes=[Route("/unread", index)]))
default = asgi(is_mount=True)(Starlette(routes=[Route("/default", index)]))
app = Litestar(route_handlers=[inline, unread, default])
