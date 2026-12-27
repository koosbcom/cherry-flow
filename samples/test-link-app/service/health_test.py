"""Tests for /api/health with fake AWS clients, a fake cache and a fake HTTP call. No AWS, no network.

Run from this folder: python3 -m unittest -v health_test
"""

import json
import unittest

import health

ENV = {
    "WEB_FUNCTION_NAME": "horta-web-fn",
    "WORKER_FUNCTION_NAME": "horta-worker",
    "QUEUE_URL": "https://sqs.example.test/000000000000/orders",
    "TABLE_NAME": "horta",
    "BUCKET_NAME": "horta-files",
    "FAKE_EXTERNAL_URL": "https://example.test/",
}


class FakePayload:
    def __init__(self, data):
        self.data = data

    def read(self):
        return self.data


class FakeLambda:
    """Answers invoke like Lambda: each function's reply is set per test."""

    def __init__(self, replies=None):
        self.replies = replies or {}
        self.asked = []

    def invoke(self, FunctionName, InvocationType, Payload):  # noqa: N803 - boto3's argument names
        self.asked.append((FunctionName, InvocationType, json.loads(Payload)))
        reply = self.replies.get(FunctionName, {"ok": True})
        if isinstance(reply, Exception):
            raise reply
        if isinstance(reply, tuple):  # (FunctionError, payload)
            return {"StatusCode": 200, "FunctionError": reply[0], "Payload": FakePayload(json.dumps(reply[1]).encode())}
        return {"StatusCode": 200, "Payload": FakePayload(json.dumps(reply).encode())}


class FakeSqs:
    def __init__(self, error=None):
        self.error = error

    def get_queue_attributes(self, QueueUrl, AttributeNames):  # noqa: N803
        if self.error:
            raise self.error
        return {"Attributes": {"QueueArn": "arn:aws:sqs:xx-test-1:000000000000:orders"}}


class FakeDynamo:
    def describe_table(self, TableName):  # noqa: N803
        return {"Table": {"TableName": TableName, "TableStatus": "ACTIVE"}}


class FakeS3:
    def head_bucket(self, Bucket):  # noqa: N803
        return {}


class FakeCache:
    def __init__(self, error=None):
        self.error = error

    def ping(self):
        if self.error:
            raise self.error
        return True


def fake_get(url):
    if url == "https://example.test/fake-external/health":
        return 200, b'{"status": "ok"}'
    return 404, b"{}"


def checks(env=None, **overrides):
    parts = {
        "lambda_client": FakeLambda(), "sqs": FakeSqs(), "dynamodb": FakeDynamo(), "s3": FakeS3(),
        "cache": FakeCache(), "http_get": fake_get,
    }
    parts.update(overrides)
    return health.build_checks(ENV if env is None else env, **parts)


class HealthTests(unittest.TestCase):
    def test_reports_all_eight_components_ok(self):
        code, body = health.report(checks())
        self.assertEqual(code, 200)
        self.assertEqual(body, {name: "ok" for name in (
            "web", "service", "function", "queue", "database", "cache", "storage", "external")})
        self.assertEqual(tuple(body), health.COMPONENTS)

    def test_a_failing_component_shows_its_error_and_the_rest_stay_ok(self):
        code, body = health.report(checks(sqs=FakeSqs(error=RuntimeError("queue does not exist"))))
        self.assertEqual(code, 503)
        self.assertEqual(body["queue"], "RuntimeError: queue does not exist")
        self.assertEqual([k for k, v in body.items() if v != "ok"], ["queue"])

    def test_a_cache_timeout_is_reported_as_an_error(self):
        _, body = health.report(checks(cache=FakeCache(error=TimeoutError("timed out"))))
        self.assertEqual(body["cache"], "TimeoutError: timed out")

    def test_web_and_function_are_probed_by_invoking_them(self):
        lam = FakeLambda()
        health.report(checks(lambda_client=lam))
        self.assertCountEqual(lam.asked, [
            ("horta-web-fn", "RequestResponse", {"healthcheck": True}),
            ("horta-worker", "RequestResponse", {"healthcheck": True}),
        ])

    def test_a_web_fn_that_cannot_serve_the_page_is_an_error(self):
        lam = FakeLambda({"horta-web-fn": {"ok": False, "error": "FileNotFoundError: index.html"}})
        code, body = health.report(checks(lambda_client=lam))
        self.assertEqual(code, 503)
        self.assertEqual(body["web"], "RuntimeError: horta-web-fn: FileNotFoundError: index.html")
        self.assertEqual(body["function"], "ok")

    def test_a_worker_that_crashes_is_an_error(self):
        crash = ("Unhandled", {"errorType": "ImportError", "errorMessage": "No module named 'handler'"})
        _, body = health.report(checks(lambda_client=FakeLambda({"horta-worker": crash})))
        self.assertEqual(body["function"], "RuntimeError: horta-worker: ImportError: No module named 'handler'")
        self.assertEqual(body["web"], "ok")

    def test_a_probe_reply_that_is_not_ok_json_is_an_error(self):
        _, body = health.report(checks(lambda_client=FakeLambda({"horta-worker": "hello"})))
        self.assertEqual(body["function"], "RuntimeError: horta-worker: unexpected reply")

    def test_an_external_that_answers_500_is_an_error(self):
        _, body = health.report(checks(http_get=lambda url: (500, b"boom")))
        self.assertEqual(body["external"], "RuntimeError: fake external answered 500")

    def test_an_external_url_with_a_query_or_fragment_is_an_error(self):
        asked = []

        def get(url):
            asked.append(url)
            return 200, b'{"status": "ok"}'

        for url in ("https://example.test/fake-external/health#preview", "https://example.test/?x=1", "not-a-url"):
            env = dict(ENV, FAKE_EXTERNAL_URL=url)
            code, body = health.report(checks(env=env, http_get=get))
            self.assertEqual(code, 503, url)
            self.assertRegex(body["external"], r"^ValueError: FAKE_EXTERNAL_URL ", url)
        self.assertEqual(asked, [])

    def test_the_external_health_route_keeps_the_base_path(self):
        asked = []

        def get(url):
            asked.append(url)
            return 200, b'{"status": "ok"}'

        health.report(checks(env=dict(ENV, FAKE_EXTERNAL_URL="https://example.test/base//"), http_get=get))
        self.assertEqual(asked, ["https://example.test/base/fake-external/health"])

    def test_an_external_redirect_is_an_error(self):
        _, body = health.report(checks(http_get=lambda url: (302, b"")))
        self.assertEqual(body["external"], "RuntimeError: fake external answered 302")

    def test_a_missing_variable_names_the_variable(self):
        env = dict(ENV)
        del env["TABLE_NAME"]
        _, body = health.report(checks(env=env))
        self.assertEqual(body["database"], "RuntimeError: TABLE_NAME is not set")
        self.assertEqual(body["queue"], "ok")

    def test_a_missing_check_is_an_error_not_a_crash(self):
        code, body = health.report({"service": lambda: None})
        self.assertEqual(code, 503)
        self.assertEqual(body["service"], "ok")
        self.assertEqual(body["web"], "error: no check")
        self.assertEqual(len(body), 8)

    def test_the_report_is_json(self):
        _, body = health.report(checks(sqs=FakeSqs(error=ValueError("bad \"url\""))))
        self.assertEqual(json.loads(json.dumps(body))["queue"], 'ValueError: bad "url"')


if __name__ == "__main__":
    unittest.main()
