#!/usr/bin/env python3
"""Measure fixture accuracy and single-technology scan wall time.

Run from the repository root with Python 3 and a release build. To use both
handwritten and YAML expectations, export the cases from the built suite:
    just spec-build
    ulimit -s 65520  # Linux, matching the just test runner
    NOIR_ANALYZER_BENCHMARK_MANIFEST=cases.jsonl bin/noir_spec --dry-run
    python3 scripts/analyzer_benchmark.py --manifest cases.jsonl --output report.json
Use a fresh manifest path because the suite appends one record per case.
Without --manifest, only YAML testers are used and PyYAML is required.
Pass --candidate with a second release binary to interleave timing samples.
Timings include detection, analysis, optimization, and JSON output.
Per-analyzer accuracy uses cases with one attributable technology. The case
report also retains the results for scans that select several technologies.
"""

import argparse
from collections import Counter, defaultdict
import json
from pathlib import Path
import re
from statistics import median
import subprocess
from tempfile import TemporaryDirectory
from time import perf_counter_ns

FIXTURES = Path("spec/functional_test")
INITIALIZED = re.compile(r"^  (\S+) initialized$", re.MULTILINE)


def scan(binary, paths, config, *flags, debug=False):
    command = [str(binary), "scan", *paths, "--config-file", str(config),
               "--concurrency", "1", "--no-color", "--no-spinner", "-f", "json",
               "--debug" if debug else "--no-log", *flags]
    start = perf_counter_ns()
    result = subprocess.run(command, capture_output=True, timeout=120)
    elapsed_ms = (perf_counter_ns() - start) / 1_000_000
    if result.returncode:
        raise RuntimeError(f"{binary} scan {paths} exited {result.returncode}: "
                           f"{result.stderr.decode(errors='replace')}")
    return json.loads(result.stdout), elapsed_ms, result.stderr.decode(errors="replace")


def route(endpoint):
    return endpoint.get("protocol", "http"), endpoint["method"], endpoint["url"]


def params(endpoint):
    return {(p["name"], p["param_type"] if "param_type" in p else p["type"])
            for p in endpoint.get("params", [])}


def route_params(endpoints, expected=None):
    result = defaultdict(set)
    for endpoint in endpoints:
        key = route(endpoint)
        # FunctionalTester uses "http" as its default and only checks an
        # expected protocol when it differs from that default.
        default_key = ("http", key[1], key[2])
        if expected is not None and key not in expected and default_key in expected:
            key = default_key
        result[key].update(params(endpoint))
    return result


def differences(expected, actual, exhaustive):
    shared = expected.keys() & actual.keys()
    return {
        "matched": len(shared),
        "route_fp": sorted(actual.keys() - expected.keys()) if exhaustive else None,
        "route_fn": sorted(expected.keys() - actual.keys()),
        "param_fp": sorted((*key, *param) for key in shared for param in actual[key] - expected[key]),
        "param_fn": sorted((*key, *param) for key in shared for param in expected[key] - actual[key]),
    }


def observe(binary, paths, config, expected, exhaustive, registry):
    report, _, _ = scan(binary, paths, config)
    return {
        "technologies": sorted(set(report["scan_technologies"]) & registry),
        "errors": report["errors"],
        **differences(expected, route_params(report["endpoints"], expected), exhaustive),
    }


def totals(rows):
    exhaustive = sum(row["route_fp"] is not None for row in rows)
    return {
        "fixtures": len(rows),
        "exhaustive_fixtures": exhaustive,
        "matched": sum(row["matched"] for row in rows),
        "exhaustive_matched": sum(row["matched"] for row in rows if row["route_fp"] is not None),
        "route_fp": sum(len(row["route_fp"] or []) for row in rows) if exhaustive else None,
        **{key: sum(len(row[key] or []) for row in rows)
           for key in ("route_fn", "param_fp", "param_fn")},
    } if rows else None


def load_cases(manifest):
    if manifest:
        with manifest.open() as lines:
            for index, line in enumerate(lines, 1):
                test = json.loads(line)
                yield f"{test['fixture']} (manifest line {index})", test
        return

    import yaml

    for file in sorted((FIXTURES / "testers").rglob("*_spec.yml")):
        yield str(file), yaml.safe_load(file.read_text())


