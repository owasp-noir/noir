from typing import Annotated

from litestar import Litestar, Router, asgi, get
from litestar.params import CookieParameter, HeaderParameter, QueryParameter


@get("/")
async def index(
    version: Annotated[str, HeaderParameter(name="X-Version")],
    locale: Annotated[str, CookieParameter(name="site-locale")],
    page_size: Annotated[int, QueryParameter(name="pageSize")],
    limit: Annotated[int, QueryParameter(le=100)],
) -> str:
    return "home"


@get("/items/{item_id:int}")
async def item(item_id: int) -> int:
    return item_id


subapp = Litestar(route_handlers=[index, item])
app = Litestar(
    route_handlers=[
        asgi(path="/one", is_mount=True, lifespan=True)(subapp),
        Router(path="/api", route_handlers=[asgi("/two", is_mount=True)(subapp)]),
    ]
)
