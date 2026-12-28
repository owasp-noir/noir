"""Compare two rust_routes.cr binaries on local, pinned Rust sources (Linux).

Check out each repo in REVISIONS under a common directory using its key as
the directory name. Copy rust_routes.cr into scripts/ on the baseline too.
In each Noir tree, build with the same Crystal toolchain and options.

    scripts/compile_gate.sh crystal build --no-debug scripts/rust_routes.cr -o tmp/routes
    python3 scripts/rust_routes.py /path/to/sources /path/to/baseline/tmp/routes tmp/routes

Use Python 3.10+. The driver selects an adapter directly, with concurrency
one, and registers only Rust files. Labels cover explicit registrations,
including static fallbacks, excluding implied HEAD, generated static files
and duplicate ranks. Parameter spelling and trailing slashes are ignored.
Metrics use one warmup followed by alternating paired runs. GC bytes exclude
native allocations. Peak RSS covers each child process, including startup.
Each rust_routes.txt row runs independently. Pass --precision to use the
additional Rocket cases in rust_routes_precision.txt. Each integration test
is scanned as an independent source, outside the Cargo test-directory gate.
Only the Rocket checkout is needed for --precision. The default suite ends
with an unscored library scan. No Rust code is built or executed.
"""

import argparse
import json
import os
from pathlib import Path
import re
from statistics import median
import subprocess
import tempfile
import time

REVISIONS = {
    "realworld": ("launchbadge/realworld-axum-sqlx", "f1b25654773228297e35c292f357d33b7121a101"),
    "axum": ("tokio-rs/axum", "de3d9b5265bcf389a9e3a2763fec1b3768c56bc1"),
    "rocket": ("rwf2/Rocket", "0ca096f705d60082593a3e9b035d8c2a92595ca0"),
    "warp": ("seanmonstar/warp", "677eec047cf52144cdc010ddc0e56abb54dd7c00"),
    "salvo": ("salvo-rs/salvo", "3c1e2441817cb478e2da91b2aaa4dda1eb805413"),
}
ANY = "GET,POST,PUT,PATCH,DELETE,OPTIONS,HEAD"


def cases(root, *, precision=False):
    for name, (repo, sha) in REVISIONS.items():
        if precision and name != "rocket":
            continue
        git = ["git", "-C", root / name]
        head = subprocess.check_output(git + ["rev-parse", "HEAD"], text=True).strip()
        if head != sha or subprocess.check_output(git + ["status", "--porcelain"]):
            raise ValueError(f"Expected a clean checkout of {repo} at {sha} in {root / name}")
    labels = "rust_routes_precision.txt" if precision else "rust_routes.txt"
    for line in Path(__file__).with_name(labels).read_text().splitlines():
        if not line or line.startswith("#"):
            continue
        path, *pairs = line.split()
        expected = set()
        for methods, url in zip(pairs[::2], pairs[1::2], strict=True):
            for method in (ANY if methods == "*" else methods).split(","):
                expected.add((method, url))
        framework = path.split("/")[0]
        yield ("axum" if framework == "realworld" else framework, path, expected)


def scan(binary, args, *, workspace=False):
    with tempfile.TemporaryFile() as out:
        start = time.perf_counter()
        flags = ["--workspace"] if workspace else []
        proc = subprocess.Popen([binary, *flags, *args], stdout=out)
        _, status, usage = os.wait4(proc.pid, 0)
        proc.returncode = os.waitstatus_to_exitcode(status)
        wall = 1000 * (time.perf_counter() - start)
        if proc.returncode:
            raise subprocess.CalledProcessError(proc.returncode, proc.args)
        out.seek(0)
        rows = [json.loads(line) for line in out]
    if [row["path"] for row in rows] != args[1::2]:
        raise ValueError("Missing or reordered result rows")
    cpu = 1000 * (usage.ru_utime + usage.ru_stime)
    stats = (sum(r["ms"] for r in rows), wall, sum(r["bytes"] for r in rows), usage.ru_maxrss, cpu)
    return rows, stats


def routes(row):
    return {
        (ep["method"], re.sub(r"/(:[^/]+|\{[^/]+\}|<[^/]+>)(?=/|$)", "/{}", ep["path"].rstrip("/") or "/"))
        for ep in row["endpoints"]
    }


def compare(binaries, root, inputs, repeats, score=True):
    args = [part for fw, path, _ in inputs for part in (fw, str(root / path))]
    results = {}
    samples = {key: [] for key in binaries}
    for i in range(repeats + 1):
        order = list(binaries) if i % 2 else list(reversed(binaries))
        for key in order:
            rows, stats = scan(binaries[key], args)
            actual = [routes(row) for row in rows]
            if results.setdefault(key, actual) != actual:
                raise ValueError(f"Unstable route set for {key}")
            if i:
                samples[key].append(stats)
    print(f"{len(inputs)} scans, {sum(row['files'] for row in rows)} files")
    if score:
        for i, (_, path, expected) in enumerate(inputs):
            print(i + 1, path, end=" ")
            for key in binaries:
                found = results[key][i]
                print(key, "FP", sorted(found - expected), "FN", sorted(expected - found), end=" ")
            print()
    for key in binaries:
        sets = results[key]
        if score:
            for group in sorted({fw for fw, _, _ in inputs}) + ["all"]:
                pairs = [(sets[i], want) for i, (fw, _, want) in enumerate(inputs) if group in (fw, "all")]
                tp = sum(len(a & b) for a, b in pairs)
                fp = sum(len(a - b) for a, b in pairs)
                fn = sum(len(b - a) for a, b in pairs)
                print(key, group, "TP FP FN", tp, fp, fn, f"P {tp/max(1,tp+fp):.2%} R {tp/(tp+fn):.2%}")
        for label, values in zip(("analysis ms", "wall ms", "GC bytes", "peak KiB", "CPU ms"), zip(*samples[key])):
            print(key, label, f"{median(values):.2f} [{min(values):.2f}, {max(values):.2f}]")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("root", type=Path)
    parser.add_argument("before")
    parser.add_argument("after")
    parser.add_argument("--repeats", default=10, type=int)
    parser.add_argument("--precision", action="store_true", help="Use the additional Rocket registrations")
    opts = parser.parse_args()
    if opts.repeats < 1:
        parser.error("At least one sample is required")
    base = opts.root.resolve()
    executables = {"before": opts.before, "after": opts.after}
    compare(executables, base, list(cases(base, precision=opts.precision)), opts.repeats)
    if not opts.precision:
        compare(executables, base, [("axum", "axum/axum/src", set())], opts.repeats, score=False)
