from typing import Annotated
from fastapi import FastAPI, Depends, Query, Cookie
from app.service import CommonParameters, MultiLine
from app import star
from app.deps import Trace

app = FastAPI()
app.include_router(star.router)


def local_dep(token: str = Query(...)):
    return token


LocalDep = Annotated[str, Depends(local_dep)]
Limit = Annotated[int, Query(alias="maxItems")]


@app.get("/aliased")
def aliased(common: CommonParameters):
    return common


@app.get("/multiline")
def multiline(common: MultiLine):
    return common


@app.get("/local")
def local(tok: LocalDep, limit: Limit = 10):
    return tok


Kind = Query(
    default=None,
    alias="mediaKind",
    description="Choose a Header or Body display mode.",
)
Shadowed = Query(None, alias="wrong")
Shadowed = "local"


@app.get("/defaults")
def defaults(kind: list[str] = Kind, token: str = Trace, label: str = Shadowed):
    return kind


COOKIE = "session_token"
TRACE_HEADER = "Wrong-Module"
AMBIGUOUS = "ignored"
AMBIGUOUS = "second"


@app.get("/cookie")
def cookie(
    token: Annotated[str | None, Cookie(alias=COOKIE)] = None,
    label: str = Query(alias=AMBIGUOUS),
    note: str = Query(description="alias=COOKIE"),
):
    return token
