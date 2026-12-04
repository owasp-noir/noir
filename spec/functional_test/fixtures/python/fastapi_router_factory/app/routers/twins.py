from fastapi import APIRouter

sub = APIRouter(prefix="/sub")


@sub.get("/item")
def sub_item():
    return {"marker": "H:sub_item"}


def make_users(prefix: str) -> APIRouter:
    router = APIRouter(prefix=prefix)

    @router.get("/list")
    def users_list():
        return {"marker": "H:users_list"}

    return router


def make_orders(prefix: str) -> APIRouter:
    router = APIRouter(prefix=prefix)

    @router.get("/recent")
    def orders_recent():
        return {"marker": "H:orders_recent"}

    router.include_router(sub)
    return router
