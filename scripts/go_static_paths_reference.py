#!/usr/bin/env python3
"""Check static path values against an installed Go toolchain.

Build scripts/go_static_paths_reference.cr as bin/go_static_paths_reference,
then run this script with --go /path/to/go --probe bin/go_static_paths_reference.
Only standard library functions run. Unread values are counted separately.
"""

import argparse
import itertools
import json
from pathlib import Path
import subprocess
import tempfile


def expressions():
    cases = []
    flags = ["", "0", "-", "+", " ", "#"]
    widths = ["", "5", "05"]
    precisions = ["", ".0", ".2"]
    for value, verb, flag, width, precision in itertools.product(
        ["x", "é", "a\nb", "", "-x"], ["s", "v", "q", "x", "X"], flags, widths, precisions
    ):
        pattern = "%" + flag + width + precision + verb
        cases.append("fmt.Sprintf(" + json.dumps(pattern) + ", " + json.dumps(value, ensure_ascii=False) + ")")
    for value, verb, flag, width, precision in itertools.product(
        ["0", "1", "-42", "0x10", "010", "1_000"], ["v", "d", "x", "X", "b", "o", "O", "c"], flags, widths, precisions
    ):
        pattern = "%" + flag + width + precision + verb
        cases.append("fmt.Sprintf(" + json.dumps(pattern) + ", " + value + ")")
    for value, operation in itertools.product(
        ["", "/", "///", "a", "a/", "/a//b", "/a/../../b", ".", "..", "../a/..", "é/a.界", "/a/.env", "a\\b/c"],
        ["Base", "Dir", "Ext", "Clean"],
    ):
        cases.append("path." + operation + "(" + json.dumps(value, ensure_ascii=False) + ")")
    for value, cutset, operation in itertools.product(
        ["abc", "éabcé", "", "\u0085 a\u00a0", "//a//"], ["", "é", "/", "ab"], ["Trim", "TrimLeft", "TrimRight"]
    ):
        cases.append("strings." + operation + "(" + json.dumps(value, ensure_ascii=False) + ", " + json.dumps(cutset, ensure_ascii=False) + ")")
    for value, old, replacement, count in itertools.product(
        ["abc", "éabcé", "", "aaaa"], ["", "a", "é"], ["", "x", "/"], [-1, 0, 1, 2]
    ):
        arguments = [json.dumps(value, ensure_ascii=False), json.dumps(old, ensure_ascii=False), json.dumps(replacement), str(count)]
        cases.append("strings.Replace(" + ", ".join(arguments) + ")")
    return cases


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--go", required=True, help="Go compiler executable")
    parser.add_argument("--probe", required=True, type=Path, help="Compiled Crystal reference probe")
    args = parser.parse_args()
    go = str(Path(args.go).resolve())
    probe = str(args.probe.resolve())
    version = subprocess.run([go, "version"], check=True, capture_output=True, text=True)
    print(version.stdout.strip(), flush=True)
    cases = expressions()
    imports = '"fmt"; "path"; "strings"; "encoding/json"; "os"'
    source = "package main\nimport (" + imports + ")\nfunc main(){ values:=[]string{\n"
    source += "".join(expression + ",\n" for expression in cases)
    source += "}\njson.NewEncoder(os.Stdout).Encode(values)\n}\n"
    scratch = Path(__file__).resolve().parent.parent / "tmp"
    scratch.mkdir(exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="go-static-reference-", dir=scratch) as directory:
        directory = Path(directory)
        program = directory / "reference.go"
        program.write_text(source, encoding="utf-8")
        reference = subprocess.run([go, "run", str(program)], check=True, capture_output=True, text=True)
        expected = json.loads(reference.stdout)
        if len(expected) != len(cases) or not all(isinstance(value, str) for value in expected):
            raise ValueError("Go reference returned an incomplete result")
        dataset = directory / "cases.json"
        dataset.write_text(json.dumps([
            {"expression": expression, "expected": value} for expression, value in zip(cases, expected)
        ], ensure_ascii=False), encoding="utf-8")
        return subprocess.run([probe, str(dataset)], check=False).returncode


if __name__ == "__main__":
    raise SystemExit(main())
