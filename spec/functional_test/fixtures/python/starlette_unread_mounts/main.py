from starlette.applications import Starlette
from starlette.routing import Mount, Route, Router
from starlette.staticfiles import StaticFiles

import settings as conf
from conf import AMBIGUOUS
from helpers import attach, wrap
from settings import BRANCH, DYNAMIC, ENVIRON, EXTENDED, GLOBAL, KNOWN, PATCHED, REBOUND, TRIED, Settings, settings


async def show(request):
    return None


conf.PATCHED = "/patched"
PREFIX = "/module-decoy"


def by_argument(PREFIX):
    return Mount(PREFIX, routes=[Route("/argument", show)])


def by_loop():
    for PREFIX in ("/loop-1", "/loop-2"):
        yield Mount(PREFIX, routes=[Route("/loop", show)])


# Both functions mount a list called `items`.
def same_name_a():
    items = [Route("/same-a", show)]
    return Mount(KNOWN + "/a", routes=items)


def same_name_b():
    items = [Route("/same-b", show)]
    return Mount(KNOWN + "/b", routes=items)


routes = [Route("/shadowed", show)]


def by_shadow(routes):
    return Mount(KNOWN + "/shadow", routes=routes)


# Served below a constant prefix and, unpacked, at the root.
twice = [Route("/twice", show)]


# Two mounted routers called `inner`, each with its own children.
def owner_a():
    inner = Router()
    inner.mount(KNOWN, app=Router(routes=[Route("/owner-a", show)]))
    inner.add_route(KNOWN + "/leaf-a", show)
    return Mount("/oa", app=inner)


def owner_b():
    inner = Router()
    inner.mount(KNOWN, app=Router(routes=[Route("/owner-b", show)]))
    return Mount("/ob", app=inner)


# The same name imported from two modules.
def import_a():
    from leaves_a import router
    return Mount(KNOWN + "/one", app=router)


def import_b():
    from leaves_b import router
    return Mount(KNOWN + "/two", app=router)


# A class attribute with one value is that value.
class Table:
    routes = [Mount(KNOWN, routes=[Route("/in-class", show)])]


# Either router can be the mounted one.
if ENVIRON:
    either = Router(routes=[Route("/either-a", show)])
else:
    either = Router(routes=[Route("/either-b", show)])


# Nothing follows the router out of the pair, so its own prefix is partial.
paired, _ = Router(routes=[Mount(KNOWN, routes=[Route("/paired", show)])]), None


# Nothing shows where the caller mounts `target`, or what `wrap` adds.
def install(target):
    target.mount(KNOWN, app=Router(routes=[Route("/target", show)]))


app = Starlette(routes=[
    Route("/", show),
    import_a(), import_b(),
    Mount(KNOWN, app=either),
    Mount("/table", routes=Table.routes),
    *wrap([Mount(KNOWN, routes=[Route("/helper", show)]), Route(KNOWN + "/helper-leaf", show)]),
    Mount(ENVIRON, routes=[Route("/", show), Route("/environ", show)]),
    Mount(PATCHED, routes=[Route("/patched", show)]),
    Mount(REBOUND, routes=[Route("/rebound", show)]),
    Mount(EXTENDED, routes=[Route("/extended", show)]),
    Mount(DYNAMIC, routes=[Route("/dynamic", show)]),
    Mount(f"/fields/{ENVIRON}", routes=[Route("/field", show)]),
    Mount(GLOBAL, routes=[Route("/global", show)]),
    Mount(BRANCH, routes=[Route("/branch", show)]),
    Mount(TRIED, routes=[Route("/tried", show)]),
    Mount(AMBIGUOUS, routes=[Route("/ambiguous", show)]),
    Mount(Settings.ATTRIBUTE, routes=[Route("/class", show)]),
    Mount(settings.ATTRIBUTE, routes=[Route("/instance", show)]),
    Mount(KNOWN, routes=[
        Route("/certain", show),
        Mount(ENVIRON, routes=[Mount("/literal", routes=[Route("/{item}", show)])]),
    ]),
    Mount(KNOWN, routes=twice),
    *twice,
    Mount(ENVIRON, app=StaticFiles(directory="static")),
    Route(ENVIRON, show),
    *[Mount(PREFIX, routes=[Route("/comprehension", show)]) for PREFIX in ("/comp-1", "/comp-2")],
    *map(lambda PREFIX: Mount(PREFIX, routes=[Route("/lambda", show)]), ("/lambda-1",)),
    by_argument("/arg"), *by_loop(), same_name_a(), same_name_b(), by_shadow([]), owner_a(), owner_b(),
])

# `attach` may mount either app in the other. One app alone is served as it is.
attached = Router(routes=[Mount(KNOWN, routes=[Route("/attached", show)])])
attaching = Starlette(routes=[Mount(KNOWN, routes=[Route("/attaching", show)])])
attach(attached, parent=attaching)
attach(app, show)

# A loop can mount anything it goes through.
looped = Router(routes=[Mount(KNOWN, routes=[Route("/looped", show)])])
looped_bare = Router(routes=[Route("/looped-bare", show)])
for item in [looped, looped_bare]:
    app.mount(KNOWN + "/loop", item)
