"""Tests for web-fn, the Lambda that serves the page.

Run from this folder: python3 -m unittest -v web_test
"""

import tempfile
import unittest
from pathlib import Path
from unittest import mock

import handler


def url_event(method, path):
    return {"rawPath": path, "requestContext": {"http": {"method": method}}}


class WebFnTests(unittest.TestCase):
    def test_serves_the_page(self):
        reply = handler.handler(url_event("GET", "/"), None)
        self.assertEqual(reply["statusCode"], 200)
        self.assertEqual(reply["headers"]["content-type"], "text/html; charset=utf-8")
        self.assertIn("<title>Horta do Bairro</title>", reply["body"])
        self.assertIn('fetch("/api/health")', reply["body"])

    def test_serves_the_page_by_name_and_to_an_alb_event(self):
        self.assertEqual(handler.handler(url_event("GET", "/index.html"), None)["statusCode"], 200)
        reply = handler.handler({"httpMethod": "GET", "path": "/"}, None)
        self.assertEqual(reply["statusCode"], 200)

    def test_every_reply_has_the_alb_response_shape(self):
        events = [url_event("GET", "/"), {"httpMethod": "GET", "path": "/"}, url_event("GET", "/nope"),
                  url_event("POST", "/"), url_event("HEAD", "/"), {"httpMethod": "GET", "path": "/nope"},
                  {"httpMethod": "DELETE", "path": "/"}]
        for event in events:
            reply = handler.handler(event, None)
            self.assertEqual(set(reply), {"statusCode", "headers", "body", "isBase64Encoded"}, event)
            self.assertIs(type(reply["statusCode"]), int)
            self.assertIsInstance(reply["headers"], dict)
            self.assertIsInstance(reply["body"], str)
            self.assertIs(reply["isBase64Encoded"], False)
            self.assertIsInstance(reply["body"], str)

    def test_a_health_probe_renders_the_page_without_side_effects(self):
        reply = handler.handler({"healthcheck": True}, None)
        self.assertEqual(reply, {"ok": True})

    def test_a_health_probe_reports_a_missing_page(self):
        with tempfile.TemporaryDirectory() as folder, \
                mock.patch.object(handler, "PAGE", Path(folder) / "index.html"):
            reply = handler.handler({"healthcheck": True}, None)
        self.assertEqual(reply["ok"], False)
        self.assertIn("FileNotFoundError", reply["error"])

    def test_head_has_no_body(self):
        reply = handler.handler(url_event("HEAD", "/"), None)
        self.assertEqual((reply["statusCode"], reply["body"]), (200, ""))

    def test_other_paths_and_methods(self):
        self.assertEqual(handler.handler(url_event("GET", "/api/health"), None)["statusCode"], 404)
        self.assertEqual(handler.handler(url_event("POST", "/"), None)["statusCode"], 405)

    def test_a_missing_page_is_a_500_not_a_crash(self):
        with tempfile.TemporaryDirectory() as folder, \
                mock.patch.object(handler, "PAGE", Path(folder) / "index.html"):
            reply = handler.handler(url_event("GET", "/"), None)
            alb = handler.handler({"httpMethod": "GET", "path": "/"}, None)
        self.assertEqual(reply["statusCode"], 500)
        self.assertEqual((alb["statusCode"], alb["isBase64Encoded"]), (500, False))
        self.assertIn("FileNotFoundError", reply["body"])


if __name__ == "__main__":
    unittest.main()
