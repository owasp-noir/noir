from fastapi import FastAPI

from .routers import factory, legacy, mixed, twins
from .routers.factory import make_router

app = FastAPI()

# positional argument
app.include_router(make_router("/v2"))

# keyword argument, plus a prefix of its own at the include
app.include_router(make_router(prefix="/v3"), prefix="/edge")

# call through the module, parameter left at its default
app.include_router(factory.build_orders())

# the same factory under a second prefix
app.include_router(factory.build_orders(base="/shop"))

# f-string prefix built from the argument
app.include_router(factory.versioned("v9"))

# a router bound to a name first
named = make_router("/named")
app.include_router(named)

# a plain router keeps its own prefix
app.include_router(legacy.router)

# two factories in one file whose routers are both named `router`
app.include_router(twins.make_users("/users"))
app.include_router(twins.make_orders("/orders"))

# a module-level `router` next to factories that bind the name locally
app.include_router(mixed.router)
app.include_router(mixed.make_mixed("/made"))
