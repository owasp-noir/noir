from typing import Generic, TypeVar
from routes import build as make

T = TypeVar("T")


class Store(Generic[T]):
    def products(self, section):
        return make(self, section)


store = Store[str]()
