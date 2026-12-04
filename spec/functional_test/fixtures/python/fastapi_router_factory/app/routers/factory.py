from fastapi import APIRouter


def make_router(prefix: str) -> APIRouter:
    router = APIRouter(prefix=prefix)

    @router.get("/status")
    async def factory_status():
        return {"marker": "H:factory_status", "prefix": prefix}

    return router


def build_orders(base: str = "/orders") -> APIRouter:
    orders = APIRouter(prefix=base, tags=["orders"])

    @orders.get("/{order_id}")
    async def factory_order(order_id: int):
        return {"marker": "H:factory_order", "order_id": order_id}

    return orders


def versioned(version: str) -> APIRouter:
    api = APIRouter(prefix=f"/api/{version}")

    @api.get("/ping")
    async def versioned_ping():
        return {"marker": "H:versioned_ping"}

    return api
