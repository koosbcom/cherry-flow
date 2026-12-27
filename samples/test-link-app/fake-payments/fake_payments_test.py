"""Tests for the fake payments Lambda with the network blocked: any socket use fails the test.

Run from this folder: python3 -m unittest -v fake_payments_test
"""

import base64
import json
import socket
import unittest
from unittest import mock

import handler


def blocked(*args, **kwargs):
    raise AssertionError("the fake external tried to use the network")


def url_event(method, path, body=None, b64=False):
    event = {"rawPath": path, "requestContext": {"http": {"method": method}}}
    if body is not None:
        text = json.dumps(body) if not isinstance(body, str) else body
        event["body"] = base64.b64encode(text.encode()).decode() if b64 else text
        event["isBase64Encoded"] = b64
    return event


class FakePaymentsTests(unittest.TestCase):
    def setUp(self):
        patches = [
            mock.patch.object(socket, "socket", blocked),
            mock.patch.object(socket, "create_connection", blocked),
            mock.patch.object(socket, "getaddrinfo", blocked),
        ]
        for patch in patches:
            patch.start()
            self.addCleanup(patch.stop)

    def call(self, event):
        reply = handler.handler(event, None)
        return reply["statusCode"], json.loads(reply["body"])

    def test_the_network_is_really_blocked_in_this_test(self):
        with self.assertRaises(AssertionError):
            socket.create_connection(("example.test", 443))

    def test_health_answers_ok(self):
        self.assertEqual(self.call(url_event("GET", "/fake-external/health")), (200, {"status": "ok"}))

    def test_approves_an_invented_payment(self):
        status, body = self.call(url_event("POST", "/fake-external/payments", {"order_id": "o-1", "amount_cents": 900}))
        self.assertEqual(status, 200)
        self.assertEqual(body["status"], "approved")
        self.assertRegex(body["payment_id"], r"^pay_[0-9a-f]{12}$")

    def test_the_same_order_gets_the_same_payment_id(self):
        event = url_event("POST", "/fake-external/payments", {"order_id": "o-1", "amount_cents": 900})
        self.assertEqual(self.call(event), self.call(event))

    def test_declines_an_amount_out_of_range(self):
        for amount in (0, -5, handler.MAX_CENTS + 1, "900", 9.5, True):
            _, body = self.call(url_event("POST", "/fake-external/payments", {"order_id": "o", "amount_cents": amount}))
            self.assertEqual(body, {"status": "declined", "reason": "amount_out_of_range"}, amount)

    def test_reads_a_base64_body_and_an_alb_event(self):
        status, body = self.call(url_event("POST", "/fake-external/payments", {"order_id": "o", "amount_cents": 1}, True))
        self.assertEqual((status, body["status"]), (200, "approved"))
        alb = {"httpMethod": "GET", "path": "/fake-external/health/"}
        self.assertEqual(self.call(alb), (200, {"status": "ok"}))

    def test_every_reply_has_the_alb_response_shape(self):
        events = [url_event("GET", "/fake-external/health"), {"httpMethod": "GET", "path": "/fake-external/health"},
                  url_event("POST", "/fake-external/payments", {"order_id": "o", "amount_cents": 1}),
                  url_event("POST", "/fake-external/payments", "bad"), url_event("GET", "/x"),
                  {"httpMethod": "POST", "path": "/fake-external/payments", "body": "bad"},
                  {"httpMethod": "GET", "path": "/fake-external/payments"}, {"httpMethod": "GET", "path": "/x"}]
        for event in events:
            reply = handler.handler(event, None)
            self.assertEqual(set(reply), {"statusCode", "headers", "body", "isBase64Encoded"}, event)
            self.assertIs(type(reply["statusCode"]), int)
            self.assertIsInstance(reply["headers"], dict)
            self.assertIsInstance(reply["body"], str)
            self.assertIs(reply["isBase64Encoded"], False)
            json.loads(reply["body"])

    def test_bad_requests(self):
        self.assertEqual(self.call(url_event("POST", "/fake-external/payments", "not json"))[0], 400)
        self.assertEqual(self.call(url_event("POST", "/fake-external/payments", {"amount_cents": 1}))[0], 400)
        self.assertEqual(self.call(url_event("POST", "/fake-external/payments"))[0], 400)
        self.assertEqual(self.call(url_event("GET", "/fake-external/payments"))[0], 405)
        self.assertEqual(self.call(url_event("GET", "/fake-external/other"))[0], 404)


if __name__ == "__main__":
    unittest.main()
