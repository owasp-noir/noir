from fastapi import APIRouter

router = APIRouter(prefix="/legacy")


@router.get("/ping")
async def legacy_ping():
    return {"marker": "H:legacy_ping"}
