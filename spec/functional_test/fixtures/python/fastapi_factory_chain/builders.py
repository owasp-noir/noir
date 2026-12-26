from fastapi import APIRouter


def build(path):
    router = APIRouter(prefix=path)

    @router.get("/{item}")
    def detail(item: str):
        return item

    return router
