from os import getenv as lookup
from config import get_settings as config
from fastapi import APIRouter, FastAPI

app = FastAPI()
router = APIRouter()


@router.get("/items")
def items():
    return []


original = router
if nested:
    outer = APIRouter()
    outer.include_router(router, prefix="/v1")
    router = outer

app.include_router(router, prefix="/api")
app.include_router(original, prefix="/old")
app.include_router(original, prefix=config().api_prefix)
app.include_router(original, prefix=lookup("EXAMPLE_PREFIX", "/public"))
if False:
    router = unrelated
