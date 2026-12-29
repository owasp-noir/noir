"""Compare request mapping reads to fixed FastAPI and Starlette handlers."""

import argparse
import asyncio
from itertools import product
from pathlib import Path
import runpy
import tempfile

from starlette.requests import Request

from check_python_method_inputs import check


CASES = {
    "saved": """data = req.{attr}
value = data.get("sample")
data = {{}}
return value""",
    "later": """data = {{"internal": None}}
data.get("internal")
data = req.{attr}
return data.get("sample")""",
    "constant": """return req.{attr}.get(FIELD)""",
    "copy": """data = dict(req.{attr})
data["internal"] = None
data.get("internal")
return data.get("sample")""",
    "chain": """proxy = req
data = proxy.{attr}
other = data
return other.get("sample")""",
    "computed": """part = "sam"
key = part + "ple"
return req.{attr}[key]""",
}


def generate(directory, framework):
    fastapi = framework == "fastapi"
    code = ["""from fastapi import FastAPI, Request
app = FastAPI()
""" if fastapi else """from starlette.applications import Starlette
from starlette.requests import Request
from starlette.routing import Route
routes = []
""", 'FIELD = "sample"\n']
    for attr, case in product(("query_params", "headers", "cookies"), CASES):
        name = f"{case}_{attr}"
        if fastapi:
            code.append(f'\n@app.get("/{name}")\n')
        code.append(f"async def {name}(req: Request):\n")
        code.extend(f"    {line}\n" for line in CASES[case].format(attr=attr).splitlines())
        if not fastapi:
            code.append(f'routes.append(Route("/{name}", {name}))\n')
    if not fastapi:
        code.append("app = Starlette(routes=routes)\n")
    (directory / "app.py").write_text("".join(code), encoding="utf-8")


async def runtime_inputs(directory):
    # Execute only the generated handlers. A distinct value in each
    # location tells us which mapping supplied the result.
    app = runpy.run_path(str(directory / "app.py"))["app"]
    rows = []
    for route in app.routes:
        if route.endpoint.__module__ != "<run_path>":
            continue
        request = Request({"type": "http", "method": "GET", "path": route.path,
                           "query_string": b"sample=query",
                           "headers": [(b"sample", b"header"), (b"cookie", b"sample=cookie")]})
        kind = await route.endpoint(request)
        if kind not in {"query", "cookie", "header"}:
            raise ValueError(f"Unexpected input for {route.path}")
        rows.append({"method": "GET", "url": route.path, "params": [{"name": "sample", "type": kind}]})
    if len(rows) != 3 * len(CASES):
        raise ValueError("Incomplete runtime reference")
    return rows


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("binary", type=Path, nargs="?", default=Path("bin/noir"))
    binary = parser.parse_args().binary.resolve()
    passed = True
    with tempfile.TemporaryDirectory() as tmp:
        for name in ("fastapi", "starlette"):
            directory = Path(tmp) / name
            directory.mkdir()
            generate(directory, name)
            passed &= check(binary, directory, asyncio.run(runtime_inputs(directory)))
    return 0 if passed else 1


if __name__ == "__main__":
    raise SystemExit(main())
