from typing import Literal

from fastapi import FastAPI
from pydantic import BaseModel, Field

app = FastAPI()


class Line(BaseModel):
    book_id: int = Field(alias="bookId")
    copies: int = 1


class Order(BaseModel):
    lines: list[Line]
    codes: tuple[int, ...]
    pair: tuple[int, str]
    roles: frozenset[str]
    mode: Literal["hold", "pickup"]
    notify: bool


@app.post("/catalog/{catalog_id}/orders")
def create(catalog_id: int, order: Order, preview: bool = False):
    return order
