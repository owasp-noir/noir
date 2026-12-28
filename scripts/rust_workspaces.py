"""Measure one Noir revision on pinned local sources (Linux, Python 3.11+).

Use fresh directories ROOT/<id>/ containing the regular .rs and Cargo.toml
files from the revisions in rust_workspaces.tsv, without the archive prefix.
Copy both Crystal drivers to scripts/ on the baseline too. In each checkout:

    scripts/compile_gate.sh crystal build --no-debug scripts/rust_routes.cr -o tmp/routes
    scripts/compile_gate.sh crystal build --no-debug scripts/rust_workspace_roots.cr -o tmp/roots
    python3 scripts/rust_workspaces.py ROOT tmp/routes tmp/roots > results.jsonl

Use --extended for rust_workspaces_extended.tsv, --cpu for rust_workspaces_cpu.tsv
or --large-files for rust_workspaces_large_files.tsv. The latter selects 50
additional workspaces by their largest Rust file, including generated code.
Compare the two JSONL files by id. Use the same absolute root for both.
Each adapter runs in a new process. CPU and peak RSS include startup, source
loading and serialization. Analysis time and GC allocation exclude those.
The independent TOML comparison scores package selection, not HTTP routes.
No builds or dependency resolution are performed on the inputs.
"""

import argparse
import csv
import hashlib
import json
from pathlib import Path
import subprocess
import tomllib

from rust_routes import scan


def packages(root, dependency):
    """Direct runtime dependencies, including targets and workspace aliases."""
    manifests = {}
    for file in root.rglob("Cargo.toml"):
        if any(part.startswith(".") for part in file.relative_to(root).parts):
            continue
        try:
            manifests[file.parent] = tomllib.loads(file.read_text(encoding="utf-8-sig"))
        except (ValueError, UnicodeError):
            continue
    universe = {p for p, doc in manifests.items() if "package" in doc}
    selected = set()
    for path in universe:
        doc = manifests[path]
        workspace = next((manifests[p]["workspace"] for p in (path, *path.parents)
                          if "workspace" in manifests.get(p, {})), {})
        for section in (doc, *doc.get("target", {}).values()):
            for key, spec in section.get("dependencies", {}).items():
                if isinstance(spec, dict) and spec.get("workspace") is True:
                    spec = workspace.get("dependencies", {}).get(key, spec)
                name = spec.get("package", key) if isinstance(spec, dict) else key
                if name == dependency:
                    selected.add(path)
    return universe, selected


def measure(case, root, routes, roots):
    path = root / case["id"]
    if not path.is_dir():
        raise FileNotFoundError(path)
    args = [case["dependency"], str(path)]
    (row,), stats = scan(routes, args, workspace=True)
    if row["files"] != int(case["rs_files"]):
        raise ValueError(f"Unexpected Rust file count in {path}. Check the pinned revision.")
    analysis, wall, allocated, peak, cpu = stats
    root_path, actual = json.loads(subprocess.check_output([roots, *args]))
    if root_path != str(path) or actual is None:
        raise ValueError(f"No Cargo gate for {path}")
    actual = set(map(Path, actual))
    universe, expected = packages(path, case["dependency"])
    if not expected:
        raise ValueError(f"Missing framework dependency in {path}")
    output = json.dumps(row["endpoints"], sort_keys=True).encode()
    return dict(case, scanned=row["files"], endpoints=len(row["endpoints"]),
                digest=hashlib.sha256(output).hexdigest(), analysis_ms=analysis,
                wall_ms=wall, cpu_ms=cpu, gc_bytes=allocated, peak_kib=peak,
                tp=len(actual & expected), fp=len(actual - expected),
                fn=len(expected - actual), tn=len(universe - actual - expected))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("root", type=Path)
    parser.add_argument("routes")
    parser.add_argument("roots")
    parser.add_argument("--id", help="Run just one directory from the manifest")
    cohort = parser.add_mutually_exclusive_group()
    cohort.add_argument("--extended", action="store_true", help="Use the second set of 50 projects")
    cohort.add_argument("--cpu", action="store_true", help="Use the CPU comparison set of 50 projects")
    cohort.add_argument("--large-files", action="store_true", help="Use the large Rust file comparison set")
    opts = parser.parse_args()
    name = "rust_workspaces.tsv"
    if opts.extended:
        name = "rust_workspaces_extended.tsv"
    elif opts.cpu:
        name = "rust_workspaces_cpu.tsv"
    elif opts.large_files:
        name = "rust_workspaces_large_files.tsv"
    with Path(__file__).with_name(name).open() as manifest:
        cases = [case for case in csv.DictReader(manifest, delimiter="\t")
                 if opts.id is None or case["id"] == opts.id]
    if not cases:
        parser.error("Unknown workspace id")
    for case in cases:
        print(json.dumps(measure(case, opts.root.resolve(), opts.routes, opts.roots)), flush=True)
