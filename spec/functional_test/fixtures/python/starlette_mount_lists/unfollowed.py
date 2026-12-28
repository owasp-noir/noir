# Lists whose content or mount cannot be followed keep the path they were
# declared with. The others are next to them to show where the line is.
from starlette.routing import Mount, Route, Router

from shop import leaf


async def h(request):
    pass


class Users:
    def __init__(self):
        self.routes = [*leaf.users]
        self.mount = Mount("/users", routes=self.routes)


class Items:
    def __init__(self):
        self.routes = [*leaf.items]
        self.mount = Mount("/items", routes=self.routes)


cleared = [*leaf.cleared]
cleared.clear()
removed = [*leaf.removed]
removed.remove(leaf.removed[0])
popped = [*leaf.popped]
popped.pop()

wrapped = [Mount("/wrapped", routes=[*leaf.wrapped])]
wrapped = [Mount("/api", routes=wrapped)]

replaced = Router(routes=[*leaf.replaced])
replaced.routes = []

reused = Mount("/reused", routes=[*leaf.reused])


def build():
    return [Route("/built", h)]


routes = [
    Users().mount,
    Items().mount,
    Mount("/cleared", routes=cleared),
    Mount("/removed", routes=removed),
    Mount("/popped", routes=popped),
    *wrapped,
    Mount("/replaced", app=replaced),
    reused,
    *reused.routes,
    Mount("/conditional", routes=[*(leaf.conditional if h else [])]),
    Mount("/result", routes=build()),
    Mount("/filtered", routes=[r for r in leaf.filtered]),
    Mount("/sliced", routes=leaf.sliced[:1]),
]
