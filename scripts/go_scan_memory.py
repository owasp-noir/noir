#!/usr/bin/env python3
"""Compare two Noir executables on Go scans using Linux wait4 and /proc.

    python3 scripts/go_scan_memory.py bin/baseline bin/noir [--examples DIR ...]

Use the same compiler and flags for both binaries. Optional example roots
are scanned together. Each sample starts a fresh process and captures JSON
in a file so the parent's output buffer does not block the scanner.
"""

import argparse
import errno
import json
import os
import select
from pathlib import Path
from shutil import copy
from statistics import median
import subprocess
import sys
from tempfile import TemporaryDirectory, TemporaryFile
from time import monotonic

if __package__:
    from .go_report import read_rows
else:
    from go_report import read_rows


HEADER = 'package app\nimport "github.com/gin-gonic/gin"\n'
MODULE = "module example.com/generated\n\ngo 1.21\n\nrequire github.com/gin-gonic/gin v1.10.0\n"


def routes(count, grouped=False):
    start = 'func routes(r *gin.Engine) {\n'
    if grouped:
        start += 'g := r.Group("/v1")\n'
    prefix, receiver = ("", "g") if grouped else ("/v1", "r")
    calls = (f'{receiver}.GET("{prefix}/route{i}", handle{i})\n' for i in range(count))
    return start + "".join(calls) + "}\n"


def handler(index, writes):
    body = "".join(f'c.Set("key{j}", {j})\n' for j in range(writes))
    return f'func handle{index}(c *gin.Context) {{\nc.Query("page")\n{body}}}\n'


def fixtures(root):
    for name, count in (("siblings", 200), ("local", 8), ("packages", 1), ("grouped", 100)):
        base = root / name
        base.mkdir()
        (base / "go.mod").write_text(MODULE)
        source = HEADER + routes(count, name == "grouped")
        if name == "siblings":
            for i in range(count):
                (base / f"handler{i}.go").write_text(HEADER + handler(i, 80))
        elif name == "packages":
            source += handler(0, 0)
            for i in range(32):
                package = base / f"service{i}"
                package.mkdir()
                helpers = "".join(handler(j, 40) for j in range(12))
                (package / "handlers.go").write_text(HEADER + helpers)
        elif name == "local":
            source += "".join(handler(i, 100) for i in range(160))
        else:
            source += "".join(handler(i, 25) for i in range(count))
        (base / "routes.go").write_text(source)
        expected = sorted(("GET", f"/v1/route{i}", [("page", "query")]) for i in range(count))
        yield name, [base], expected


def wait_with_rss(process):
    """Wake on exit between RSS samples without reaping the child before wait4."""
    poller = select.poll()
    try:
        pidfd = os.pidfd_open(process.pid) if hasattr(os, "pidfd_open") else None
    except OSError as error:
        if error.errno not in (errno.ENOSYS, errno.EPERM, errno.EACCES, errno.ENODEV, errno.ESRCH):
            raise
        # Older kernels and restricted containers can lack pidfd support.
        # An empty poll set retains the original 10 ms timeout.
        pidfd = None

    try:
        if pidfd is not None:
            poller.register(pidfd, select.POLLIN)
        status_file = Path(f"/proc/{process.pid}/status")
        anon = None
        while True:
            pid, status, usage = os.wait4(process.pid, os.WNOHANG)
            if pid:
                process.returncode = os.waitstatus_to_exitcode(status)
                return usage, anon
            try:
                for line in status_file.read_text().splitlines():
                    if line.startswith("RssAnon:"):
                        value = int(line.split()[1])
                        anon = value if anon is None else max(anon, value)
                        break
            except (FileNotFoundError, ProcessLookupError, PermissionError):
                pass  # The child may have exited or /proc may be restricted.
            poller.poll(10)
    finally:
        if pidfd is not None:
            os.close(pidfd)


def scan(binary, roots):
    with TemporaryFile() as output:
        command = [binary, "scan", *roots, "-f", "json", "--no-log"]
        start = monotonic()
        with subprocess.Popen(command, stdout=output) as process:
            usage, anon = wait_with_rss(process)
        elapsed = round((monotonic() - start) * 1000)
        if process.returncode:
            raise subprocess.CalledProcessError(process.returncode, command)
        output.seek(0)
        rows = read_rows(output.read(), binary)
        keys = sorted((method, url, sorted(params)) for method, url, params in rows)
    return keys, {
        "max_rss_kib": usage.ru_maxrss,
        "sampled_anon_kib": anon,
        "ms": elapsed,
        "cpu_ms": round((usage.ru_utime + usage.ru_stime) * 1000),
    }


def compare(binaries, name, roots, expected, pairs):
    samples = {label: [] for label in binaries}
    for i in range(pairs + 1):
        for label in (list(binaries) if i % 2 == 0 else reversed(binaries)):
            keys, stats = scan(binaries[label], roots)
            if expected is None:
                if not keys:
                    raise ValueError(f"{name}: empty reference output from {label}")
                expected = keys
            if keys != expected:
                raise ValueError(f"{name}, pair {i}, {label}: method, path or parameters changed")
            if i:
                samples[label].append(stats)
    medians = {}
    for label, rows in samples.items():
        medians[label] = {}
        for key in rows[0]:
            values = [row[key] for row in rows]
            medians[label][key] = None if None in values else median(values)
    return {"workload": name, "endpoints": len(expected), "medians": medians, "samples": samples}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("baseline", type=Path)
    parser.add_argument("candidate", type=Path)
    parser.add_argument("--examples", nargs="+", type=Path)
    parser.add_argument("--pairs", type=int, default=6)
    args = parser.parse_args()
    if not sys.platform.startswith("linux") or args.pairs < 1:
        parser.error("Use Linux and at least one pair")
    with TemporaryDirectory() as directory:
        root = Path(directory)
        # Use two fresh copies to reduce differences in file-backed RSS.
        binaries = {label: copy(getattr(args, label), root / label) for label in ("baseline", "candidate")}
        if args.examples:
            print(json.dumps(compare(binaries, "examples", args.examples, None, args.pairs)), flush=True)
        for name, roots, expected in fixtures(root):
            print(json.dumps(compare(binaries, name, roots, expected, args.pairs)), flush=True)


if __name__ == "__main__":
    main()
