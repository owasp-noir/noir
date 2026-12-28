import uvicorn
from starlette.applications import Starlette
from starlette.middleware.cors import CORSMiddleware
from starlette.routing import Mount, Route, Router
from starlette.routing import Mount as Under

from registry import CHILDREN

KNOWN = "/known"


async def show(request):
    return None


def make():
    return Starlette(routes=[Mount(KNOWN, routes=[Route("/call-router", show)])])


def make_list():
    return Starlette(routes=[Mount(KNOWN, routes=[Route("/call-routes", show)])])


class Admin:
    def __init__(self):
        self.panel = Starlette(routes=[Mount(KNOWN, routes=[Route("/instance", show)])])


class Site:
    def __init__(self):
        self.pages = Starlette(routes=[Mount(KNOWN, routes=[Route("/method", show)])])


walrus = Router(routes=[Mount(KNOWN, routes=[Route("/walrus", show)])])
tested = Router(routes=[Mount(KNOWN, routes=[Route("/tested", show)])])
sliced = Router(routes=[Mount(KNOWN, routes=[Route("/sliced", show)])])
indexed = Router(routes=[Mount(KNOWN, routes=[Route("/indexed", show)])])
default = Router(routes=[Mount(KNOWN, routes=[Route("/default", show)])])
renamed = Router(routes=[Mount(KNOWN, routes=[Route("/renamed", show)])])
helped = Router(routes=[Mount(KNOWN, routes=[Route("/helped", show)])])
table = {"child": indexed}
wrapped = Router(routes=[Mount(KNOWN, routes=[Route("/wrapped", show)])])
left = Router(routes=[Mount(KNOWN, routes=[Route("/left", show)])])
right = Router(routes=[Mount(KNOWN, routes=[Route("/right", show)])])
left, right = right, left

# `routes` of a mount are those below it, without its own path.
reopened = Mount(KNOWN, routes=[Route("/reopened", show)])
literal = Mount("/literal", routes=[Route("/opened", show)])


async def wrapper(scope, receive, send):
    await wrapped(scope, receive, send)


def make_mixed():
    mixed = Router()
    mixed.add_route(KNOWN + "/mixed", show)
    mixed.add_route("/mixed-literal", show)
    return mixed


def with_default(child=default):
    return Mount("/v", app=child)


def help_mount(child):
    return Mount("/v", app=child)


app = Starlette(routes=[
    Mount("/v", app=make().router),
    Mount("/v", routes=[*make_list().routes]),
    Mount("/v", app=Admin().panel),
    Mount("/v", app=(alias := walrus)),
    Mount("/v", routes=sliced.routes[:]),
    Mount("/v", app=table["child"]),
    Under("/v", app=renamed),
    Mount("/w", app=wrapper),
    Mount("/left", app=left),
    Mount("/right", app=right),
    reopened,
    Mount("/again", routes=reopened.routes),
    Mount("/again", routes=[*literal.routes]),
    Mount("/v", app=make_mixed()),
    with_default(),
    help_mount(helped),
    # Next to the forms above, both stay certain.
    Mount(KNOWN, routes=[Route("/own", show)]),
    Route("/top", show),
])
app.mount("/root", Site().pages)
if (named := tested):
    app.mount("/root", named)
for prefix, child in CHILDREN.items():
    app.mount(prefix, child)
for route in app.routes:
    print(route.path)

# One name for two values, but a single app that is served as it is.
app = CORSMiddleware(app, allow_origins=["*"])


def main():
    uvicorn.run(app, host="127.0.0.1")
