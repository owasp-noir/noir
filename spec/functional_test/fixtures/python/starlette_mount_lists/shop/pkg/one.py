from starlette.routing import Route


async def one(request):
    pass


urls = [Route("/pkg_one", one)]
