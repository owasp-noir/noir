from starlette.routing import Mount, Route, Router

KNOWN = "/known"


async def show(request):
    return None


listed = Router(routes=[Mount(KNOWN, routes=[Route("/listed", show)])])
