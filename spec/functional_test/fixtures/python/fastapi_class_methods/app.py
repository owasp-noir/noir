from typing import Annotated
from fastapi import Depends, FastAPI, Security

import filters
from filters import Page as Paging, Identity, PageInput, SortInput

app = FastAPI()


class Cursor:
    @classmethod
    def read(cls, start: int = 0):
        return start


class Search:
    @staticmethod
    def read(term: str):
        return term


class Group:
    @classmethod
    def read(cls, group: str, page: PageInput):
        return group, page


@app.get("/deps/local")
def local(value=Depends(Cursor.read)):
    return value


@app.get("/deps/static")
def static(value: Annotated[str, Depends(Search.read)]):
    return value


@app.get("/deps/import")
def imported(value=Depends(Paging.read)):
    return value


@app.get("/deps/alias")
def aliases(page: PageInput, sort: SortInput):
    return page, sort


@app.get("/deps/security")
def security(value=Security(Identity.load)):
    return value


@app.get("/deps/decorator", dependencies=[Depends(Cursor.read)])
def decorated():
    return 1


@app.get("/deps/module")
def module(value=Depends(filters.read)):
    return value


@app.get("/deps/by-group/{group}")
def grouped(value=Depends(Group.read)):
    return value


@app.get("/deps/all")
def all_groups(value=Depends(Group.read)):
    return value
