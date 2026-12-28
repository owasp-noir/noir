from starlette.applications import Starlette
from starlette.responses import PlainTextResponse
from starlette.routing import Mount, Route, Router, WebSocketRoute
from starlette.staticfiles import StaticFiles

from shop import config, leaves
from shop.config import API_PREFIX, EMPTY_PREFIX, LEAF_PATH, ORG_PREFIX, SLASH_PREFIX
from shop.config import BASE as ROOT
from shop.leaves import sub_app
from shop.paths import PACKAGE_PREFIX


async def list_reports(request):
    return PlainTextResponse("reports")


LOCAL_PREFIX = "/local"
DERIVED_PREFIX = ROOT + "/derived"
OUTER = "/outer"
INNER = "/inner"
FIRST = "/first"
SECOND = "/second"
PREFIX = "/module-decoy"


def build_a():
    PREFIX = "/fn-a"
    return Mount(PREFIX, routes=[Route("/a", list_reports)])


def build_b():
    PREFIX = "/fn-b"
    return Mount(PREFIX, routes=[Route("/b", list_reports)])


def build_late():
    return Mount(LATE_PREFIX, routes=[Route("/late", list_reports)])


def build_each():
    PREFIX = "/fn-each"
    return [Mount(PREFIX, routes=[Route("/each", list_reports)]) for _ in range(1)]


LATE_PREFIX = "/bound-below"
router = Router()
router.mount(LOCAL_PREFIX + "/method", app=Router(routes=[Route("/m", list_reports)]))
extra = Starlette()
extra.add_route(LEAF_PATH + "/added", list_reports)
extra.add_websocket_route(f"{LEAF_PATH}/ws", list_reports)


def serve():
    """
    * api_routes: served below API_PREFIX only, like everything in *api_routes
    """


# *api_routes + the grown entries, all below one prefix.
api_routes = [Route("/listed", list_reports)]
api_routes += [Route("/grown", list_reports)]
api_routes.append(Route(LEAF_PATH + "/appended", list_reports))


# Two factories with a local list of the same name.
def app_one():
    routes = [Mount(FIRST, routes=[Route("/one", list_reports)]), Route(FIRST + "/leaf-one", list_reports)]
    return Starlette(routes=routes)


def app_two():
    routes = [Mount(SECOND, routes=[Route("/two", list_reports)])]
    return Starlette(routes=routes)


def leaf_routes():
    return [Route(LEAF_PATH + "/returned", list_reports)]


def build_inner():
    return Mount(INNER, routes=[Route("/built", list_reports)])


app = Starlette(routes=[
    Mount(API_PREFIX, routes=api_routes),
    Mount(SECOND, routes=leaf_routes()),
    Mount("/wrapped", routes=[build_inner()]),
    Mount(API_PREFIX, routes=[Route("/reports", list_reports)]),
    Mount("/plain", routes=[Route("/p", list_reports)]),
    Mount(LOCAL_PREFIX, routes=[Route("/l", list_reports)]),
    Mount(config.BASE, routes=[Route("/attribute", list_reports)]),
    Mount(ROOT + "/cat", routes=[Route("/c", list_reports)]),
    Mount(f"{ROOT}/fstring/{{key}}", routes=[Route("/f", list_reports)]),
    Mount(DERIVED_PREFIX, routes=[Route("/d", list_reports)]),
    Mount(PACKAGE_PREFIX, routes=[Route("/reexported", list_reports)]),
    Mount(path=LOCAL_PREFIX + "/kw", app=Router(routes=[Route("/k", list_reports)])),
    Mount(ROOT, app=sub_app),
    Mount(OUTER, routes=[
        Mount("/literal", routes=[Route("/x", list_reports)]),
        Mount(INNER, routes=[Route("/y", list_reports)]),
    ]),
    Mount(FIRST, routes=leaves.shared_routes),
    Mount(SECOND, routes=leaves.shared_routes),
    Mount(ORG_PREFIX, routes=[Route("/members", list_reports)]),
    Mount(SLASH_PREFIX, routes=[Route("/s", list_reports)]),
    Mount(EMPTY_PREFIX, routes=[Route("/empty", list_reports)]),
    Mount(LOCAL_PREFIX + "/static", app=StaticFiles(directory="static")),
    Route(LEAF_PATH, list_reports),
    WebSocketRoute(LEAF_PATH + "/socket", list_reports),
    build_a(), build_b(), build_late(), *build_each(), *router.routes, *extra.routes,
])
