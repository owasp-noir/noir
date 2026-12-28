"""Compare Noir request fields with encoded schemas from local Effect 3 and 4 installations."""

import argparse
import json
from pathlib import Path
import subprocess
from tempfile import TemporaryDirectory


def contract(version, bindings=False):
    package = "@effect/platform" if version == 3 else "effect/http-api"
    lines = [f"import {{ HttpApiEndpoint as E }} from '{package}'"]
    constructor = "S.Struct"
    if bindings:
        constructor = "record"
        lines.append("import { Schema as S } from 'effect'")
        if version == 3:
            lines.append("import { Struct as record, fromKey as wire } from 'effect/Schema'")
            lines.append("const alpha = wire('alpha')")
        else:
            lines.append("import { Struct as record, encodeKeys as encode } from 'effect/Schema'")
            lines.append("import { pick as keep, omit as drop } from 'effect/Struct'")
    else:
        lines.append("import { Schema as S, Struct } from 'effect'")
    # Keep one ordinary constructor so a missed projection can produce
    # extra fields independently of a missed named constructor.
    fields = "{ a: S.String, b: S.String, c: S.String, d: S.String }"
    lines.append(f"const Base = S.Struct({fields})")
    if version == 3:
        step = "alpha" if bindings else "S.fromKey('alpha')"
        rename = "wire" if bindings else "S.fromKey"
        lines.append(
            f"const Coded = {constructor}({{ ...Base.fields, "
            f"a: S.propertySignature(S.String).pipe({step}), "
            f"c: {rename}(S.propertySignature(S.String), 'charlie') }})"
        )
    else:
        lines.append("const names = { a: 'alpha', c: 'charlie' }")
        if bindings:
            lines.append(f"const Named = {constructor}({fields})")
            lines.append("const rename = encode(names)")
    calls = []
    for operation in ("pick", "omit"):
        for mask in range(16):
            keys = ", ".join(f"'{key}'" for i, key in enumerate("abcd") if mask & (1 << i))
            if version == 4 and bindings:
                select = "keep" if operation == "pick" else "drop"
                lines.append(f"const {operation}{mask} = {select}([{keys}])")
            for encoded in (False, True):
                label = f"v{version}_{operation}_{mask}_{int(encoded)}"
                start = f"  E.post('{label}', '/{label}'"
                if version == 3:
                    base = "Coded" if encoded else "Base"
                    schema = f"{base}.{operation}({keys})"
                    calls.append(f"{start}).setPayload({schema}).setHeaders({schema}).setUrlParams({schema}),")
                else:
                    selector = f"{operation}{mask}" if bindings else f"Struct.{operation}([{keys}])"
                    base = "Named" if bindings and not encoded else "Base"
                    schema = f"{base}.mapFields({selector})"
                    if encoded:
                        schema += ".pipe(rename)" if bindings else ".pipe(S.encodeKeys(names))"
                    calls.append(f"{start}, {{ payload: {schema}, headers: {schema}, query: {schema} }}),")
    return "\n".join([*lines, "export const endpoints = [", *calls, "]", ""])


# Only the generated module is evaluated. Inspect each endpoint after
# construction so the reference follows the actual encoding of its inputs.
REFERENCE = """
import { Schema } from 'effect'
import { endpoints } from './sample.mjs'
const v3 = process.argv[1] === "3"
const rows = endpoints.map(endpoint => {
  const inputs = v3 ? {
    json: endpoint.payloadSchema.value,
    query: endpoint.urlParamsSchema.value,
    header: endpoint.headersSchema.value
  } : {
    json: endpoint.payload.get('application/json').schemas[0],
    query: endpoint.query,
    header: endpoint.headers
  }
  const params = []
  for (const [location, schema] of Object.entries(inputs)) {
    const encoded = v3 ? Schema.encodedSchema(schema) : Schema.toEncoded(schema)
    for (const field of encoded.ast.propertySignatures) params.push([field.name, location])
  }
  return { method: endpoint.method, url: endpoint.path, params }
})
console.log(JSON.stringify(rows))
"""


def compare(noir, version, project, bindings=False):
    with TemporaryDirectory(dir=project.resolve(), prefix="effect-fields-") as folder:
        (Path(folder) / "sample.mjs").write_text(contract(version, bindings), encoding="utf-8")
        raw = subprocess.check_output(
            ["node", "--input-type=module", "-e", REFERENCE, str(version)], cwd=folder
        )
        reference = json.loads(raw)
        report = subprocess.check_output([noir, "scan", folder, "-f", "json", "--no-log"])
        endpoints = json.loads(report)["endpoints"]
    routes = {(row["method"], row["url"]) for row in reference}
    if len(routes) != 64 or len(endpoints) != 64 or routes != {(e["method"], e["url"]) for e in endpoints}:
        raise ValueError(f"Effect {version} route mismatch, including routes with no fields")
    expected = {(row["method"], row["url"], *field) for row in reference for field in row["params"]}
    if not expected:
        raise ValueError("Empty runtime reference")
    actual = {
        (e["method"], e["url"], field["name"], field["param_type"])
        for e in endpoints for field in e["params"]
    }
    return {
        "effect": version, "routes": len(routes), "tp": len(actual & expected),
        "fp": len(actual - expected), "fn": len(expected - actual),
        "unexpected": sorted(actual - expected)[:5], "missing": sorted(expected - actual)[:5],
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--v3", type=Path, required=True, help="Node project with @effect/platform")
    parser.add_argument("--v4", type=Path, required=True, help="Node project with effect/http-api")
    parser.add_argument("--noir", type=Path, default=Path(__file__).resolve().parents[1] / "bin/noir")
    parser.add_argument("--bindings", action="store_true", help="Use named imports and saved transformations")
    args = parser.parse_args()
    rows = [compare(args.noir.resolve(), v, root, args.bindings) for v, root in [(3, args.v3), (4, args.v4)]]
    print(json.dumps(rows, indent=2))
    return int(any(row["fp"] or row["fn"] for row in rows))


if __name__ == "__main__":
    raise SystemExit(main())
