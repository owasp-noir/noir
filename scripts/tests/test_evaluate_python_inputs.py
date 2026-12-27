import unittest

from scripts.evaluate_python_inputs import compare_openapi, identities, labels, score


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


class FastAPIContractScores(unittest.TestCase):
    def setUp(self):
        self.operation = {"parameters": [{"name": "size", "in": "query"}]}
        self.contract = {"openapi": "3.1.0", "paths": {
            "/api/{key}": {"parameters": [{"name": "key", "in": "path"}], "get": self.operation},
            "/ui": {"get": {}},
        }}
        self.endpoint = {"url": "/api/{*key}", "method": "GET",
                         "details": {"technology": "python_fastapi"},
                         "params": [{"name": "key", "param_type": "path"},
                                    {"name": "size", "param_type": "query"},
                                    {"name": "ignored", "param_type": "json"}]}
        self.report = {"endpoints": [self.endpoint]}

    def test_prefix_wildcard_and_shared_parameters(self):
        result = compare_openapi(self.report, self.contract, "/api/")
        self.assertEqual(result["routes"]["tp"], 1)
        self.assertEqual(result["fields"]["tp"], 2)
        self.assertEqual(result["fields"]["fp"], 0)

    def test_wrong_location_costs_both_errors(self):
        self.operation["parameters"][0]["in"] = "cookie"
        result = compare_openapi(self.report, self.contract)
        self.assertEqual(result["fields"]["fp"], 1)
        self.assertEqual(result["fields"]["fn"], 1)
        self.assertEqual(result["routes"]["fn"], 1)

    def test_reference_input_is_not_scored_as_source(self):
        self.endpoint["details"]["technology"] = "oas3"
        with self.assertRaises(ValueError):
            compare_openapi(self.report, self.contract)

    def test_reject_unresolved_parameter_ref(self):
        self.operation["parameters"] = [{"$ref": "#/components/parameters/key"}]
        with self.assertRaises(ValueError):
            compare_openapi(self.report, self.contract)


if __name__ == "__main__":
    unittest.main()
