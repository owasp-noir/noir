"""Offline checks for the Go example and memory comparison scripts."""
from contextlib import redirect_stdout
import errno
import io
import json
from subprocess import CalledProcessError, Popen
import sys
from types import SimpleNamespace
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
    return compare_raw(labels, json.dumps(result))


def compare_raw(labels, raw):
    with patch.object(examples.subprocess, "check_output", return_value=raw):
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


def sample(raw, exit_code=0):
    # Exercise the real subprocess reader with a local JSON emitter.
    def emit(command, stdout):
        code = "import sys; print(sys.argv[1]); sys.exit(int(sys.argv[2]))"
        return Popen([sys.executable, "-c", code, raw, str(exit_code)], stdout=stdout)

    with patch.object(memory.subprocess, "Popen", emit):
        return memory.scan("unused", [])


class ReportIntegrity(unittest.TestCase):
    def test_ambiguous_json(self):
        raw = json.dumps(report(row("/a", Q)))
        for key, value in (("errors", '[{"message":"partial"}]'), ("endpoints", "[]"),
                           ("method", '"POST"'), ("params", "[]"), ("name", '"other"'),
                           ("param_type", '"header"')):
            field = json.dumps(key) + ":"
            ambiguous = raw.replace(field, f"{field}{value},{field}", 1)
            with self.subTest(key), self.assertRaisesRegex(ValueError, "case.*duplicate.*" + key):
                compare_raw([A], ambiguous)

    def test_escaped_duplicate_key(self):
        raw = r'{"schema_version":1,"errors":[1],"error\u0073":[],"endpoints":[]}'
        with self.assertRaisesRegex(ValueError, "duplicate.*errors"):
            compare_raw([A], raw)

    def test_invalid_json(self):
        valid = json.dumps(report(row("/a", Q)))
        invalid = [valid[:-1]]  # truncated before the closing brace
        invalid.extend(valid[:-1] + ', "value": ' + n + '}' for n in ("NaN", "Infinity", "-Infinity"))
        for raw in invalid:
            with self.subTest(raw), self.assertRaisesRegex(ValueError, "case.*JSON"):
                compare_raw([A], raw)

    def test_incomplete_scores(self):
        for name, result in BAD_REPORTS.items():
            with self.subTest(name), self.assertRaisesRegex(ValueError, "case"):
                compare(["GET /a"], result)

    @unittest.skipUnless(sys.platform.startswith("linux"), "requires wait4 and /proc")
    def test_memory_samples(self):
        for name, result in BAD_REPORTS.items():
            with self.subTest(name), self.assertRaises(ValueError):
                sample(json.dumps(result))
        keys, _ = sample(json.dumps(report(row("/a", Q, H, Q))))
        self.assertEqual(keys, [("GET", "/a", [("id", "header"), ("id", "query"), ("id", "query")])])


@unittest.skipUnless(sys.platform.startswith("linux"), "requires wait4 and /proc")
class ProcessSamples(unittest.TestCase):
    def test_duplicate_errors(self):
        with self.assertRaisesRegex(ValueError, "unused.*duplicate.*errors"):
            sample('{"schema_version":1,"errors":[1],"errors":[],"endpoints":[]}')

    def test_failed_process(self):
        with self.assertRaises(CalledProcessError) as failure:
            sample("incomplete", 7)
        self.assertEqual(failure.exception.returncode, 7)

    def test_missing_rss(self):
        with patch.object(memory.Path, "read_text", return_value="Name: child"):
            _, stats = sample(json.dumps(report()))
        self.assertIsNone(stats["sampled_anon_kib"])

    def test_sampling(self):
        for readings, expected in [(["RssAnon: 0 kB"], 0),
                                   (["RssAnon: 28 kB", "RssAnon: 12 kB", FileNotFoundError()], 28),
                                   ([PermissionError(), ProcessLookupError()], None)]:
            with self.subTest(readings):
                process = SimpleNamespace(pid=77)
                waits = [(0, 0, None)] * len(readings) + [(77, 0, "usage")]
                denied = PermissionError(errno.EPERM, "pidfd unavailable")
                with patch.object(memory.os, "wait4", side_effect=waits), \
                        patch.object(memory.Path, "read_text", side_effect=readings), \
                        patch.object(memory.os, "pidfd_open", side_effect=denied, create=True), \
                        patch.object(memory.select, "poll") as poll:
                    self.assertEqual(memory.wait_with_rss(process), ("usage", expected))
                    poll.return_value.register.assert_not_called()
                    self.assertEqual(poll.return_value.poll.call_count, len(readings))
                    self.assertEqual(process.returncode, 0)

    def test_descriptor_exhaustion(self):
        failure = OSError(errno.EMFILE, "no more descriptors")
        with patch.object(memory.os, "pidfd_open", side_effect=failure, create=True):
            with self.assertRaises(OSError) as caught:
                memory.wait_with_rss(SimpleNamespace(pid=77))
        self.assertEqual(caught.exception.errno, errno.EMFILE)

    def test_exit_notification(self):
        process = SimpleNamespace(pid=77)
        waits = [(0, 0, None), (77, 9, "usage")]
        with patch.object(memory.os, "wait4", side_effect=waits), \
                patch.object(memory.Path, "read_text", return_value="RssAnon: 24 kB"), \
                patch.object(memory.os, "pidfd_open", return_value=42, create=True), \
                patch.object(memory.os, "close") as close, patch.object(memory.select, "poll") as poll:
            self.assertEqual(memory.wait_with_rss(process), ("usage", 24))
            poll.return_value.register.assert_called_once_with(42, memory.select.POLLIN)
            poll.return_value.poll.assert_called_once_with(10)
            close.assert_called_once_with(42)
            self.assertEqual(process.returncode, -9)


class BenchmarkPairs(unittest.TestCase):
    binaries = {"baseline": "old", "candidate": "new"}
    keys = [("GET", "/a", [])]

    def test_incomplete_memory_median(self):
        samples = [(self.keys, {"ms": n, "sampled_anon_kib": rss})
                   for n, rss in enumerate((5, 5, None, 10, 20, 10))]
        with patch.object(memory, "scan", side_effect=samples):
            result = memory.compare(self.binaries, "examples", [], None, 2)
        self.assertEqual(result["medians"]["candidate"], {"ms": 3.5, "sampled_anon_kib": None})
        self.assertEqual(result["medians"]["baseline"], {"ms": 3.5, "sampled_anon_kib": 15})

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
