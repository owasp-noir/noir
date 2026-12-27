from typing import Annotated

from fastapi import Depends, FastAPI, Query, Security

import inputs
from inputs import Filter as Search, Page as PageInput, Sorting, Window, choose, interval, nested, preference, query as build, token

app = FastAPI()
KEY = "count"


def make(label):
    def read(value: str = Query(alias=label)):
        return value

    return read


def grouped():
    def read(group: str, term: str):
        return group, term

    return read


@app.get("/factory/local")
def local(data=Depends(make("local"))):
    return data


@app.get("/factory/aliased")
def aliased(data=Depends(build("size"))):
    return data


@app.get("/factory/module")
def module(data=Depends(inputs.query("cursor"))):
    return data


@app.get("/factory/keyword")
def keyword(data=Depends(dependency=build(key="total"))):
    return data


@app.get("/factory/default")
def default(data=Depends(build())):
    return data


@app.get("/factory/constant")
def constant(data=Depends(build(KEY))):
    return data


@app.get("/factory/repeated")
def repeated(first=Depends(build("one")), second=Depends(build("two"))):
    return first, second


@app.get("/factory/interval")
def bounded(bounds: Annotated[tuple, Depends(interval("duration"))]):
    return bounds


@app.get("/factory/annotations")
def annotated(page: PageInput, bounds: Window):
    return page, bounds


@app.get("/factory/header")
def header(auth=Security(token("X-Tenant"))):
    return auth


@app.get("/factory/cookie")
def cookie(data=Depends(preference("lang"))):
    return data


@app.get("/factory/conditional")
def conditional(data=Depends(choose("price"))):
    return data


@app.get("/factory/sort")
def ordered(data=Depends(Sorting(["id", "created"]).dependency("sort"))):
    return data


@app.get("/factory/decorator", dependencies=[Depends(build("visible"))])
def decorator():
    return True


@app.get("/factory/group/{group}")
def group(data=Depends(grouped())):
    return data


@app.get("/factory/all")
def all_groups(data=Depends(grouped())):
    return data


@app.get("/factory/nested")
def chained(data=Depends(nested("main"))):
    return data


@app.get("/factory/owner")
def owner(q=Depends(Search.query("term")), session=Depends(Search.cookie("session"))):
    return q, session
