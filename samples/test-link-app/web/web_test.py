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
        self.assertEqual(reply["statusCode"], 500)
        self.assertIn("FileNotFoundError", reply["body"])


if __name__ == "__main__":
    unittest.main()
