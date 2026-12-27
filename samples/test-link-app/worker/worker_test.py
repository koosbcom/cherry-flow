"""Tests for the orders worker with an in-memory table and a fake payments call. No AWS, no network.

Run from this folder: python3 -m unittest -v worker_test
"""

import io
import json
import os
import email.message
import unittest
import urllib.error
import urllib.request
import urllib.response
from unittest import mock

import handler


class FakeTransport(urllib.request.BaseHandler):
    """Stands in for the network under urllib's real opener: answers each request from a list, in order."""

    handler_order = 100  # Before urllib's own HTTP(S) handlers, so nothing leaves the process.

    def __init__(self, *replies):
        self.replies, self.requests = list(replies), []

    def _answer(self, request):
        self.requests.append((request.get_method(), request.full_url))
        status, headers, body = self.replies.pop(0)
        message = email.message.Message()
        for key, value in headers.items():
            message[key] = value
        reply = urllib.response.addinfourl(io.BytesIO(body), message, request.full_url, status)
        reply.msg = "Found" if status == 302 else "OK"  # http.client responses carry a reason; urllib reads it.
        return reply

    http_open = https_open = _answer


REDIRECT = (302, {"Location": "https://elsewhere.test/approve"}, b"")


class Reply:
    def __init__(self, status, data):
        self.status, self.data = status, data

    def read(self):
        return self.data

    def __enter__(self):
        return self

    def __exit__(self, *exc):
        return False


class FakeTable:
    """Stands in for a boto3 DynamoDB Table: keeps items by pk."""

    def __init__(self, fail=False):
        self.items = {}
        self.fail = fail

    def put_item(self, Item):  # noqa: N803 - boto3's argument name
        if self.fail:
            raise RuntimeError("table is down")
        self.items[Item["pk"]] = dict(Item)
        return {}


class FakePay:
    def __init__(self, answer=None, error=None):
        self.calls = []
        self.answer = answer if answer is not None else {"status": "approved", "payment_id": "pay_test01"}
        self.error = error

    def __call__(self, order_id, amount_cents):
        self.calls.append((order_id, amount_cents))
        if self.error:
            raise self.error
        return self.answer


def order(order_id="o-1", **extra):
    body = {
        "order_id": order_id, "harvest_id": "h-alface", "customer": "Vizinha do 12",
        "quantity": 2, "total_cents": 900, "created_at": "2026-12-26T12:00:00Z",
    }
    body.update(extra)
    return body


def event(*bodies):
    return {"Records": [
        {"messageId": f"m-{i}", "body": b if isinstance(b, str) else json.dumps(b)} for i, b in enumerate(bodies)
    ]}


