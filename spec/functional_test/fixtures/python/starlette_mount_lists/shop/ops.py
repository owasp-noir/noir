from starlette.routing import Route


async def metrics(request):
    pass


routes = [Route("/metrics", metrics)]
