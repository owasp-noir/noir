#!/usr/bin/env python3
"""Compare local, pinned Go example sources with hand-reviewed HTTP inputs.

Pass the four source directories listed in scripts/go_analyzer_improvement.md.
Only Noir runs. Each example is scanned separately so identical paths in
different applications cannot satisfy one another's expectations.
"""
import argparse
import json
from pathlib import Path
import subprocess

# Each entry is a method and path followed by zero or more source:name
# pairs. Labels come from the handlers, including explicit middleware reads.
EXAMPLES = {
    "gin": {
        "upload-file/single": ["POST /upload form:name form:email form:file"],
        "upload-file/multiple": ["POST /upload form:name form:email form:files"],
        "upload-file/limit-bytes": ["POST /upload form:file"],
        "oidc": ["GET /", "GET /login", "GET /callback query:state query:code", "GET /protected"],
        "cookie": ["GET /login", "GET /home cookie:label"],
        "custom-validation": ["GET /bookable query:check_in query:check_out"],
        "struct-lvl-validations": ["POST /user json:fname json:lname json:Email"],
        "grpc/example1/gin": ["GET /rest/n/:name path:name"],
        "cors-middleware": [
            "GET /ping", "POST /data", "PUT /data/:id path:id", "DELETE /data/:id path:id",
        ],
        "group-routes": [
            "GET /v1/users/", "GET /v1/users/comments", "GET /v1/users/pictures",
            "GET /v1/ping/", "GET /v2/ping/",
        ],
        "versioning": [
            "GET /v1/users", "POST /v1/users/add form:user form:password",
            "GET /v2/users", "POST /v2/users/add form:user form:password",
        ],
    },
    "echo": {
        "cookbook/file-upload/single": ["POST /upload form:name form:email form:file"],
        "cookbook/file-upload/multiple": ["POST /upload form:name form:email form:files"],
        "cookbook/crud": [
            "GET /users", "POST /users json:id json:name", "GET /users/:id path:id",
            "PUT /users/:id path:id json:id json:name", "DELETE /users/:id path:id",
        ],
        "cookbook/csrf": ["GET /form", "POST /submit form:name form:csrf"],
    },
    "fiber": {
        # Count explicit reads. Session store extractors and cache
        # configuration inside external libraries are outside this sample.
        "sentry": [
            "GET / header:X-User-ID", "GET /users/:id path:id header:X-User-ID",
            "GET /error header:X-User-ID", "GET /panic header:X-User-ID",
            "GET /health header:X-User-ID",
        ],
        "websocket": ["GET /ws header:host"],
        "sessions-sqlite3": [
            "GET /", "POST /api/login json:uid header:User-Agent",
            "POST /api/logout json:sid", "GET /api/account",
        ],
        "advanced-caching": [
            "GET /api/items query:category",
            "GET /api/items/:id path:id query:category",
            "POST /api/items/invalidate json:tag",
            "GET /health",
        ],
        "upload-file/single": ["POST / form:document"],
        "upload-file/single_relative_path": ["POST / form:document", "POST /temp form:document"],
        "upload-file/multiple": ["POST / form:documents"],
        "minio/single": ["POST /upload form:document", "GET /file/:filename path:filename"],
        "minio/multiple": ["POST /upload form:documents", "GET /file/:filename path:filename"],
        "optional-parameter": ["GET /:id? path:id"],
        "i18n": ["GET / query:lang header:Accept-Language query:name query:unread"],
    },
    "chi": {
        "_examples/rest": [
            "GET /", "GET /ping", "GET /panic", "GET /articles/",
            "POST /articles/ json:user_id json:title json:slug json:user json:id",
            "GET /articles/search",
            "GET /articles/{articleID}/ path:articleID",
            "PUT /articles/{articleID}/ path:articleID json:user_id json:title json:slug json:user json:id",
            "DELETE /articles/{articleID}/ path:articleID",
            "GET /articles/{articleSlug:[a-z-]+} path:articleSlug",
            "GET /admin/", "GET /admin/accounts", "GET /admin/users/{userId} path:userId",
        ],
        "_examples/router-walk": ["GET /", "GET /road/left", "POST /road/right", "PUT /ping"],
        "_examples/versions": [
            route
            for version in ("v1", "v2", "v3")
            for route in (
                f"GET /{version}/articles/",
                f"GET /{version}/articles/{{articleID}}/ path:articleID query:auth query:error",
            )
        ],
        "_examples/custom-handler": ["GET / query:err"],
    },
}


def compare(binary, directory, labels):
    expected = {}
    for label in labels:
        method, url, *params = label.split()
        expected[method, url] = set(params)
    raw = subprocess.check_output([binary, "scan", directory, "-f", "json", "--no-log"])
    report = json.loads(raw)
    if report.get("errors"):
        raise RuntimeError(f"{directory}: {report['errors']}")
    actual = {}
    for endpoint in report["endpoints"]:
        key = endpoint["method"], endpoint["url"]
        if key in actual:
            raise ValueError(f"Duplicate route in {directory}: {key}")
        actual[key] = {f"{p['param_type']}:{p['name']}" for p in endpoint.get("params", [])}
    counts = [len(expected), sum(map(len, expected.values())), 0, 0, 0, 0]
    for key in sorted(expected.keys() | actual.keys()):
        if key not in expected or key not in actual:
            extra = key in actual
            counts[2 if extra else 3] += 1
            print(directory, *key, "extra route" if extra else "missing route")
            continue
        for i, pairs in enumerate((actual[key] - expected[key], expected[key] - actual[key])):
            if pairs:
                counts[4 + i] += len(pairs)
                print(directory, *key, "extra" if i == 0 else "missing", *sorted(pairs))
    return counts


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("binary", type=Path)
    for name in EXAMPLES:
        parser.add_argument("--" + name, required=True, type=Path)
    args = parser.parse_args()
    print("framework routes inputs extra_routes missing_routes extra_inputs missing_inputs")
    failed = False
    for name, cases in EXAMPLES.items():
        rows = []
        for subdir, labels in cases.items():
            directory = (getattr(args, name) / subdir).resolve(strict=True)
            rows.append(compare(args.binary.resolve(strict=True), directory, labels))
        totals = list(map(sum, zip(*rows)))
        print(name, *totals, flush=True)
        failed |= any(totals[2:])
    return int(failed)


if __name__ == "__main__":
    raise SystemExit(main())
