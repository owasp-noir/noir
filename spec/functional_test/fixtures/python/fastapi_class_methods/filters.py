from typing import Annotated
from fastapi import Depends, Header, Query


class Decoy:
    @classmethod
    def read(cls, unrelated: int = 0):
        return unrelated


class Page:
    @classmethod
    def read(owner, size: int = 10):
        return owner()


class Sort:
    @staticmethod
    async def read(order: str = Query("name", alias="order_by")):
        return order


class Identity:
    @classmethod
    def load(cls, key: str = Header(alias="X-Client")):
        return key


PageInput = Annotated[Page, Depends(Page.read)]
SortInput = Annotated[str, Depends(Sort.read)]


def read(fallback: str = ""):
    return fallback
