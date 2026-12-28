from starlette.routing import Route, Router


async def show(request):
    return None


router = Router(routes=[Route("/leaf-b", show)])