class WorkerTests(unittest.TestCase):
    def setUp(self):
        # The handler keeps its clients between invocations, as a warm Lambda does; each test starts cold.
        handler._deps.clear()

    def test_writes_the_order_and_calls_the_fake_external(self):
        table, pay = FakeTable(), FakePay()
        result = handler.process(event(order()), table, pay)
        self.assertEqual(result, {"batchItemFailures": []})
        self.assertEqual(pay.calls, [("o-1", 900)])
        item = table.items["order#o-1"]
        self.assertEqual(item["status"], "paid")
        self.assertEqual(item["payment"], {"status": "approved", "payment_id": "pay_test01"})
        self.assertEqual(item["harvest_id"], "h-alface")
        self.assertEqual(item["quantity"], 2)
        self.assertEqual(item["total_cents"], 900)

    def test_a_declined_payment_is_written_as_declined(self):
        table = FakeTable()
        pay = FakePay(answer={"status": "declined", "reason": "amount_out_of_range"})
        self.assertEqual(handler.process(event(order()), table, pay), {"batchItemFailures": []})
        self.assertEqual(table.items["order#o-1"]["status"], "payment_declined")

    def test_an_external_failure_retries_the_message_and_writes_nothing(self):
        table, pay = FakeTable(), FakePay(error=TimeoutError("timed out"))
        result = handler.process(event(order(), order("o-2")), table, pay)
        self.assertEqual(result, {"batchItemFailures": [{"itemIdentifier": "m-0"}, {"itemIdentifier": "m-1"}]})
        self.assertEqual(table.items, {})

    def test_a_table_failure_retries_only_that_message(self):
        pay = FakePay()
        result = handler.process(event(order()), FakeTable(fail=True), pay)
        self.assertEqual(result, {"batchItemFailures": [{"itemIdentifier": "m-0"}]})

    def test_a_malformed_message_is_dropped_and_the_rest_still_run(self):
        table, pay = FakeTable(), FakePay()
        result = handler.process(event("not json", {"order_id": "o-x"}, order("o-3")), table, pay)
        self.assertEqual(result, {"batchItemFailures": []})
        self.assertEqual(list(table.items), ["order#o-3"])
        self.assertEqual(pay.calls, [("o-3", 900)])

    def test_the_same_message_twice_leaves_one_item(self):
        table, pay = FakeTable(), FakePay()
        handler.process(event(order()), table, pay)
        handler.process(event(order()), table, pay)
        self.assertEqual(list(table.items), ["order#o-1"])
        self.assertEqual(table.items["order#o-1"]["status"], "paid")

    def test_http_pay_posts_json_to_the_fake_external(self):
        seen = {}

        class Reply:
            status = 200

            def read(self):
                return b'{"status": "approved", "payment_id": "pay_abc"}'

            def __enter__(self):
                return self

            def __exit__(self, *exc):
                return False

        def opener(request, timeout):
            seen["url"], seen["method"], seen["timeout"] = request.full_url, request.get_method(), timeout
            seen["body"] = json.loads(request.data)
            return Reply()

        pay = handler.http_pay("https://example.test/", opener=opener)
        self.assertEqual(pay("o-1", 900), {"status": "approved", "payment_id": "pay_abc"})
        self.assertEqual(seen["url"], "https://example.test/fake-external/payments")
        self.assertEqual(seen["method"], "POST")
        self.assertEqual(seen["body"], {"order_id": "o-1", "amount_cents": 900})
        self.assertLessEqual(seen["timeout"], 10)

    def test_handler_reads_its_dependencies_from_the_environment(self):
        table, pay = FakeTable(), FakePay()
        made = {}

        def make_table(name):
            made["table"] = name
            return table

        def make_pay(url):
            made["url"] = url
            return pay

        env = {"TABLE_NAME": "horta-orders", "FAKE_EXTERNAL_URL": "https://example.test"}
        with mock.patch.dict(os.environ, env), \
                mock.patch.object(handler, "make_table", make_table), \
                mock.patch.object(handler, "make_pay", make_pay):
            result = handler.handler(event(order()), None)
        self.assertEqual(result, {"batchItemFailures": []})
        self.assertEqual(made, {"table": "horta-orders", "url": "https://example.test"})
        self.assertIn("order#o-1", table.items)

    def test_a_health_probe_builds_the_dependencies_and_writes_nothing(self):
        table, pay = FakeTable(), FakePay()
        env = {"TABLE_NAME": "horta-orders", "FAKE_EXTERNAL_URL": "https://example.test"}
        with mock.patch.dict(os.environ, env), \
                mock.patch.object(handler, "make_table", lambda name: table), \
                mock.patch.object(handler, "make_pay", lambda url: pay):
            self.assertEqual(handler.handler({"healthcheck": True}, None), {"ok": True})
        self.assertEqual((table.items, pay.calls), ({}, []))

    def test_a_fake_external_url_that_is_not_http_is_refused(self):
        bad = ("not-a-url", "ftp://example.test", "https://", "file:///etc/hosts", "http:///x",
               "https://example.test/fake-external/health#preview", "https://example.test?x=1",
               "https://example.test/base/?x=1", "https://example.test/#")
        for url in bad:
            with self.assertRaisesRegex(ValueError, "FAKE_EXTERNAL_URL", msg=url):
                handler.http_pay(url)

    def test_the_route_is_added_after_the_path_without_its_trailing_slash(self):
        for base, expected in (
            ("http://example.test:8080", "http://example.test:8080/fake-external/payments"),
            ("https://example.test/", "https://example.test/fake-external/payments"),
            ("https://example.test/base//", "https://example.test/base/fake-external/payments"),
        ):
            seen = {}

            def opener(request, timeout, seen=seen):
                seen["url"] = request.full_url
                return Reply(200, b'{"status": "approved", "payment_id": "pay_a"}')

            handler.http_pay(base, opener=opener)("o-1", 1)
            self.assertEqual(seen["url"], expected)

    def test_a_non_2xx_reply_from_the_fake_external_is_a_failure(self):
        for status in (301, 404, 500):
            pay = handler.http_pay("https://example.test", opener=lambda request, timeout, s=status: Reply(s, b"{}"))
            with self.assertRaisesRegex(RuntimeError, f"fake external answered {status}"):
                pay("o-1", 900)
            table = FakeTable()
            result = handler.process(event(order()), table, pay)
            self.assertEqual(result, {"batchItemFailures": [{"itemIdentifier": "m-0"}]})
            self.assertEqual(table.items, {})

    def test_the_fake_transport_does_follow_a_redirect_in_a_default_opener(self):
        # Proves the fake below reaches urllib's redirect handling, so the next test means something.
        transport = FakeTransport(REDIRECT, (200, {}, b'{"status": "approved"}'))
        urllib.request.build_opener(transport).open("https://example.test/x", timeout=1).read()
        self.assertEqual(len(transport.requests), 2)

    def test_a_redirect_from_the_fake_external_is_not_followed(self):
        approved = (200, {}, b'{"status": "approved", "payment_id": "pay_r"}')
        transport = FakeTransport(REDIRECT, approved)
        pay = handler.http_pay("https://example.test", opener=handler.no_redirect_opener(transport))
        table = FakeTable()
        result = handler.process(event(order()), table, pay)
        self.assertEqual(result, {"batchItemFailures": [{"itemIdentifier": "m-0"}]})
        self.assertEqual(table.items, {})
        self.assertEqual(transport.requests, [("POST", "https://example.test/fake-external/payments")])

    def test_the_default_opener_refuses_redirects(self):
        transport = FakeTransport(REDIRECT, (200, {}, b'{"status": "approved", "payment_id": "pay_r"}'))
        real = handler.no_redirect_opener
        with mock.patch.object(handler, "no_redirect_opener", lambda: real(transport)):
            pay = handler.http_pay("https://example.test")
        with self.assertRaises(urllib.error.HTTPError):
            pay("o-1", 900)
        self.assertEqual(len(transport.requests), 1)

    def test_an_http_error_from_urlopen_is_a_failure_too(self):
        def opener(request, timeout):
            raise urllib.error.HTTPError(request.full_url, 503, "down", {}, io.BytesIO(b""))

        table = FakeTable()
        result = handler.process(event(order()), table, handler.http_pay("https://example.test", opener=opener))
        self.assertEqual((result, table.items), ({"batchItemFailures": [{"itemIdentifier": "m-0"}]}, {}))

    def test_a_health_probe_reports_a_bad_fake_external_url(self):
        for url in ("not-a-url", "https://example.test/fake-external/health#preview", "https://example.test/?x=1"):
            handler._deps.clear()
            env = {"TABLE_NAME": "horta-orders", "FAKE_EXTERNAL_URL": url}
            with mock.patch.dict(os.environ, env), mock.patch.object(handler, "make_table", lambda name: FakeTable()):
                reply = handler.handler({"healthcheck": True}, None)
            self.assertEqual(reply["ok"], False, url)
            self.assertIn("ValueError: FAKE_EXTERNAL_URL", reply["error"])

    def test_a_health_probe_reports_a_missing_variable(self):
        with mock.patch.dict(os.environ, {"FAKE_EXTERNAL_URL": "https://example.test"}, clear=True):
            reply = handler.handler({"healthcheck": True}, None)
        self.assertEqual(reply, {"ok": False, "error": "RuntimeError: TABLE_NAME is not set"})


if __name__ == "__main__":
    unittest.main()
