"""Check Flask key expressions against request reads from fixed local examples."""

import argparse
import itertools
import runpy
import sys
import tempfile
from pathlib import Path

import yaml

from evaluate_python_inputs import ROOT
from check_python_method_inputs import check


def generate(directory):
    (directory / "keydefs.py").write_text('''PREFIX = "item_"
NAME = "name"

def named(part):
    return PREFIX + part

def fixed():
    return "fixed"
''', encoding="utf-8")
    keys = (
        'k.NAME', 'k.PREFIX + "id"', 'f"{k.PREFIX}id"', 'BASE + NAME',
        'named("count")', 'k.named(NAME)', 'k.named(part="size")', 'k.fixed()',
    )
    forms = ("return data[{key}]", "return data.get({key})", "key = {key}\n    return data[key]")
    lines = ['''from flask import Flask, request
import keydefs as k
from keydefs import NAME, named
BASE = "local_"
app = Flask(__name__)
''']
    for i, (key, form, mapping) in enumerate(itertools.product(keys, forms, ("args", "cookies", "headers", "form"))):
        lines.append(f'''
@app.post("/generated/{i}")
def case_{i}():
    data = request.{mapping}
    {form.format(key=key)}
''')
    (directory / "app.py").write_text("".join(lines), encoding="utf-8")


def dynamic_examples(directory):
    """Retain the original five reproductions with their original names."""
    (directory / "symbols.py").write_text('''NAME = "previous"
DYNAMIC = f"bad_{__name__}"

def decorate(fn):
    return lambda: "actual"

@decorate
def decorated():
    return "wrong"
''', encoding="utf-8")
    (directory / "app.py").write_text('''from flask import Flask, request
from symbols import NAME, DYNAMIC, decorated
import symbols as keys

app = Flask(__name__)
NAME = "_".join(["new", "name"])
PAGE = "page"
PAGE += "_size"

@app.get("/interpolation")
def interpolation():
    return request.args.get(DYNAMIC)

@app.get("/overwritten")
def overwritten():
    return request.args.get(NAME)

@app.get("/augmented")
def augmented():
    return request.args.get(PAGE)

@app.get("/wrapped")
def wrapped():
    return request.cookies[decorated()]

@app.get("/masked")
def masked():
    keys = type("Local", (), {"NAME": "runtime"})
    return request.args[keys.NAME]
''', encoding="utf-8")


def runtime_inputs(directory):
    # Execute only the fixed example and the templates in this script.
    sys.path.insert(0, str(directory))
    try:
        app = runpy.run_path(str(directory / "app.py"))["app"]
    finally:
        sys.path.pop(0)

    # Preserve the evaluated key and its location even for a missing value.
    # Each handler in these examples returns exactly one mapping read.
    class Values:
        def __init__(self, location):
            self.location = location

        def __getitem__(self, key):
            return {"name": key, "type": self.location}

        def get(self, key, default=None, type=None):
            return self[key]

    rows = []
    for rule in app.url_map.iter_rules():
        if rule.endpoint == "static":
            continue
        for verb in sorted(rule.methods - {"OPTIONS", "HEAD"}):
            with app.test_request_context(rule.rule, method=verb) as context:
                for name, location in (("args", "query"), ("headers", "header"), ("cookies", "cookie"), ("form", "form")):
                    setattr(context.request, name, Values(location))
                value = app.view_functions[rule.endpoint]()
                rows.append({"url": rule.rule, "method": verb, "params": [value]})
    return rows


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("binary", type=Path, nargs="?", default=Path("bin/noir"))
    parser.add_argument("--dynamic", action="store_true", help="also check the original five dynamic reproductions")
    args = parser.parse_args()
    binary = args.binary.resolve()
    passed = True
    for name in ("flask_computed_keys", "flask_key_updates"):
        fixture = ROOT / "fixtures/python" / name
        labels = ROOT / "testers/python" / f"{name}_spec.yml"
        expected = runtime_inputs(fixture)
        if expected != yaml.safe_load(labels.read_text(encoding="utf-8"))["endpoints"]:
            raise ValueError(f"{name} labels differ from the handler results")
        passed &= check(binary, fixture, expected)
    with tempfile.TemporaryDirectory() as tmp:
        matrix = Path(tmp) / "computed"
        matrix.mkdir()
        generate(matrix)
        passed &= check(binary, matrix, runtime_inputs(matrix))
        if args.dynamic:
            dynamic = Path(tmp) / "dynamic"
            dynamic.mkdir()
            dynamic_examples(dynamic)
            passed &= check(binary, dynamic, runtime_inputs(dynamic))
    return 0 if passed else 1


if __name__ == "__main__":
    raise SystemExit(main())
