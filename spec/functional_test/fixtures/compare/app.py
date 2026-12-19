from fastapi import FastAPI
from pydantic import BaseModel

app = FastAPI()


class Order(BaseModel):
    currency: str
    quantity: int
    note: str = ""


@app.post("/orders/{id}")
def submit(id: int, order: Order):
    return order


@app.get("/ready")
def ready():
    return True


@app.get("/local")
def local():
    return True


@app.get("/items/{id}")
def by_id(id: str):
    return id


@app.get("/items/{sku}")
def by_sku(sku: str):
    return sku
