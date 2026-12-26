from fastapi import FastAPI
from catalog import app as books


def build():
    root = FastAPI()

    @root.get("/")
    async def index():
        return {}

    root.mount("/library", books)
    return root


app = build()
