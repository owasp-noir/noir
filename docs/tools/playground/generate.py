"""Capture the Playground with the local Noir binary, without running sample code."""

import argparse
import json
import os
from pathlib import Path
import subprocess
import tempfile

HERE = Path(__file__).resolve().parent
NOIR = HERE.parents[2] / "bin/noir"
DATA = HERE.parents[1] / "data/playground.json"
PROJECTS = [
    ("express/app.js", "Express", "JavaScript"),
    ("flask/app.py", "Flask", "Python"),
    ("gin/main.go", "Gin", "Go"),
]
FORMATS = [
    ("plain", "Plain", "plaintext"),
    ("json", "JSON", "json"),
    ("yaml", "YAML", "yaml"),
    ("oas3", "OpenAPI 3", "json"),
    ("curl", "cURL", "bash"),
]


def capture():
    def noir(*args):
        return subprocess.check_output([NOIR, *args], cwd=HERE, text=True, env=env).strip()

    with tempfile.TemporaryDirectory() as home:
        env = dict(os.environ, NOIR_HOME=home, NO_COLOR="1")
        data = {
            "version": noir("--version"),
            "formats": [{"id": key, "name": name, "syntax": syntax} for key, name, syntax in FORMATS],
            "projects": [],
        }
        for path, name, language in PROJECTS:
            project = path.split("/")[0]
            outputs = {}
            for key, _, _ in FORMATS:
                args = ["scan", project, "-f", key]
                if key == "plain":
                    args.extend(["--include", "path"])
                if key == "curl":
                    args.extend(["-u", "https://api.example"])
                result = noir(*args, "--no-log")
                if not result or "\033" in result or str(HERE) in result or home in result:
                    raise ValueError(f"Invalid output for {project} ({key})")
                if key in ("json", "oas3"):
                    result = json.dumps(json.loads(result), indent=2, ensure_ascii=False)
                outputs[key] = {"command": "noir " + " ".join(args), "text": result}

            report = json.loads(outputs["json"]["text"])
            endpoints = report["endpoints"]
            if not endpoints or report["errors"]:
                raise ValueError(f"Scan failed for {project}: {report['errors']}")
            data["projects"].append({
                "id": project, "name": name, "language": language, "path": path,
                "source": (HERE / path).read_text().rstrip(),
                "endpoints": len(endpoints),
                "params": sum(len(e["params"]) for e in endpoints),
                "outputs": outputs,
            })
        return json.dumps(data, indent=2, ensure_ascii=False) + "\n"


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--check", action="store_true", help="fail if the saved scans differ")
    args = parser.parse_args()
    snapshot = capture()
    if args.check:
        if DATA.read_text() != snapshot:
            raise SystemExit("Playground results are stale. Run just docs-playground.")
    else:
        DATA.write_text(snapshot)
