"""Offline checks for the Go example and memory comparison scripts."""
from contextlib import redirect_stdout
import io
import json
from subprocess import Popen
import sys
import unittest
from unittest.mock import patch

from scripts import check_go_examples as examples, go_scan_memory as memory


def row(url="/a", *params, method="GET"):
    return {"method": method, "url": url, "params": [
        {"name": name, "param_type": source} for source, name in params
    ]}


def report(*rows):
    return {"schema_version": 1, "errors": [], "endpoints": list(rows)}


def compare(labels, result):
    with patch.object(examples.subprocess, "check_output", return_value=json.dumps(result)):
        with redirect_stdout(io.StringIO()):
            return examples.compare("unused", "case", labels)


Q = ("query", "id")
H = ("header", "id")
A = "GET /a query:id"


class ExampleScores(unittest.TestCase):
    def test_matched_routes(self):
        # Expected routes and inputs, extra/missing routes, extra/missing inputs.
        cases = [
            ("exact", [A], [row("/a", Q)], [1, 1, 0, 0, 0, 0]),
            ("empty inputs", ["GET /a"], [row()], [1, 0, 0, 0, 0, 0]),
            ("order", [A + " header:id"], [row("/a", H, Q)], [1, 2, 0, 0, 0, 0]),
            ("missing", [A], [row()], [1, 1, 0, 0, 0, 1]),
            ("extra", [A], [row("/a", Q, H)], [1, 1, 0, 0, 1, 0]),
            ("source", [A], [row("/a", H)], [1, 1, 0, 0, 1, 1]),
            ("name", [A], [row("/a", ("query", "ID"))], [1, 1, 0, 0, 1, 1]),
            ("colon", ["GET /a json:a:b"], [row("/a", ("json", "a:b"))], [1, 1, 0, 0, 0, 0]),
            ("repeated read", [A], [row("/a", Q, Q)], [1, 1, 0, 0, 0, 0]),
            ("two methods", [A, "POST /a"], [row(method="POST"), row("/a", Q)], [2, 1, 0, 0, 0, 0]),
            ("wrong owner", [A, "GET /b"], [row(), row("/b", Q)], [2, 1, 0, 0, 1, 1]),
            ("two missing", [A + " header:id"], [row()], [1, 2, 0, 0, 0, 2]),
        ]
        for name, labels, rows, expected in cases:
            with self.subTest(name):
                counts = compare(labels, report(*rows))
                self.assertEqual(counts[:6], expected)
                self.assertEqual(counts[6:], expected[4:])

    def test_unmatched_routes(self):
        cases = [
            ("missing", [A], [], [1, 1, 0, 1, 0, 0, 0, 1]),
            ("extra", ["GET /a"], [row(), row("/b", Q)], [1, 0, 1, 0, 0, 0, 1, 0]),
            ("verb", [A], [row("/a", Q, method="POST")], [1, 1, 1, 1, 0, 0, 1, 1]),
            ("slash", [A], [row("/a/", Q)], [1, 1, 1, 1, 0, 0, 1, 1]),
            ("no inputs", ["GET /b"], [row()], [1, 0, 1, 1, 0, 0, 0, 0]),
            ("multiple", [A + " header:id"], [row("/b", H)], [1, 2, 1, 1, 0, 0, 1, 2]),
            ("mixed", [A, "GET /b header:id"], [row("/a", H), row("/c", Q, H)], [2, 2, 1, 1, 1, 1, 3, 2]),
            ("repeated read", [A], [row("/b", H, H)], [1, 1, 1, 1, 0, 0, 1, 1]),
        ]
        for name, labels, rows, expected in cases:
            with self.subTest(name):
                self.assertEqual(compare(labels, report(*rows)), expected)

    def test_invalid_labels(self):
        for labels in ([], [A, A], [A, "GET /a"], [A + " query:id"], ["GET"], ["GET /a id"],
                       ["GET /a :id"], ["GET /a query:"]):
            with self.subTest(labels), self.assertRaisesRegex(ValueError, "case"):
                compare(labels, report(row()))

    def test_duplicate_result(self):
        with self.assertRaisesRegex(ValueError, "case"):
            compare([A], report(row(), row("/a", Q)))


BAD_REPORTS = {
    "unversioned": {"errors": [], "endpoints": []},
    "boolean version": dict(report(), schema_version=True),
    "invalid endpoint": report(None),
    "no error status": {"schema_version": 1, "endpoints": []},
    "null errors": dict(report(), errors=None),
    "object errors": dict(report(), errors={}),
    "partial output": dict(report(row()), errors=[{"message": "partial"}]),
    "new version": dict(report(), schema_version=2),
    "no endpoints": {"schema_version": 1, "errors": []},
    "object endpoints": dict(report(), endpoints={}),
    "invalid method": report(dict(row(), method=1)),
    "invalid url": report(dict(row(), url=None)),
    "absent params": report({"method": "GET", "url": "/a"}),
    "object params": report(dict(row(), params={})),
    "invalid name": report(row("/a", ("query", None))),
    "invalid source": report(row("/a", (False, "id"))),
}


class ReportIntegrity(unittest.TestCase):
    def test_incomplete_scores(self):
        for name, result in BAD_REPORTS.items():
            with self.subTest(name), self.assertRaisesRegex(ValueError, "case"):
                compare(["GET /a"], result)

    @unittest.skipUnless(sys.platform.startswith("linux"), "requires wait4 and /proc")
    def test_memory_samples(self):
        # Exercise the real subprocess reader with a local JSON emitter.
        def sample(result):
            def emit(command, stdout):
                return Popen([sys.executable, "-c", "import sys; print(sys.argv[1])", json.dumps(result)], stdout=stdout)

            with patch.object(memory.subprocess, "Popen", emit):
                return memory.scan("unused", [])[0]

        for name, result in BAD_REPORTS.items():
            with self.subTest(name), self.assertRaises(ValueError):
                sample(result)
        self.assertEqual(sample(report(row("/a", Q, H, Q))),
                         [("GET", "/a", [("id", "header"), ("id", "query"), ("id", "query")])])


class BenchmarkPairs(unittest.TestCase):
    binaries = {"baseline": "old", "candidate": "new"}
    keys = [("GET", "/a", [])]

    def test_empty_reference(self):
        with patch.object(memory, "scan", return_value=([], {"ms": 1})), self.assertRaises(ValueError):
            memory.compare(self.binaries, "examples", [], None, 1)

    def test_warmup_and_sample_mismatches(self):
        good = self.keys, {"ms": 1}
        bad = [], {"ms": 1}
        for index, pair in [(1, "pair 0, candidate"), (3, "pair 1, baseline")]:
            with self.subTest(pair):
                with patch.object(memory, "scan", side_effect=[good] * index + [bad]):
                    with self.assertRaisesRegex(ValueError, pair):
                        memory.compare(self.binaries, "examples", [], None, 1)

    def test_alternation_and_medians(self):
        samples = [(self.keys, {"ms": n}) for n in (90, 80, 10, 20, 30, 50)]
        with patch.object(memory, "scan", side_effect=samples) as scan:
            result = memory.compare(self.binaries, "examples", [], None, 2)
        self.assertEqual([c.args[0] for c in scan.call_args_list], ["old", "new", "new", "old", "old", "new"])
        self.assertEqual(result["medians"], {"baseline": {"ms": 25}, "candidate": {"ms": 30}})


if __name__ == "__main__":
    unittest.main()
