from fastapi import FastAPI
from service import store

app = FastAPI()
app.include_router(store.products("/books"), prefix="/api")
app.include_router(store.products(section="/toys"), prefix="/v2")
