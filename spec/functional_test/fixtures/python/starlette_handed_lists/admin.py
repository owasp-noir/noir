from starlette.applications import Starlette
from starlette.routing import Route, Router

ADMIN = "/admin"


async def show(request):
    return None


router = Router(routes=[Route("/computed", show)])


def register(target, router):
    target.mount("/api", router)


admin = Starlette()
register(admin, router)
admin.mount(ADMIN, router)
