"""Compare mounted routers and inherited model fields with FastAPI OpenAPI."""

import argparse
from pathlib import Path

from check_python_fastapi_models import compare

SETUP = '''from dataclasses import dataclass
from typing import ClassVar
from fastapi import APIRouter, Cookie, Depends, FastAPI, Header, Query, Security
from pydantic import BaseModel, Field

def global_input(x_global: str = Header()): pass
def branch(lang: str = Query(alias="language")): pass
def inner(session: str = Cookie()): pass
def outer(x_outer: str = Header()): pass
def direct(region: str = Query()): pass
def local(x_local: str = Header()): pass
def nested(q: str = Depends(local), mode: str = "light"): pass
def tenant(org: str): pass

app = FastAPI(dependencies=[Depends(global_input)])
other = FastAPI()
parent = APIRouter(prefix="/group", dependencies=[Depends(branch)])
leaf = APIRouter(prefix="/leaf", dependencies=[Depends(local)])

@leaf.get("/empty")
def empty(): pass

@leaf.get("/query")
def query(page: int = 1): pass

@leaf.get("/header")
def header(x_global: str = Header()): pass

@leaf.get("/cookie")
def cookie(session: str = Cookie()): pass

@leaf.get("/nested", dependencies=[Depends(nested)])
def with_nested(): pass

@leaf.get("/security", dependencies=[Security(local)])
def security(): pass

@leaf.post("/submit")
def submit(value: int): pass

@leaf.get("/multi")
@leaf.patch("/multi")
def multi(x_outer: str = Header()): pass

def programmatic(limit: int): pass
leaf.add_api_route("/direct", programmatic, methods=["GET"], dependencies=[Depends(nested)])

parent.include_router(router=leaf, dependencies=[Depends(inner)])
app.include_router(parent, prefix="/a", dependencies=[Security(outer)])
app.include_router(parent, prefix="/b/{org}", dependencies=[Depends(tenant)])
other.include_router(leaf, prefix="/c", dependencies=[Depends(direct)])

class Left(BaseModel):
    key: str = Field(alias="left")
    one: int

class Right(BaseModel):
    key: str = Field(validation_alias="right")
    two: int

class Hide(Left):
    key: ClassVar[int] = 0

class Plain(Left):
    pass

class Changed(Left):
    key: str = Field(alias="changed")

@dataclass
class Record:
    key: str
    owner: str
'''

# Include a diamond where the left branch inherits the original alias.
BASES = ("Left, Right", "Right, Left", "Hide, Right", "Record", "Plain, Changed")


def generate(path):
    code = [SETUP]
    for i, bases in enumerate(BASES):
        for j, field in enumerate((
            "pass",
            'key: str = Field(alias="new")',
            "key: ClassVar[int] = 0",
            "key: str",
        )):
            name = f"Child{i}{j}"
            if bases == "Record":
                code.append("@dataclass(kw_only=True)")
            if bases == "Hide, Right":
                field = field.replace("key:", "two:")
            parent = f"Child{i}1" if j == 3 else bases
            code.append(f"class {name}({parent}):\n    {field}\n")
            code.append(f'@other.post("/model{i}{j}")\ndef body{i}{j}(item: {name}): pass\n')
    path.write_text("\n".join(code), encoding="utf-8")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("binary", type=Path)
    compare(parser.parse_args().binary, generate, ("app", "other"))
