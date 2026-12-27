"""Score explicit Python fixture labels against a Noir executable. Requires PyYAML."""

import argparse
import json
from pathlib import Path
import subprocess

import yaml

ROOT = Path(__file__).resolve().parents[1] / "spec" / "functional_test"
CHALLENGES = {"flask_item_views_spec.yml", "fastapi_class_methods_spec.yml"}


def labels(spec):
    """Omitted parameter lists are unknown. Only score fully labeled fixtures."""
    endpoints = spec.get("endpoints", [])
    if not endpoints or len(endpoints) != spec.get("counts", {}).get("endpoints"):
        return None
    for entry in endpoints:
        if not isinstance(entry, dict) or not isinstance(entry.get("params"), list):
            return None
        if "method" not in entry or "url" not in entry:
            return None
        for param in entry["params"]:
            if not isinstance(param, dict) or not isinstance(param.get("name"), str) or "type" not in param:
                return None
    return endpoints


def identities(entries, kind):
    routes = set()
    fields = set()
    for entry in entries:
        route = (entry["method"], entry["url"])
        routes.add(route)
        for param in entry["params"]:
            fields.add((*route, param["name"], param[kind]))
    return routes, fields


def score(tp, fp, fn):
    def ratio(top, bottom):
        return round(top / bottom, 6) if bottom else None

    return dict(tp=tp, fp=fp, fn=fn, precision=ratio(tp, tp + fp),
                recall=ratio(tp, tp + fn), f1=ratio(2 * tp, 2 * tp + fp + fn))


def evaluate(binary):
    groups = {"existing": [], "challenge": []}
    for path in sorted((ROOT / "testers/python").glob("*_spec.yml")):
        spec = yaml.safe_load(path.read_text(encoding="utf-8"))
        expected = labels(spec)
        if expected is None:
            continue
        fixture = spec["fixture"]
        options = spec.get("options", {})
        if options.keys() - {"base", "include_callee"}:
            raise ValueError(f"Unsupported fixture options in {path.name}")
        bases = [ROOT.parents[1] / base for base in options.get("base", [])]
        command = [binary, "scan", *(bases or [ROOT / fixture]), "--strict", "--no-log", "-f", "json"]
        if options.get("include_callee"):
            command.extend(["--include", "callee"])
        output = subprocess.check_output(command)
        report = json.loads(output)
        if report.get("errors"):
            raise ValueError(f"{fixture} scan failed: {report['errors']}")
        want = identities(expected, "type")
        got = identities(report["endpoints"], "param_type")
        group = "challenge" if path.name in CHALLENGES else "existing"
        groups[group].append((fixture, want, got))

    results = {}
    for group, runs in groups.items():
        if not runs:
            raise ValueError(f"No fixtures for {group}")
        summary = {"fixtures": len(runs), "differences": {}}
        for i, metric in enumerate(("routes", "fields")):
            tp = fp = fn = 0
            for fixture, want, got in runs:
                tp += len(want[i] & got[i])
                extra, missing = got[i] - want[i], want[i] - got[i]
                fp += len(extra)
                fn += len(missing)
                if extra or missing:
                    summary["differences"].setdefault(fixture, {})[metric] = {
                        "extra": sorted(extra), "missing": sorted(missing)
                    }
            summary[metric] = score(tp, fp, fn)
        results[group] = summary
    return results


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("binary", type=Path, nargs="?", default=Path("bin/noir"))
    print(json.dumps(evaluate(parser.parse_args().binary.resolve()), indent=2))
