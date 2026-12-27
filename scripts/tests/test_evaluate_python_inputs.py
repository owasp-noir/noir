import unittest

from scripts.evaluate_python_inputs import identities, labels, score


class PythonInputScores(unittest.TestCase):
    def test_omitted_is_not_empty(self):
        row = {"url": "/items", "method": "GET"}
        spec = {"counts": {"endpoints": 1}, "endpoints": [row]}
        self.assertIsNone(labels(spec))
        row["params"] = []
        self.assertEqual(labels(spec), [row])
        spec["counts"]["endpoints"] = 2
        self.assertIsNone(labels(spec))

    def test_type_and_method_are_distinct(self):
        params = [{"name": "id", "type": t} for t in ("query", "query", "header")]
        entries = [{"url": "/items", "method": m, "params": params} for m in ("GET", "POST")]
        routes, fields = identities(entries, "type")
        self.assertEqual(len(routes), 2)
        self.assertEqual(len(fields), 4)

    def test_missing_and_extra_fields(self):
        result = score(3, 1, 2)
        self.assertEqual(result["precision"], 0.75)
        self.assertEqual(result["recall"], 0.6)
        self.assertEqual(result["f1"], 0.666667)
        self.assertIsNone(score(0, 0, 0)["f1"])


if __name__ == "__main__":
    unittest.main()
