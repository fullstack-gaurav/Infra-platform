import unittest

from parse import as_jsonb, parse_kong_log, parse_kserve_event, should_skip_path


class ParseTests(unittest.TestCase):
    def test_skip_health(self) -> None:
        self.assertTrue(should_skip_path("/models/model-dummy/health"))
        self.assertFalse(should_skip_path("/models/model-dummy/predict"))

    def test_as_jsonb_object(self) -> None:
        self.assertEqual(as_jsonb('{"text":"hi"}'), {"text": "hi"})
        self.assertEqual(as_jsonb("not-json"), {"raw": "not-json"})

    def test_kong_skips_get(self) -> None:
        self.assertIsNone(parse_kong_log({"request": {"method": "GET", "uri": "/predict"}}))

    def test_kong_predict(self) -> None:
        row = parse_kong_log(
            {
                "model_name": "model-dummy",
                "model_type": "dummy",
                "request": {
                    "method": "POST",
                    "uri": "/models/model-dummy/predict",
                    "headers": {"x-kong-request-id": "abc"},
                },
                "response": {"status": 200},
                "latencies": {"request": 12},
                "request_body": '{"text":"hello"}',
                "response_body": '{"score":0.8}',
            }
        )
        assert row is not None
        self.assertEqual(row["model_name"], "model-dummy")
        self.assertEqual(row["request_id"], "abc")
        self.assertEqual(row["http_status"], 200)
        self.assertEqual(row["request_body"], {"text": "hello"})
        self.assertEqual(row["prediction"], {"score": 0.8})

    def test_kserve_request_and_response(self) -> None:
        req = parse_kserve_event(
            {"ce-type": "org.kubeflow.serving.inference.request", "ce-id": "1"},
            b'{"instances":[[0]]}',
            {"model_name": "risk-model-long-term", "model_type": "sklearn"},
        )
        assert req is not None
        self.assertEqual(req["model_name"], "risk-model-long-term")
        self.assertEqual(req["request_body"], {"instances": [[0]]})
        self.assertIsNone(req["prediction"])

        resp = parse_kserve_event(
            {"ce-type": "org.kubeflow.serving.inference.response", "ce-id": "1"},
            b'{"predictions":[0.4]}',
            {"model_name": "risk-model-long-term", "model_type": "sklearn"},
        )
        assert resp is not None
        self.assertEqual(resp["prediction"], {"predictions": [0.4]})
        self.assertIsNone(resp["request_body"])


if __name__ == "__main__":
    unittest.main()
