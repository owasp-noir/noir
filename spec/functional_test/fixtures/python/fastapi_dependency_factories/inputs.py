from typing import Annotated

from fastapi import Cookie, Depends, Header, Query


def query(key="limit"):
    def unused(ghost: int):
        return ghost

    async def read(value: int = Query(alias=key, default=1)):
        return value

    return read


def interval(label):
    def bounds(
        lower: int | None = Query(alias=f"{label}_min", default=None),
        upper: int | None = Query(alias=f"{label}_max", default=None),
    ):
        return lower, upper

    return bounds


def token(label):
    def read(value: Annotated[str, Header(alias=label)]):
        return value

    return read


def preference(key):
    marker = Cookie(alias=key)

    def read(value: str = marker):
        return value

    return read


def choose(key, enabled=False):
    marker = Query(alias=key, default=1) if enabled else Query(alias=key, default=2)

    def read(value: int = marker):
        return value

    return read


class Sorting:
    def __init__(self, allowed):
        self.allowed = allowed

    def dependency(self, key):
        def read(order: str = Query(alias=key)):
            return order in self.allowed

        return read


def nested(key):
    def read(value: int = Query(alias=key), extra=Depends(query("extra"))):
        return value, extra

    return read


Page = Annotated[int, Depends(query("page"))]
Window = Annotated[
    tuple,
    Depends(interval("age")),
]


class Filter:
    @staticmethod
    def query(key):
        def read(value: str = Header(alias=key)):
            return value
        return read

    @classmethod
    def cookie(owner, key):
        def read(value: str = Cookie(alias=key)):
            return value
        return read
