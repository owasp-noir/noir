"""Compare two Linux Noir binaries on identical Flask projects in fresh processes."""

import argparse
import json
import os
from pathlib import Path
import statistics
import subprocess
import sys
import tempfile
import time


def generate(root, count, files):
    for part in range(files):
        code = ["from flask import Flask, request\napp = Flask(__name__)\n"]
        for i in range(part, count, files):
            code.append(f"""
@app.get("/items/{i}")
def items_{i}():
    params = request.args
    return params.get("page"), request.headers.get("X-Trace")
""")
        (root / ("app.py" if files == 1 else f"app{part}.py")).write_text("".join(code), encoding="utf-8")


def measure(binary, root, count):
    with tempfile.TemporaryFile() as output:
        start = time.monotonic()
        command = [binary, "scan", root, "--strict", "--no-log", "-f", "json"]
        with subprocess.Popen(command, stdout=output) as process:
            _, status, usage = os.wait4(process.pid, 0)
            elapsed = time.monotonic() - start
            process.returncode = os.waitstatus_to_exitcode(status)
            if process.returncode:
                raise subprocess.CalledProcessError(process.returncode, command)
        output.seek(0)
        report = json.load(output)

    endpoints = report["endpoints"]
    paths = {f"/items/{i}" for i in range(count)}
    if report.get("errors") or len(endpoints) != count or {e["url"] for e in endpoints} != paths:
        raise ValueError(f"{binary} failed the route check")
    for endpoint in endpoints:
        fields = sorted((p["name"], p["param_type"]) for p in endpoint["params"])
        if endpoint["method"] != "GET" or fields != [("X-Trace", "header"), ("page", "query")]:
            raise ValueError(f"{binary} failed the field check for {endpoint['url']}")
    return {"wall_ms": elapsed * 1000, "cpu_ms": (usage.ru_utime + usage.ru_stime) * 1000,
            "peak_kib": usage.ru_maxrss}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("base", type=Path)
    parser.add_argument("candidate", type=Path)
    parser.add_argument("--routes", type=int, default=1000)
    parser.add_argument("--files", type=int, default=1)
    parser.add_argument("--pairs", type=int, default=8)
    args = parser.parse_args()
    if not sys.platform.startswith("linux"):
        parser.error("peak RSS is reported in KiB on Linux")
    if args.pairs < 1 or not 1 <= args.files <= args.routes:
        parser.error("use positive counts and at least one route per file")

    binaries = [("base", args.base.resolve()), ("candidate", args.candidate.resolve())]
    samples = {name: [] for name, _ in binaries}
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        generate(root, args.routes, args.files)
        for pair in range(args.pairs):
            for name, binary in (reversed(binaries) if pair % 2 else binaries):
                samples[name].append(measure(binary, root, args.routes))
    medians = {name: {key: statistics.median(row[key] for row in rows) for key in rows[0]}
               for name, rows in samples.items()}
    print(json.dumps({"routes": args.routes, "files": args.files, "medians": medians,
                      "samples": samples}, indent=2))


if __name__ == "__main__":
    main()
