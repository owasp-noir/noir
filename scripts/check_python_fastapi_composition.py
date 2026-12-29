"""Compare dependency inputs and nested JSON shapes on 50 generated FastAPI routes."""

import argparse
import json
from pathlib import Path
import runpy
import subprocess
import tempfile

SETUP = '''from typing import Annotated, Optional, Sequence, Union
from fastapi import APIRouter, Cookie, Depends, FastAPI, Header, Security
from pydantic import BaseModel, Field

app = FastAPI()

def trace(x_trace: str = Header()): pass
def session(sid: str = Cookie()): pass
def page(limit: int = 5): pass

check = Depends(trace)
headers = [check]
cookies = (Depends(session),)
paging = [Depends(page)]
combined = [*headers]
combined.extend(cookies)
both = [*headers]
both.append(Depends(page))
security = Security(session)
'''

DEPENDENCIES = (
    "headers", "cookies", "paging", "combined", "both",
    "[*headers]", "[*headers, Depends(page)]", "[Depends(page), *cookies]",
    "headers + paging", "paging + [Depends(session)]",
    "[Depends(trace)] + paging", "(Depends(trace), Depends(session))",
    "(*cookies, Depends(page))", "[security, *both]", "[*combined, *headers]",
    "(headers + paging)", "headers + [*cookies] + paging",
    "[check, Depends(trace)]", "[]", "[Depends(page)]",
)

FACTORY = '''
def build(prefix):
    router = APIRouter(prefix=prefix, dependencies=[Depends(trace)])

    @router.get("/root")
    def root(): pass

    @router.get("/query")
    def query(offset: int): pass

    @router.get("/dedup")
    def dedup(x_trace: str = Header()): pass

    @router.get("/local", dependencies=[Depends(session)])
    def local(): pass

    @router.post("/create")
    def create(value: int): pass

    def handle(): pass
    router.add_api_route("/direct", handle, methods=["GET"])
    return router

app.include_router(build("/a"), dependencies=paging)
app.include_router(build(prefix="/b"), dependencies=[Security(session)])

class Child(BaseModel):
    code: int
    label: str = Field(alias="title")

class Group(BaseModel):
    member: "Child"
    size: int
'''

ANNOTATIONS = (
    '"Child"', "'Child'", 'list["Child"]', '"list[Child]"',
    'Optional["Child"]', '"Child | None"', 'Union["Child", None]',
    'Annotated["Child", Field(description="nested")]',
    'Sequence["Child"]', 'tuple["Child", ...]', 'set["Child"]',
    'list[list["Child"]]', 'list["Child | None"]',
    '"Group"', 'list["Group"]', 'Group', 'list[Child]', 'Child',
)


def generate(path):
    code = [SETUP]
    for i, expression in enumerate(DEPENDENCIES):
        code.append(f'@app.get("/deps{i}", dependencies={expression})\ndef dep{i}(): pass\n')
    code.append(FACTORY)
    for i, annotation in enumerate(ANNOTATIONS):
        code.append(f'class Body{i}(BaseModel):\n    payload: {annotation}\n')
        code.append(f'@app.post("/body{i}")\ndef save{i}(value: Body{i}): pass\n')
    path.write_text("\n".join(code), encoding="utf-8")


def shape(doc, schema, path=()):
    """Compare structure and scalar types, ignoring nullability and constraints."""
    if "$ref" in schema:
        schema = doc["components"]["schemas"][schema["$ref"].split("/")[-1]]
    if "anyOf" in schema:
        inner, = [entry for entry in schema["anyOf"] if entry.get("type") != "null"]
        yield from shape(doc, inner, path)
        return
    if path:
        yield path, schema.get("type")
    for key, field in schema.get("properties", {}).items():
        yield from shape(doc, field, (*path, key))
    if "items" in schema:
        yield from shape(doc, schema["items"], (*path, "[]"))


def inputs(doc):
    routes, params, bodies = set(), set(), set()
    for url, verbs in doc["paths"].items():
        for verb, operation in verbs.items():
            routes.add((verb, url))
            for param in operation.get("parameters", []):
                if param["in"] == "body":
                    bodies.update((verb, url, *item) for item in shape(doc, param["schema"]))
                elif doc.get("swagger") == "2.0" and param["name"] == "Cookie":
                    # Swagger 2 uses one header for all cookie parameters.
                    for part in param["description"].removeprefix("Cookies: ").split("; "):
                        params.add((verb, url, "cookie", part.split("=")[0]))
                else:
                    params.add((verb, url, param["in"], param["name"]))
            if "requestBody" in operation:
                schema = operation["requestBody"]["content"]["application/json"]["schema"]
                bodies.update((verb, url, *item) for item in shape(doc, schema))
    return {"routes": routes, "parameters": params, "body nodes": bodies}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("binary", type=Path)
    args = parser.parse_args()
    with tempfile.TemporaryDirectory() as directory:
        path = Path(directory) / "app.py"
        generate(path)
        # Only the generated module executes. No server is needed.
        expected = inputs(runpy.run_path(str(path))["app"].openapi())
        assert len(expected["routes"]) == 50
        failed = False
        for fmt in ("oas3", "oas2"):
            command = [args.binary.resolve(), "scan", directory, "--strict", "--no-log", "-f", fmt]
            actual = inputs(json.loads(subprocess.check_output(command)))
            for label, want in expected.items():
                got = actual[label]
                print(fmt, label, "TP", len(want & got), "FP", len(got - want), "FN", len(want - got))
                if got != want:
                    failed = True
                    print("extra", sorted(got - want), "missing", sorted(want - got))
        if failed:
            raise SystemExit(1)


if __name__ == "__main__":
    main()
