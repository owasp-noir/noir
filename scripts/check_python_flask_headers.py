"""Compare Noir's Flask property reads to headers accessed by Werkzeug."""

import argparse
import runpy
import tempfile
from pathlib import Path

from werkzeug.datastructures import Headers

from check_python_method_inputs import check


PROPERTIES = (
    "authorization", "user_agent", "accept_mimetypes", "accept_languages",
    "accept_encodings", "accept_charsets", "cache_control", "pragma",
    "if_match", "if_none_match", "if_modified_since", "if_unmodified_since",
    "if_range", "range", "referrer", "content_type", "mimetype",
    "mimetype_params", "content_encoding", "content_md5", "date",
    "max_forwards", "origin", "access_control_request_headers",
    "access_control_request_method",
)


def generate(directory):
    lines = ["from flask import Flask, request\napp = Flask(__name__)\n"]
    for name in PROPERTIES:
        lines.append(f"""
def read_{name}(req):
    return req.{name}

@app.get("/direct/{name}")
def direct_{name}():
    return request.{name}

@app.get("/alias/{name}")
def alias_{name}():
    req = request
    return req.{name}

@app.get("/helper/{name}")
def helper_{name}():
    return read_{name}(request)
""")
    (directory / "app.py").write_text("".join(lines), encoding="utf-8")


def runtime_inputs(directory):
    # Execute only the fixed templates above, with an empty header set.
    app = runpy.run_path(str(directory / "app.py"))["app"]

    class Reads(Headers):
        def __init__(self):
            super().__init__()
            self.names = set()

        def __getitem__(self, key, *args, **kwargs):
            self.names.add(key)
            return super().__getitem__(key, *args, **kwargs)

        def get(self, key, *args, **kwargs):
            self.names.add(key)
            return super().get(key, *args, **kwargs)

    rows = []
    for rule in app.url_map.iter_rules():
        if rule.endpoint == "static":
            continue
        with app.test_request_context(rule.rule) as context:
            observed = Reads()
            context.request.headers = observed
            app.view_functions[rule.endpoint]()
            if len(observed.names) != 1:
                raise ValueError(f"Unexpected header reads for {rule.rule}: {observed.names}")
            rows.append({"url": rule.rule, "method": "GET",
                         "params": [{"name": observed.names.pop(), "type": "header"}]})
    return rows


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("binary", type=Path, nargs="?", default=Path("bin/noir"))
    args = parser.parse_args()
    with tempfile.TemporaryDirectory() as tmp:
        directory = Path(tmp) / "flask_headers"
        directory.mkdir()
        generate(directory)
        return 0 if check(args.binary.resolve(), directory, runtime_inputs(directory)) else 1


if __name__ == "__main__":
    raise SystemExit(main())
