"""Check FastAPI logging dependencies in the JSON inventory and both OpenAPI exports."""

import argparse
import json
import logging
from pathlib import Path
import runpy
import subprocess
import tempfile
from textwrap import indent

from starlette.requests import Request

MAPPINGS = {"query_params": "query", "headers": "header", "cookies": "cookie"}
OBSERVERS = {
    "module": "logging.info({read})",
    "alias": "note({read})",
    "logger": "out.warning({read})",
    "local": "value = {read}\nout.info(value)",
    "factory": "out.info({read})",
    "level": "out.log(logging.INFO, {read})",
}
CONTROLS = {
    "guard": "value = {read}\nout.info(value)\nif value:\n    raise ValueError(value)",
    "forward": "value = {read}\nout.info(value)\nforward(value)",
    "returns": "value = {read}\nout.info(value)\nreturn value",
    "state": "value = {read}\nout.info(value)\nreq.state.value = value",
    "shared": "out.info({read})",
    "security": "out.info({read})",
}


def generate(root):
    code = ["""import logging
from logging import info as note
from fastapi import Depends, FastAPI, Request, Security

app = FastAPI()
out = logging.getLogger(__name__)
sent = []

def forward(value):
    sent.append(value)
"""]
    for attr in MAPPINGS:
        read = f'req.{attr}.get("sample")'
        for case, body in (OBSERVERS | CONTROLS).items():
            name = f"{case}_{attr}"
            dep = f"observe_{name}"
            definition = f"def {dep}(req: Request):\n" + indent(body.format(read=read), "    ")
            if case == "factory":
                definition = f"def {dep}():\n" + indent(definition, "    ") + f"\n    return {dep}"
                dep += "()"
            marker = "Security" if case == "security" else "Depends"
            code.append(f'\n{definition}\n\n@app.get("/{name}", dependencies=[{marker}({dep})])')
            result = read if case == "shared" else "None"
            code.append(f"def {name}(req: Request):\n    return {result}\n")
    (root / "app.py").write_text("\n".join(code), encoding="utf-8")


def reference(root):
    # Only execute our generated module, without starting a server.
    module = runpy.run_path(str(root / "app.py"))
    routes = {r.path: r for r in module["app"].routes if r.endpoint.__module__ == "<run_path>"}
    logged = []

    class Recorder(logging.Handler):
        def emit(self, record):
            logged.append(record.getMessage())

    logger = logging.getLogger()
    level = logger.level
    recorder = Recorder()
    logger.addHandler(recorder)
    logger.setLevel(logging.INFO)
    expected = {}
    try:
        for attr, kind in MAPPINGS.items():
            for case in OBSERVERS | CONTROLS:
                path = f"/{case}_{attr}"
                route = routes[path]
                request = Request({"type": "http", "method": "GET", "path": path,
                                   "query_string": b"sample=query",
                                   "headers": [(b"sample", b"header"), (b"cookie", b"sample=cookie")]})
                logged.clear()
                module["sent"].clear()
                dependency, = route.dependant.dependencies
                try:
                    result = dependency.call(request)
                except ValueError as exc:
                    if case != "guard" or str(exc) != kind:
                        raise
                else:
                    if case == "guard":
                        raise ValueError(f"Missing validation on {path}")
                    if case == "returns" and result != kind:
                        raise ValueError(f"Wrong dependency result on {path}")
                    if case == "state" and request.state.value != kind:
                        raise ValueError(f"Missing state write on {path}")
                    if case == "forward" and module["sent"] != [kind]:
                        raise ValueError(f"Missing forwarded value on {path}")
                    if case == "shared" and route.endpoint(request) != kind:
                        raise ValueError(f"Missing handler read on {path}")
                if logged != [kind]:
                    raise ValueError(f"Unexpected log on {path}: {logged}")
                # Keep Security dependencies even when their body only logs.
                expected[path] = (kind, case in OBSERVERS)
    finally:
        logger.removeHandler(recorder)
        logger.setLevel(level)
    return expected


def check(binary, root, expected):
    errors = []
    for fmt in ("json", "oas2", "oas3"):
        report = json.loads(subprocess.check_output([binary, "scan", root, "--strict", "--no-log", "-f", fmt]))
        if report.get("errors"):
            raise ValueError(report["errors"])
        if fmt == "json":
            rows = {e["url"]: e["params"] for e in report["endpoints"] if e["method"] == "GET"}
        else:
            rows = {path: obj["get"].get("parameters", []) for path, obj in report["paths"].items()}
        if rows.keys() != expected.keys():
            raise ValueError(f"Unexpected routes in {fmt}")
        for path, (kind, observer) in expected.items():
            if fmt == "json":
                found = [(p["name"], p["param_type"], any(t["name"] == "logging-only" for t in p["tags"]))
                         for p in rows[path]]
                want = [("sample", kind, observer)]
            else:
                found = [(p["name"], p["in"]) for p in rows[path]]
                slot = ("Cookie", "header") if fmt == "oas2" and kind == "cookie" else ("sample", kind)
                want = [] if observer else [slot]
            if found != want:
                errors.append((fmt, path, found, want))
        print(fmt, len(rows), "routes,", sum(err[0] == fmt for err in errors), "differences")
    if errors:
        raise ValueError(errors[:5])


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("binary", type=Path, nargs="?", default=Path("bin/noir"))
    args = parser.parse_args()
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        generate(root)
        check(args.binary.resolve(), root, reference(root))
