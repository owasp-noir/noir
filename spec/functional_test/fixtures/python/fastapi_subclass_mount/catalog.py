from fastapi import FastAPI
from routes import router


class Catalog(FastAPI):
    pass


app = Catalog()
app.include_router(router)
