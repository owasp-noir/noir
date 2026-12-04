from fastapi import APIRouter

extra = APIRouter(prefix="/extra")


@extra.get("/x")
def extra_x():
    return {"marker": "H:extra_x"}


def make_mixed(prefix: str) -> APIRouter:
    router = APIRouter(prefix=prefix)

    @router.get("/built")
    def mixed_built():
        return {"marker": "H:mixed_built"}

    # a nested function binds its own `router`, which nothing includes
    def unused_helper() -> APIRouter:
        router = APIRouter(prefix="/never")

        @router.get("/hidden")
        def mixed_hidden():
            return {"marker": "H:mixed_hidden"}

        return router

    router.include_router(extra)
    return router


# a factory nothing calls
def build_unused() -> APIRouter:
    router = APIRouter(prefix="/unused")

    @router.get("/orphan")
    def mixed_orphan():
        return {"marker": "H:mixed_orphan"}

    return router


# the module-level router shares the name with the factories' locals
router = APIRouter(prefix="/mixed")


@router.get("/plain")
def mixed_plain():
    return {"marker": "H:mixed_plain"}
