from fastapi import APIRouter, FastAPI

api = FastAPI()
admin = APIRouter()


async def hx():
    return {}


for q in ["/q1", "/q2"]:
    api.add_api_route(q, hx); admin.add_api_route(q + "/z", hx)

api.include_router(admin, prefix="/admin")
