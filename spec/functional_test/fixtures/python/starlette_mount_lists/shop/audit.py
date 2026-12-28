from starlette.routing import Route


async def logs(request):
    pass


routes = [Route("/logs", logs)]
