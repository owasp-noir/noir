from fastapi import APIRouter, FastAPI
from starlette.routing import Mount, Route


async def detail(request):
    return None


router = APIRouter(routes=[
    Mount("/books", routes=[Route("/{item}", detail)])
])
parent = APIRouter()
parent.include_router(router, prefix="/library")
app = FastAPI()
app.include_router(parent, prefix="/org/{org}")
app.include_router(router, prefix="/public")

# An unrelated registry with the same method does not mount HTTP routes.
class Registry:
    def include_router(self, router, prefix):
        pass


other = Registry()
other.include_router(router, prefix="/ignored")
