from starlette.applications import Starlette
from starlette.routing import Mount, Route, Router, WebSocketRoute


async def home(request):
    return None


routes = [Route("/users/{name}", home)]
app = Starlette(routes=[
    Mount("/orgs/{org_id:int}", app=Router(routes)),
    Mount("/api", app=Starlette(routes=[
        Mount("/v2", app=Router([WebSocketRoute("/live", home)]))
    ])),
])
app.mount("/public", Router(routes=[Route("/status", home)]))