def benchmark(binaries, runs, scratch, manifest):
    config = scratch / "config.yml"
    config.write_text("{}\n")
    _, _, debug = scan(binaries[0], [str(FIXTURES / "fixtures/go/gin")], config,
                       "--techs", "go_gin", "--only-techs", "go_gin", debug=True)
    registry = set(INITIALIZED.findall(debug))
    if not registry:
        raise RuntimeError("Could not discover the analyzer registry through --debug")

    cases = []
    accuracy = [defaultdict(list) for _ in binaries]
    workloads = {}
    for tester, test in load_cases(manifest):
        opts = test.get("options", {}).copy()
        paths = opts.pop("base", [f"./{FIXTURES}/{test['fixture']}"])
        config.write_text(json.dumps(opts))
        endpoints = test["endpoints"]
        expected = route_params(endpoints)
        exhaustive = test["counts"].get("endpoints") == len(endpoints)
        observations = [observe(binary, paths, config, expected, exhaustive, registry)
                        for binary in binaries]

        # Compare using the same fixture ownership on both builds. A scan
        # that reports a different set of technologies is visible in the
        # case report, even if the emitted routes are identical.
        baseline = observations[0]
        selection = set(opts.get("only_techs", "").split(",")) & registry
        techs = baseline["technologies"]
        owners = techs if techs else sorted(selection)
        if len(owners) == 1:
            for index, observation in enumerate(observations):
                if not observation["errors"]:
                    accuracy[index][owners[0]].append(observation)

        case = {"tester": tester, "observations": observations}
        cases.append(case)
        if not baseline["errors"]:
            for tech in techs:
                weight = (len(expected), len(paths))
                if tech not in workloads or weight > workloads[tech][0]:
                    workloads[tech] = (weight, tester, paths, opts)
    if not cases:
        raise ValueError("No fixture cases to benchmark")

    analyzers = {}
    for tech in sorted(registry):
        measurements = {
            "fixture_accuracy": [totals(group[tech]) for group in accuracy],
            "timing": None,
        }
        analyzers[tech] = measurements
        if tech not in workloads:
            continue
        _, tester, paths, opts = workloads[tech]
        config.write_text(json.dumps(opts))
        timing_args = ("--only-techs", tech, "--techs", tech)
        samples = [[] for _ in binaries]
        for binary in binaries:
            report, _, _ = scan(binary, paths, config, *timing_args)
            if report["errors"] or report["scan_technologies"] != [tech]:
                break
        else:
            for run in range(runs):
                for index in sorted(range(len(binaries)), reverse=bool(run % 2)):
                    _, elapsed, _ = scan(binaries[index], paths, config, *timing_args)
                    samples[index].append(elapsed)
            measurements["timing"] = {
                "tester": tester,
                "samples_ms": samples,
                "median_ms": [median(sample) for sample in samples],
            }

    return {
        "binaries": [str(binary) for binary in binaries],
        "runs": runs,
        "analyzers": analyzers,
        "cases": cases,
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--binary", type=Path, default=Path("bin/noir"))
    parser.add_argument("--candidate", type=Path)
    parser.add_argument("--manifest", type=Path)
    parser.add_argument("--runs", type=int, default=7)
    parser.add_argument("--output", type=Path, required=True)
    args = parser.parse_args()
    if args.runs < 1:
        parser.error("--runs must be positive")

    binaries = [path.resolve(strict=True) for path in (args.binary, args.candidate) if path]
    with TemporaryDirectory(prefix="noir-analyzer-benchmark-") as scratch:
        result = benchmark(binaries, args.runs, Path(scratch), args.manifest)
    args.output.write_text(json.dumps(result, indent=2) + "\n")
    analyzers = result["analyzers"]
    accurate = sum(data["fixture_accuracy"][0] is not None for data in analyzers.values())
    timed = sum(data["timing"] is not None for data in analyzers.values())
    skipped = Counter(index for case in result["cases"]
                      for index, row in enumerate(case["observations"]) if row["errors"])
    print(f"{len(result['cases'])} fixtures, {len(analyzers)} registered analyzers, "
          f"{accurate} scored, {timed} timed. Scan errors by binary: {dict(skipped)}.")


if __name__ == "__main__":
    main()
