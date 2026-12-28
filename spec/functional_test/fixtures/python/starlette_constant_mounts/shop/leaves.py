from starlette.applications import Starlette
from starlette.routing import Route


async def leaf(request):
    return None


shared_routes = [Route("/shared", leaf)]
sub_app = Starlette(routes=[Route("/sub", leaf)])
