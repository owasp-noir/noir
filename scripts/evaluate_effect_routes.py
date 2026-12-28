"""Compare Noir method/path pairs with APIs constructed by local Effect 3 and 4 installations."""

import argparse
import json
from pathlib import Path
import subprocess
from tempfile import TemporaryDirectory


def contract(version, index):
    package = "@effect/platform" if version == 3 else "effect/http-api"
    calls = [
        "list('all', '/all')",
        "create('new', '/new')",
        "patch('modify', '/modify')",
        "E[method]('update', '/update')",
        "E.head('check', '/check')",
        "E.del('del', '/remove')" if version == 3 else "E.delete('del', '/remove')",
    ]
    if version == 4:
        calls.append("E.query('find', '/find')")
    lines = [
        "import { HttpApi as Api, HttpApiGroup as Group, HttpApiEndpoint as E }"
        f" from '{package}'",
        "const { get: list, post: create } = E",
        "const patch = E.make('PATCH')",
        "const method = 'put'",
        "function fake(list) { return list('fake', '/ghost') }",
    ]
    if version == 4 and index % 2:
        lines.extend([
            f"const first = [{', '.join(calls[:3])}]",
            f"const members = [...first, {', '.join(calls[3:])}]",
            "const group = Group.make('items').add(...members).prefix('/items')",
        ])
    else:
        chain = "".join(f".add({call})" for call in calls)
        lines.append(f"const group = Group.make('items'){chain}.prefix('/items')")
    lines.append(f"const part = Api.make('part').add(group).prefix('/part{index}')")
    mount = "Api.make('outer').addHttpApi(part)" if index % 3 else "part"
    lines.append(f"export const api = {mount}.prefix('/v{version}')")
    return "\n".join(lines) + "\n"


# Import only the generated examples. No project source is evaluated.
REFERENCE = """
const routes = []
for (let i = 0; i < Number(process.argv[1]); i++) {
  const { api } = await import(`./${i}.mjs`)
  for (const group of Object.values(api.groups)) {
    for (const endpoint of Object.values(group.endpoints)) {
      routes.push([endpoint.method, endpoint.path])
    }
  }
}
console.log(JSON.stringify(routes))
"""


def compare(noir, version, project, count):
    # Node resolves the installed packages from the parent project.
    with TemporaryDirectory(dir=project.resolve(), prefix="effect-fixtures-") as folder:
        for index in range(count):
            (Path(folder) / f"{index}.mjs").write_text(contract(version, index), encoding="utf-8")
        raw = subprocess.check_output(
            ["node", "--input-type=module", "-e", REFERENCE, str(count)], cwd=folder
        )
        expected = set(map(tuple, json.loads(raw)))
        report = subprocess.check_output([noir, "scan", folder, "-f", "json", "--no-log"])
        actual = {(e["method"], e["url"]) for e in json.loads(report)["endpoints"]}
    if not expected:
        raise ValueError("Empty runtime reference")
    return {
        "effect": version, "files": count, "tp": len(actual & expected),
        "fp": len(actual - expected), "fn": len(expected - actual),
        "unexpected": sorted(actual - expected)[:5],
        "missing": sorted(expected - actual)[:5],
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--v3", type=Path, required=True, help="Node project with @effect/platform")
    parser.add_argument("--v4", type=Path, required=True, help="Node project with effect/http-api")
    parser.add_argument("--noir", type=Path, default=Path(__file__).resolve().parents[1] / "bin/noir")
    parser.add_argument("--count", type=int, default=64, help="Generated files per version")
    args = parser.parse_args()
    if args.count < 1:
        parser.error("--count must be positive")
    rows = [compare(args.noir.resolve(), v, root, args.count) for v, root in [(3, args.v3), (4, args.v4)]]
    print(json.dumps(rows, indent=2))
    return int(any(row["fp"] or row["fn"] for row in rows))


if __name__ == "__main__":
    raise SystemExit(main())
