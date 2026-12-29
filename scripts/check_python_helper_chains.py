"""Compare Flask helper chains with the input returned by each fixed handler."""

import argparse
import itertools
from pathlib import Path
import runpy
import sys
import tempfile

from check_python_method_inputs import check


def generate(directory):
    (directory / "chain_readers.py").write_text("""
def lookup(data, key):
    return data.get(key)

def relay(data, key):
    return lookup(key=key, data=data)
""", encoding="utf-8")
    lines = ["""
from flask import Flask, request
import chain_readers as readers
from chain_readers import relay

app = Flask(__name__)

def outer(data, key):
    return relay(data, key)

def qualified(data, key):
    return readers.relay(data, key)
"""]
    for target, source, keyword in itertools.product(
            ("readers.lookup", "outer", "qualified"),
            ("args", "form", "headers", "cookies"), (False, True)):
        args = f'key="Sample", data=request.{source}' if keyword else f'request.{source}, "Sample"'
        i = len(lines)
        lines.append(f"""
@app.post("/cases/{i}")
def case_{i}():
    return {target}({args})
""")
    (directory / "app.py").write_text("".join(lines), encoding="utf-8")


def runtime_inputs(directory):
    # Only import the generated module and execute these fixed templates.
    previous = sys.modules.pop("chain_readers", None)
    sys.path.insert(0, str(directory))
    try:
        app = runpy.run_path(str(directory / "app.py"))["app"]
    finally:
        sys.path.pop(0)
        sys.modules.pop("chain_readers", None)
        if previous is not None:
            sys.modules["chain_readers"] = previous
    rows = []
    for rule in app.url_map.iter_rules():
        if rule.endpoint == "static":
            continue
        with app.test_request_context(rule.rule, method="POST", query_string={"Sample": "query"},
                                      data={"Sample": "form"},
                                      headers={"Sample": "header", "Cookie": "Sample=cookie"}):
            kind = app.view_functions[rule.endpoint]()
            if kind not in {"query", "form", "header", "cookie"}:
                raise ValueError(f"Unexpected return value for {rule.rule}")
            rows.append({"method": "POST", "url": rule.rule,
                         "params": [{"name": "Sample", "type": kind}]})
    return rows


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("binary", type=Path, nargs="?", default=Path("bin/noir"))
    binary = parser.parse_args().binary.resolve()
    with tempfile.TemporaryDirectory() as tmp:
        directory = Path(tmp) / "helper_chains"
        directory.mkdir()
        generate(directory)
        return 0 if check(binary, directory, runtime_inputs(directory)) else 1


if __name__ == "__main__":
    raise SystemExit(main())
