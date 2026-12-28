"""Check the fixed Flask method fixture and a generated matrix without starting a server."""

import argparse
import ast
import itertools
import json
from pathlib import Path
import runpy
import subprocess
import tempfile

import yaml

from evaluate_python_inputs import ROOT, identities, score

PREDICATES = (
    'request.method == "GET"', '"GET" == request.method', 'request.method != "POST"',
    'request.method in ["POST", "PUT"]', 'request.method not in {"GET", "PUT"}',
    'request.method.lower() == "get"', 'request.method.upper() == "POST"',
    'not (request.method in ("POST", "PUT"))',
    '(request.method == "GET" or request.method == "PUT")',
    'request.method != "GET" and request.method != "PUT"',
)
FORMS = (
    '''if {test}:
        return request.args["first"]
    else:
        return request.cookies["second"]''',
    '''if {test}: return request.headers["First"]
    return request.args["second"]''',
    '''key = "first" if {test} else "second"
    return request.args.get(key)''',
    '''return request.args["first"] if {test} else request.cookies["second"]''',
)


def generate(directory):
    code = ["from flask import Flask, request\napp = Flask(__name__)\n"]
    for i, (predicate, form) in enumerate(itertools.product(PREDICATES, FORMS)):
        code.append(f'''
@app.route("/data/{i}", methods=["GET", "POST", "PUT"])
def case_{i}():
    {form.format(test=predicate)}
''')
    (directory / "app.py").write_text("".join(code), encoding="utf-8")


def runtime_inputs(directory):
    # Only run the checked-in fixture and the fixed templates above. Every
    # handler returns one sentinel encoding the location and spelling it read.
    path = directory / "app.py"
    app = runpy.run_path(str(path))["app"]
    tree = ast.parse(path.read_text(encoding="utf-8"))
    keys = {n.value for n in ast.walk(tree) if isinstance(n, ast.Constant)
            and isinstance(n.value, str) and n.value.isalpha()}
    headers = {k: "header." + k for k in keys if k.istitle()}
    headers["Cookie"] = "; ".join(f"{k}=cookie.{k}" for k in keys)
    query = {k: "query." + k for k in keys}
    form = {k: "form." + k for k in keys}
    rows = []
    for rule in app.url_map.iter_rules():
        if rule.endpoint == "static":
            continue
        for method in sorted(rule.methods - {"OPTIONS", "HEAD"}):
            with app.test_request_context(rule.rule, method=method, query_string=query,
                                          headers=headers, data=form):
                kind, name = app.view_functions[rule.endpoint]().split(".")
            rows.append({"url": rule.rule, "method": method, "params": [{"name": name, "type": kind}]})
    return rows


def check(binary, directory, expected):
    output = subprocess.check_output([binary, "scan", directory, "--strict", "--no-log", "-f", "json"])
    report = json.loads(output)
    if report.get("errors"):
        raise ValueError(report["errors"])
    actual = identities(report["endpoints"], "param_type")
    reference = identities(expected, "type")
    for name, want, got in zip(("routes", "fields"), reference, actual):
        print(directory.name, name, score(len(want & got), len(got - want), len(want - got)))
    return actual == reference


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("binary", type=Path, nargs="?", default=Path("bin/noir"))
    binary = parser.parse_args().binary.resolve()
    fixture = ROOT / "fixtures/python/flask_method_inputs"
    labels = ROOT / "testers/python/flask_method_inputs_spec.yml"
    reference = runtime_inputs(fixture)
    if reference != yaml.safe_load(labels.read_text(encoding="utf-8"))["endpoints"]:
        raise ValueError("Fixture labels differ from the Flask responses")
    fixture_ok = check(binary, fixture, reference)
    with tempfile.TemporaryDirectory() as tmp:
        matrix = Path(tmp) / "matrix"
        matrix.mkdir()
        generate(matrix)
        matrix_ok = check(binary, matrix, runtime_inputs(matrix))
    return 0 if fixture_ok and matrix_ok else 1


if __name__ == "__main__":
    raise SystemExit(main())
