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


class FakeLambda:
    def __init__(self, states=None):
        self.states = states or {}
        self.asked = []

    def get_function_configuration(self, FunctionName):  # noqa: N803 - boto3's argument name
        self.asked.append(FunctionName)
        return {"State": self.states.get(FunctionName, "Active")}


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

    def test_a_function_that_is_not_active_is_an_error(self):
        lam = FakeLambda(states={"horta-worker": "Failed"})
        _, body = health.report(checks(lambda_client=lam))
        self.assertEqual(body["function"], "RuntimeError: horta-worker is Failed")
        self.assertEqual(body["web"], "ok")
        self.assertCountEqual(lam.asked, ["horta-web-fn", "horta-worker"])

    def test_an_external_that_answers_500_is_an_error(self):
        _, body = health.report(checks(http_get=lambda url: (500, b"boom")))
        self.assertEqual(body["external"], "RuntimeError: fake external answered 500")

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
