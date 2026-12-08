from fastapi import FastAPI, WebSocket

from shop.catalog import CATALOG_ROUTES
from shop.views import export_csv, export_pdf
from shop.routers import reports
from shop.routers.reports import router as imported_reports

api = FastAPI()


async def list_orders():
    return []


async def cancel_order():
    return {}


async def search_orders(term: str):
    return term


async def order_stats():
    return {}


async def refund():
    return {}


async def archive():
    return {}


async def tags():
    return []


async def labels():
    return []


async def setup_page():
    return {}


async def internal_page():
    return {}


async def first_a():
    return {}


async def first_b():
    return {}


async def second_a():
    return {}


async def feed(socket: WebSocket):
    await socket.accept()


async def skipped():
    return {}


async def kept():
    return {}


async def grown_one():
    return {}


async def grown_two():
    return {}


async def bulk():
    return {}


async def replace():
    return {}


async def page():
    return {}


async def versioned():
    return {}


async def local_one():
    return {}


async def leaf_page():
    return {}


async def once_first(a: str):
    return a


async def once_second(b: str):
    return b


async def early(c: str):
    return c


# A named module-level table of (path, handler, methods), positional call.
ORDER_ROUTES = [
    ("/orders/list", list_orders, ["GET"]),
    ("/orders/cancel", cancel_order, ["POST"]),
    ("/orders/search", search_orders, ["GET"]),
]
for path, endpoint, methods in ORDER_ROUTES:
    api.add_api_route(path, endpoint, methods=methods)

# A table imported from another module.
for route_path, route_handler, route_methods in CATALOG_ROUTES:
    api.add_api_route(route_path, route_handler, methods=route_methods)

# An inline table in the loop header.
for p, h, m in [("/inline/stats", order_stats, ["GET"]), ("/inline/refund", refund, ["PUT"])]:
    api.add_api_route(p, h, methods=m)

# A dict's items, no methods (GET).
PAGES = {"/pages/tags": tags, "/pages/labels": labels}
for page_path, page_handler in PAGES.items():
    api.add_api_route(page_path, page_handler)

# Keyword arguments.
KEYWORD_ROUTES = [("/kw/archive", archive, ["GET"]), ("/kw/export", export_csv, ["PATCH"])]
for kp, kh, km in KEYWORD_ROUTES:
    api.add_api_route(path=kp, endpoint=kh, methods=km)

# A loop in a function that receives the app.
SETUP_ROUTES = [("/setup/page", setup_page, ["GET"]), ("/setup/internal", internal_page, ["POST"])]


def install(application: FastAPI):
    for sp, sh, sm in SETUP_ROUTES:
        application.add_api_route(sp, sh, methods=sm)


install(api)

# A plain list of paths.
for listing in ["/plain/one", "/plain/two"]:
    api.add_api_route(listing, export_pdf, methods=["GET"])

# A path built from the loop target.
SUFFIXES = [("/a", first_a), ("/b", first_b)]
for suffix, suffix_handler in SUFFIXES:
    api.add_api_route("/joined" + suffix, suffix_handler, methods=["DELETE"])

# Two loops that reuse their target names over different tables.
FIRST = [("/reuse/first", first_a, ["GET"])]
SECOND = [("/reuse/second", second_a, ["POST"])]
for rp, rh, rm in FIRST:
    api.add_api_route(rp, rh, methods=rm)
for rp, rh, rm in SECOND:
    api.add_api_route(rp, rh, methods=rm)

# A websocket table.
SOCKETS = [("/sockets/feed", feed)]
for socket_path, socket_handler in SOCKETS:
    api.add_api_websocket_route(socket_path, socket_handler)

# A loop that can skip the call: not read.
MAYBE = [("/maybe/skipped", skipped, ["GET"]), ("/maybe/kept", kept, ["GET"])]
for mp, mh, mm in MAYBE:
    if mp.endswith("skipped"):
        continue
    api.add_api_route(mp, mh, methods=mm)

# A table mutated after its literal: not read.
GROWN = [("/grown/one", grown_one, ["GET"])]
GROWN.append(("/grown/two", grown_two, ["GET"]))
for gp, gh, gm in GROWN:
    api.add_api_route(gp, gh, methods=gm)

# Several methods, and a set of methods.
VERBS = [("/verbs/bulk", bulk, ["GET", "POST"]), ("/verbs/replace", replace, {"PUT"})]
for vp, vh, vm in VERBS:
    api.add_api_route(vp, vh, methods=vm)

# An f-string path over a list of names.
for slug in ["intro", "faq"]:
    api.add_api_route(f"/docs/{slug}", page, methods=["GET"])

# Nested loops: one route per pair.
for version in ["v1", "v2"]:
    for tail, tail_handler in [("/status", versioned)]:
        api.add_api_route(f"/{version}" + tail, tail_handler, methods=["GET"])

# An outer loop whose table is not read: its target shadows a module
# constant, so neither loop is expanded and no prefix is guessed.
region = "/const"
for region in load_regions():
    for leaf in ["/one", "/two"]:
        api.add_api_route(region + leaf, leaf_page)

# A loop that ends after its first call: only the first row is registered.
ONCE = [("/once/first", once_first, ["GET"]), ("/once/second", once_second, ["POST"])]
for op, oh, om in ONCE:
    api.add_api_route(op, oh, methods=om)
    break


def register_early(application: FastAPI):
    for early_path in ["/early/first", "/early/second"]:
        application.add_api_route(early_path, early, methods=["GET"])
        return


register_early(api)


def register_local(application: FastAPI):
    local_routes = [("/local/one", local_one, ["GET"])]
    for lp, lh, lm in local_routes:
        application.add_api_route(lp, lh, methods=lm)


register_local(api)

for mounted_router, prefix in ((reports.router, "/reports"), (imported_reports, "/archived-reports")):
    api.include_router(router=mounted_router, prefix=prefix)
