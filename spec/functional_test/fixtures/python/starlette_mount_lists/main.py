from starlette.applications import Starlette
from starlette.routing import Mount, Route, Router

import shop.leaf
import unfollowed
from shop import audit, billing, leaf, ops, pkg
from shop.factories import composed, first, plain, second, table
from shop.leaf import imported_router
from shop.leaf import triple_a as triple_routes


async def h(request):
    pass


named = [*leaf.named_leaf, Route("/named_own", h)]
concat = [Route("/concat_own", h)] + leaf.concat_leaf

grown = [Route("/grown_own", h)]
grown += leaf.grown_leaf
grown += [Route("/grown_literal", h)]
grown.append(Route("/appended", h))
grown.extend(leaf.extended)

alias = leaf.alias_leaf
local_router = Router(routes=[Route("/local_router", h)])
late = Router()
late.routes.append(Route("/late_own", h))
late.routes.extend(leaf.late_leaf)

mount_plain = Mount("/variable1", routes=leaf.variable)
mount_composed = Mount("/variable2", routes=[*leaf.variable])


class Table:
    routes = [Route("/class_own", h), *leaf.class_leaf]


app = Starlette(routes=[
    # The reported case, next to a route written in the Mount.
    Mount("/admin", routes=[*audit.routes, Route("/stats", h)]),
    Mount("/internal", routes=billing.routes + ops.routes),
    Mount("/plain", routes=leaf.plain),
    Mount("/triple", routes=triple_routes + [Route("/triple_own", h)] + leaf.triple_b),
    Mount("/named", routes=named),
    Mount("/concat", routes=concat),
    Mount("/grown", routes=grown),
    first(),
    second(),
    # One list mounted by its name in one place and composed in another.
    plain(),
    composed(),
    mount_plain,
    mount_composed,
    *table(),
    *leaf.both,
    Mount("/both", routes=leaf.both),
    Mount("/class", routes=[*Table.routes]),
    Mount("/outer", routes=[Mount("/inner", routes=[*leaf.deep])]),
    Mount("/twice1", routes=[*leaf.twice]),
    Mount("/twice2", routes=leaf.twice + leaf.twice_b),
    Mount("/router", routes=[*local_router.routes, *imported_router.routes]),
    Mount("/copy", routes=list(leaf.copy_a) + list(leaf.copy_b)),
    Mount("/tuple", routes=(*leaf.tuple_leaf,)),
    Mount("/alias", routes=[*alias]),
    Mount("/dotted", routes=[*shop.leaf.dotted]),
    Mount("/pkg", routes=pkg.routes),
    Mount("/app", app=Router(routes=[*leaf.app_leaf])),
    Mount("/positional", app=Router(leaf.positional_a + leaf.positional_b)),
    Mount("/late", app=late),
    *unfollowed.routes,
])
