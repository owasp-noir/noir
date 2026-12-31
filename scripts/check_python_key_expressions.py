"""Compare fixed request-key expressions with CPython, without running scanned code."""

import argparse
from pathlib import Path
import tempfile

import yaml

from check_python_method_inputs import check
from evaluate_python_inputs import ROOT


# These examples are authored here. Never load expressions from a scanned app.
CASES = (
    "SEP.join(['page', 'size'])",
    "('-' + '_').join(('page', 'size'))",
    "f'{SEP}'.join(['page', 'size'])",
    "'-'.join((['page', 'size']))",
    "SEP.join([NAME, LAST])",
    "'-'.join(['_'.join(['a', 'b']), 'end'])",
    "'page'[0]",
    "'검색'[1]",
    "'page'[-1]",
    "('unused', 'page')[1]",
    "['page', 'size'][0]",
    "{'key': 'page'}['key']",
    "{'key': 'old', 'key': 'page'}['key']",
    "'page_size'[:4]",
    "'page_size'[-4:]",
    "'검색어'[:2]",
    r"rf'\{NAME}'",
    r"f'line\n{NAME}'",
    "f'{{{NAME}}}'",
    "f'{NAME + \"_size\"}'",
    "f'{\"page\"}'",
    "f'{\"-\".join([NAME, \"size\"])}'",
    "f'{NAME!s}'",
    "f'{NAME}' f'_{LAST}'",
    r'''f"quote\'{NAME}"''',
    "f'''line\r\n{NAME}'''",
    "rf'''line\r{NAME}'''",
)
VALUES = {"SEP": "_", "NAME": "page", "LAST": "size"}
FORMS = (
    "return {reader}[{expression}]",
    "return {reader}.get({expression})",
    "key = {expression}\n    return {reader}[key]",
)


def generate(directory, framework):
    if framework == "flask":
        code = ["from flask import Flask, request\napp = Flask(__name__)\n"]
        decorator, signature, reader = "@app.get", "def", "request.args"
    else:
        code = ["from aiohttp import web\nroutes = web.RouteTableDef()\n"]
        decorator, signature, reader = "@routes.get", "async def", "request.query"
    code.append("\n".join(f"{name} = {value!r}" for name, value in VALUES.items()) + "\n")
    expected = []
    for expression in CASES:
        key = eval(compile(expression, "<fixed-key-example>", "eval"), {"__builtins__": {}}, VALUES)
        if not isinstance(key, str):
            raise TypeError("a reference key must be a Python string")
        for form in FORMS:
            i = len(expected)
            body = form.format(reader=reader, expression=expression)
            args = "request" if framework == "aiohttp" else ""
            code.append(f'\n{decorator}("/keys/{i}")\n{signature} case_{i}({args}):\n    {body}\n')
            expected.append({"url": f"/keys/{i}", "method": "GET", "params": [{"name": key, "type": "query"}]})
    # A type namespace is not a scalar key. CPython fails before any request
    # read; an attribute named "" must not supply a made-up string value.
    namespace = type("Keys", (), {"": "wrong"})
    try:
        namespace + ""
    except TypeError:
        pass
    else:
        raise AssertionError("the namespace reference must not yield a string")
    args = "request" if framework == "aiohttp" else ""
    code.append(f'''\n{decorator}("/keys/namespace-object")
{signature} namespace_object({args}):
    obj = type("Keys", (), {{"": "wrong"}})
    return {reader}.get(obj + "")
''')
    expected.append({"url": "/keys/namespace-object", "method": "GET", "params": []})
    if framework == "aiohttp":
        code.append("\napp = web.Application()\napp.add_routes(routes)\n")
    directory.mkdir(parents=True, exist_ok=True)
    (directory / "app.py").write_bytes("".join(code).encode("utf-8"))
    return expected


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("binary", type=Path, nargs="?", default=Path("bin/noir"))
    parser.add_argument("--write-fixtures", action="store_true")
    args = parser.parse_args()
    passed = True
    for framework in ("flask", "aiohttp"):
        name = f"{framework}_key_expressions"
        if args.write_fixtures:
            fixture = ROOT / "fixtures/python" / name
            expected = generate(fixture, framework)
            labels = {"fixture": f"fixtures/python/{name}/", "counts": {"techs": 1, "endpoints": len(expected)}, "endpoints": expected}
            (ROOT / "testers/python" / f"{name}_spec.yml").write_text(
                yaml.safe_dump(labels, sort_keys=False, allow_unicode=True), encoding="utf-8")
        else:
            # Generate into workspace-local temporary storage for a repeatable oracle.
            temporary_root = ROOT.parents[1] / "tmp"
            temporary_root.mkdir(exist_ok=True)
            with tempfile.TemporaryDirectory(dir=temporary_root) as tmp:
                fixture = Path(tmp) / name
                expected = generate(fixture, framework)
                passed &= check(args.binary.resolve(), fixture, expected)
    return 0 if passed else 1


if __name__ == "__main__":
    raise SystemExit(main())
