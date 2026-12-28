"""Check Flask method fixtures and generated matrices without starting a server."""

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
ALIAS_CASES = (
    ("verb = request.method", 'verb == "GET"'),
    ("verb = request.method", '"PUT" != verb'),
    ("verb = request.method.lower()", 'verb == "get"'),
    ("verb = request.method", 'verb.lower() in ("post", "put")'),
    ("verb = request.method.lower()", 'verb.upper() == "POST"'),
    ('writing = request.method in ["POST", "PUT"]', "writing"),
    ('reading = request.method == "GET"', "not reading"),
    ('read = "GET"', "request.method == read"),
    ('writes = {"POST", "PUT"}', "request.method in writes"),
    ('writes = ["POST", "PUT"]', "request.method not in writes"),
    ('writes = ("POST", "PUT")', "request.method in writes"),
    ("verb = request.method", 'verb == "GET" or verb == "PUT"'),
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


def generate(directory, *, aliases=False):
    code = ["from flask import Flask, request\napp = Flask(__name__)\n"]
    cases = ALIAS_CASES if aliases else [("", predicate) for predicate in PREDICATES]
    for i, ((setup, predicate), form) in enumerate(itertools.product(cases, FORMS)):
        body = form.format(test=predicate)
        if setup:
            body = setup + "\n    " + body
        code.append(f'''
@app.route("/data/{i}", methods=["GET", "POST", "PUT"])
def case_{i}():
    {body}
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


def mixed_inputs(directory):
    """Run with both flag values and record every query getter that executes."""
    from flask import Request
    from werkzeug.datastructures import ImmutableMultiDict

    code = ["from flask import Flask, request\napp = Flask(__name__)\n"]
    for i, (op, assigned, use_alias) in enumerate(itertools.product(("and", "or"), (False, True), (False, True))):
        method = "verb" if use_alias else "request.method"
        predicate = f'{method} == "GET" {op} request.args.get("force")'
        body = ["verb = request.method"] if use_alias else []
        if assigned:
            body.append(f"allowed = {predicate}")
            predicate = "allowed"
        body.extend([f"if {predicate}:", '    return request.args.get("first")', 'return request.args.get("second")'])
        code.append(f'\n@app.route("/mixed/{i}", methods=["GET", "POST"])\ndef case_{i}():\n    ')
        code.append("\n    ".join(body) + "\n")
    path = directory / "app.py"
    path.write_text("".join(code), encoding="utf-8")
    app = runpy.run_path(str(path))["app"]

    class QueryLog(ImmutableMultiDict):
        def get(self, key, *args, **kwargs):
            seen.add(key)
            return super().get(key, *args, **kwargs)

    class LoggedRequest(Request):
        parameter_storage_class = QueryLog

    app.request_class = LoggedRequest
    rows = []
    for rule in app.url_map.iter_rules():
        if rule.endpoint == "static":
            continue
        for method in ("GET", "POST"):
            seen = set()
            for value in ("", "yes"):
                with app.test_request_context(rule.rule, method=method, query_string={"force": value}):
                    app.view_functions[rule.endpoint]()
            rows.append({"url": rule.rule, "method": method,
                         "params": [{"name": name, "type": "query"} for name in sorted(seen)]})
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
    passed = True
    for name in ("flask_method_inputs", "flask_method_aliases"):
        fixture = ROOT / "fixtures/python" / name
        labels = ROOT / "testers/python" / f"{name}_spec.yml"
        reference = runtime_inputs(fixture)
        if reference != yaml.safe_load(labels.read_text(encoding="utf-8"))["endpoints"]:
            raise ValueError(f"{name} labels differ from the Flask responses")
        passed &= check(binary, fixture, reference)
    with tempfile.TemporaryDirectory() as tmp:
        for name in ("matrix", "aliases"):
            matrix = Path(tmp) / name
            matrix.mkdir()
            generate(matrix, aliases=name == "aliases")
            passed &= check(binary, matrix, runtime_inputs(matrix))
        mixed = Path(tmp) / "mixed"
        mixed.mkdir()
        passed &= check(binary, mixed, mixed_inputs(mixed))
    return 0 if passed else 1


if __name__ == "__main__":
    raise SystemExit(main())
