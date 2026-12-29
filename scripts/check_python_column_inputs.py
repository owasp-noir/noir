"""Compare generated FastAPI query aliases with and without SQLAlchemy model source."""

import argparse
import json
from pathlib import Path
import runpy
import subprocess
import sys
import tempfile

TYPES = {
    "Column": "from sqlalchemy import Column",
    "sa.Column": "import sqlalchemy as sa",
    "Element": "from sqlalchemy.sql import ColumnElement as Element",
    "ColumnElement": "if TYPE_CHECKING:\n    from sqlalchemy.sql import ColumnElement",
    "Field": "if typing.TYPE_CHECKING:\n    from sqlalchemy.sql.elements import ColumnElement as Field",
}
CASES = {
    "direct": ("", "Query(alias=col.name)", "I.state"),
    "assigned": ("key = col.name", "Query(alias=key)", "col=I.state"),
    "omitted": ("key = key or col.name", "Query(alias=key)", "I.state"),
    "none": ("key = key or col.name", "Query(alias=key)", "I.state, None"),
    "empty": ("key = key or col.name", "Query(alias=key)", 'I.state, key=""'),
    "conditional": (
        "key = key or col.name",
        "Query(alias=key) if key else Query(default=None, alias=key)",
        "I.state",
    ),
}

MODEL = """from sqlalchemy import Column, Integer, String
from sqlalchemy.orm import declarative_base

class Item(declarative_base()):
    __tablename__ = "items"
    id = Column(Integer, primary_key=True)
    state = Column(String)
    note = Column("physical", String)
"""


def application(hint, case):
    setup, marker, args = CASES[case]
    return f"""from __future__ import annotations
import typing
from typing import TYPE_CHECKING
from fastapi import FastAPI, Depends, Query
from sample_models import Item as I
{TYPES[hint]}

def make(col: {hint}, key=None):
    {setup or 'pass'}
    marker = {marker}
    def read(value: str = marker): return value
    return read

def named(col: {hint}, key=None):
    key = key or col.name
    def read(value: str = Query(alias=key)): return value
    return read

app = FastAPI()
@app.get("/items")
def items(state=Depends(make({args})), note=Depends(named(I.note, "client"))): pass

@app.get("/renamed")
def renamed(other=Depends(named(I.note))): pass
"""


def fields(doc):
    return sorted(
        (path, param["name"], param["in"])
        for path, verbs in doc["paths"].items()
        for param in verbs["get"].get("parameters", [])
    )


def check(binary, root, hint, case):
    app = root / "api" / "app.py"
    app.write_text(application(hint, case), encoding="utf-8")
    # Execute only the generated example. The analyzer sees the API alone
    # first, then the same API with the model defining its physical name.
    expected = fields(runpy.run_path(str(app))["app"].openapi())
    for folder in (app.parent, root):
        raw = subprocess.check_output([binary, "scan", folder, "--strict", "--no-log", "-f", "oas3"])
        actual = fields(json.loads(raw))
        wanted = expected.copy()
        if folder == app.parent:
            # A mismatched handler name provides no evidence for the alias.
            wanted.remove(("/renamed", "physical", "query"))
        if actual != wanted:
            raise AssertionError((hint, case, folder, wanted, actual))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("binary", type=Path)
    args = parser.parse_args()
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        (root / "api").mkdir()
        (root / "sample_models.py").write_text(MODEL, encoding="utf-8")
        sys.path.insert(0, tmp)
        try:
            for hint in TYPES:
                for case in CASES:
                    check(args.binary.resolve(), root, hint, case)
        finally:
            sys.path.pop(0)
    print(f"Verified {len(TYPES) * len(CASES)} generated applications with both source sets")


if __name__ == "__main__":
    main()
