from fastapi import APIRouter


def build(db, section):
    router = APIRouter(prefix=section)

    @router.get("/{item}")
    def view(item: str):
        return item

    return router
