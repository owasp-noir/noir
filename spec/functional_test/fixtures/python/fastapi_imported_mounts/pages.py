from starlette.applications import Starlette
from starlette.routing import Route


async def profile(request):
    return None


app = Starlette(routes=[Route("/profiles/{name}", profile)])
