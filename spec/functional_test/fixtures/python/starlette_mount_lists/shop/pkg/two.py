from starlette.routing import Route


async def two(request):
    pass


urls = [Route("/pkg_two", two)]
