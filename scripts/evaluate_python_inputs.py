"""Score Python fixtures or compare a saved FastAPI scan with an OpenAPI contract. Requires PyYAML."""

import argparse
import json
from pathlib import Path
import subprocess

import yaml

ROOT = Path(__file__).resolve().parents[1] / "spec" / "functional_test"
CHALLENGES = {
    "fastapi_request_model_spec.yml",
    "fastapi_request_flow_spec.yml", "starlette_request_keys_spec.yml",
    "flask_computed_keys_spec.yml", "flask_key_updates_spec.yml",
    "flask_header_sources_spec.yml", "flask_helper_chains_spec.yml",
}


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


def compare_openapi(report, contract, prefix="/"):
    """Compare inline OpenAPI 3 parameters. Keep the reference outside the scan root."""
    if report.get("errors") or not str(contract.get("openapi", "")).startswith("3."):
        raise ValueError("Expected a successful scan and an OpenAPI 3 contract")
    locations = {"query", "header", "path", "cookie"}
    verbs = {"get", "post", "put", "patch", "delete", "head", "options", "trace"}
    expected, found = [], []
    for url, path in contract["paths"].items():
        if not url.startswith(prefix):
            continue
        if "$ref" in path:
            raise ValueError("Resolve path references before scoring")
        for verb, operation in path.items():
            if verb not in verbs:
                continue
            fields = path.get("parameters", []) + operation.get("parameters", [])
            if any("$ref" in field for field in fields):
                raise ValueError("Resolve parameter references before scoring")
            expected.append({"method": verb.upper(), "url": url, "params": fields})
    if not expected:
        raise ValueError("No operations under the selected prefix")
    for endpoint in report["endpoints"]:
        technology = endpoint["details"]["technology"]
        if technology in {"oas2", "oas3"}:
            raise ValueError("Use a source-only scan without OpenAPI input")
        url = endpoint["url"].replace("{*", "{")
        if technology == "python_fastapi" and url.startswith(prefix):
            params = [p for p in endpoint["params"] if p["param_type"] in locations]
            found.append({"method": endpoint["method"], "url": url, "params": params})
    results = {}
    for metric, want, got in zip(("routes", "fields"), identities(expected, "in"),
                                 identities(found, "param_type")):
        results[metric] = score(len(want & got), len(got - want), len(want - got))
        results[metric].update(extra=sorted(got - want), missing=sorted(want - got))
    return results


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
    parser.add_argument("--compare", nargs=2, type=Path, metavar=("REPORT", "OPENAPI"),
                        help="compare a saved source-only FastAPI JSON scan with a separate OpenAPI 3 file")
    parser.add_argument("--prefix", default="/", help="limit contract comparison to this path prefix")
    args = parser.parse_args()
    if args.compare:
        report, contract = args.compare
        results = compare_openapi(json.loads(report.read_text(encoding="utf-8")),
                                  yaml.safe_load(contract.read_text(encoding="utf-8")), args.prefix)
    else:
        results = evaluate(args.binary.resolve())
    print(json.dumps(results, indent=2))
