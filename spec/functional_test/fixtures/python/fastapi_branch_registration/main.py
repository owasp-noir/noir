from fastapi import APIRouter, FastAPI

app = FastAPI()
root = APIRouter(prefix="/library")
books = APIRouter()
root.include_router(books)


@books.get("/titles")
def titles():
    return []


if False:
    app.include_router(root, prefix="/disabled")
elif enabled:
    app.include_router(root, prefix="/preview")
    app.include_router(root, prefix="/stable")
else:
    app.include_router(root, prefix="/basic")
app.include_router(root, prefix="/stable")

if True:
    app.include_router(root, prefix="/live")
else:
    app.include_router(root, prefix="/never")


sub = FastAPI()


@sub.get("/info")
def info():
    return {}


if show_info:
    app.mount("/optional", sub)

router = APIRouter() if nested else app.router


@router.get("/news")
def news():
    return []


if nested:
    app.include_router(router, prefix="/api")

if False:
    app.add_api_route("/dead", news)
