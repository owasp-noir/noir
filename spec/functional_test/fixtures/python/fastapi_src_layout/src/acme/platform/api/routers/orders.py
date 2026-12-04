from fastapi import APIRouter

router = APIRouter()


@router.get("/{order_id}")
def deep_order(order_id: str):
    return {"order_id": order_id}
