from fastapi import FastAPI

app = FastAPI()
books = FastAPI()
events = FastAPI()


@books.get("/titles/{isbn}")
def title(isbn: str):
    return isbn


@events.get("/feed")
def feed():
    return []


for prefix, child in [("/v1", books), ("/v2", books), ("/events", events)]:
    app.mount(prefix, child)
