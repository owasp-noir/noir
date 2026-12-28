from functools import partial

from starlette.applications import Starlette
from starlette.routing import Mount, Route


async def show(request):
    return None


given = [Route("/given", show)]
default = [Route("/default", show)]
bound = [Route("/bound", show)]
printed = [Route("/printed", show)]
print(len(printed))


def make(given):
    return Starlette(routes=[Mount("/api", routes=given)])


def make_default(default=default):
    return Starlette(routes=[Mount("/api", routes=default)])


first = make(given)
second = make_default()
third = partial(Starlette, routes=bound)
app = Starlette(routes=[
    Mount("/v2", routes=given),
    Mount("/v2", routes=default),
    Mount("/v2", routes=[*bound]),
    Mount("/v2", routes=[*printed]),
])
