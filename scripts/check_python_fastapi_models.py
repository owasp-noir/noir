"""Compare model and dependency inputs against FastAPI on 50 generated routes."""

import argparse
import json
from pathlib import Path
import runpy
import subprocess
import tempfile

SETUP = '''import dataclasses as dc
import typing
from dataclasses import dataclass, field
from typing import Annotated, ClassVar as Static
from fastapi import APIRouter, Cookie, Depends, FastAPI, Header, Query
from pydantic import BaseModel, Field
from pydantic.dataclasses import dataclass as validated

app = FastAPI()

class Headers(BaseModel):
    if_modified_since: str
    x_tag: list[str] = []
    host: str

class Special(BaseModel):
    x_token: str = Header(convert_underscores=False)
    x_trace: str = Header(convert_underscores=True)

class Aliased(BaseModel):
    old_name: str = Field(alias="X_Explicit")
    x_other: str

class Parent(BaseModel):
    key: str = Field(alias="old")
    keep: str

@dataclass
class Base:
    name: str

class Check:
    def __init__(self, configuration: str):
        self.configuration = configuration

    def __call__(instance, q: str = ""):
        return q

class AsyncCheck:
    async def __call__(self, x_code: str = Header()):
        return x_code

checker = Check("fixed")

class Nested:
    def __call__(self, page: int = 1, value=Depends(checker)):
        return page

class Configured:
    def __call__(self, region: str = Cookie(alias="area")):
        return region

async_check = AsyncCheck()
nested = Nested()
configured = Configured()

def tenant(x_tenant: str = Header()): pass
def locale(lang: str = Query(alias="locale")): pass

shared = FastAPI(dependencies=[Depends(tenant), Depends(locale)])
router = APIRouter(dependencies=[Depends(tenant)])
'''
PARAMETERS = [
    "h: Headers = Header()",
    "h: Headers = Header(convert_underscores=False)",
    "h: Annotated[Headers, Header()]",
    "h: Annotated[Headers, Header(convert_underscores=False)]",
    "h: Special = Header()",
    "h: Special = Header(convert_underscores=False)",
    "h: Aliased = Header()",
    "h: Aliased = Header(convert_underscores=False)",
    "h: Headers = Query()",
    "h: Headers = Cookie()",
]
OVERRIDES = [
    'key: str = Field(alias="new")',
    'key: str',
    'key: str = Field(validation_alias="incoming")',
    'key: Annotated[str, Field(alias="nested")]',
    'key: Annotated[str, Field(validation_alias="incoming")]',
    'key: str = Field(serialization_alias="outgoing")',
    'key: str = Field(..., description="alias=ignored")',
    'version: typing.ClassVar[int] = 1',
    'version: Static[int] = 1',
    'version: str = "alias=ignored"',
]
DATACLASSES = [
    ("dataclass", "", "price: float"),
    ("dc.dataclass", "", "tags: list[str] = field(default_factory=list)"),
    ("validated", "", "title: str"),
    ("dataclass(frozen=True)", "", "total: int"),
    ("dc.dataclass(kw_only=True)", "", "kind: str"),
    ("dataclass", "(Base)", "limit: int"),
    ("dataclass", "(Base)", "version: typing.ClassVar[int] = 1"),
    ("dataclass", "(Base)", "version: Static[int] = 1"),
    ("validated", "", 'text: str = Field(alias="message")'),
    ("dataclass", "", "marker: dc.KW_ONLY\n    option: bool = False"),
]


def generate(path):
    code = [SETUP]

    def route(name, signature, app="app", method="get", options=""):
        code.append(f'@{app}.{method}("/{name}"{options})\ndef {name}({signature}): pass\n')

    for i, signature in enumerate(PARAMETERS):
        route(f"params{i}", signature)
    for i, override in enumerate(OVERRIDES):
        code.append(f"class Child{i}(Parent):\n    {override}\n")
        route(f"body{i}", f"data: Child{i}", method="post")
    for i, (decorator, base, field) in enumerate(DATACLASSES):
        code.append(f"@{decorator}\nclass Record{i}{base}:\n    {field}\n")
        route(f"record{i}", f"data: Record{i}", method="post")
    for name in ("checker", "async_check", "nested", "configured"):
        route(name + "_value", f"value=Depends({name})")
        route(name + "_side", "", options=f", dependencies=[Depends({name})]")
    route("annotated", "value: Annotated[str, Depends(checker)]")
    route("both", "a=Depends(checker), b=Depends(async_check)")
    for app in ("shared", "router", "app"):
        route(app + "_blank", "", app)
        route(app + "_query", "page: int", app)
        route(app + "_duplicate", "x_tenant: str = Header()", app)
    code.append('def direct(q: str): pass\nshared.add_api_route("/direct", direct, methods=["GET"])')
    code.append("app.include_router(router)")
    path.write_text("\n".join(code), encoding="utf-8")


def inputs(doc):
    routes = set()
    fields = set()
    for path, methods in doc["paths"].items():
        for verb, operation in methods.items():
            route = (verb.upper(), path)
            routes.add(route)
            for param in operation.get("parameters", []):
                fields.add((*route, param["in"], param["name"]))
            if "requestBody" in operation:
                schema = operation["requestBody"]["content"]["application/json"]["schema"]
                if "$ref" in schema:
                    schema = doc["components"]["schemas"][schema["$ref"].split("/")[-1]]
                for name in schema["properties"]:
                    fields.add((*route, "json", name))
    return routes, fields


def compare(binary, build_app, apps):
    with tempfile.TemporaryDirectory() as tmp:
        path = Path(tmp) / "app.py"
        build_app(path)
        # Only the generated application runs. No server or requests are needed.
        module = runpy.run_path(str(path))
        first, second = [inputs(module[app].openapi()) for app in apps]
        expected = [a | b for a, b in zip(first, second)]
        assert len(expected[0]) == 50
        raw = subprocess.check_output([binary.resolve(), "scan", tmp, "--strict", "--no-log", "-f", "json"])
        report = json.loads(raw)
        if report.get("errors"):
            raise SystemExit(report["errors"])
        endpoints = report["endpoints"]
        actual = [
            {(e["method"], e["url"]) for e in endpoints},
            {(e["method"], e["url"], p["param_type"], p["name"]) for e in endpoints for p in e["params"]},
        ]
        for label, want, got in zip(("routes", "fields"), expected, actual):
            print(label, "TP", len(got & want), "FP", len(got - want), "FN", len(want - got))
            if got != want:
                print("extra", sorted(got - want), "missing", sorted(want - got))
        if expected != actual:
            raise SystemExit(1)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("binary", type=Path)
    args = parser.parse_args()
    compare(args.binary, generate, ("app", "shared"))


if __name__ == "__main__":
    main()
