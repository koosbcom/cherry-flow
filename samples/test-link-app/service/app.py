"""Horta do Bairro service: the /api/* HTTP server that runs in the container.

Environment (the template sets these; no secret is needed, the task role grants access):
  TABLE_NAME            DynamoDB table (pk string key, on demand)
  QUEUE_URL             SQS queue `orders`
  BUCKET_NAME           S3 bucket for order receipts
  CACHE_HOST            Valkey endpoint; CACHE_PORT (default 6379), CACHE_TLS ("true" by default)
  FAKE_EXTERNAL_URL     base URL that serves /fake-external/*
  WEB_FUNCTION_NAME     the web-fn Lambda, checked by /api/health
  WORKER_FUNCTION_NAME  the worker Lambda, checked by /api/health
  SEED_FILE             optional: JSON file whose `items` are put in the table at start (default seed/data.json)
  PORT                  default 8080
"""

import json
import logging
import os
import sys
import urllib.error
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

import health
from api import Api
from cache import Valkey

log = logging.getLogger("horta")
MAX_BODY = 16 * 1024
HTTP_TIMEOUT = 3


def http_get(url, opener=urllib.request.urlopen):
    """Returns (status, body); an HTTP error status is returned, not raised."""
    try:
        with opener(urllib.request.Request(url, method="GET"), timeout=HTTP_TIMEOUT) as reply:
            return reply.status, reply.read()
    except urllib.error.HTTPError as error:
        return error.code, error.read()


def seed(table, path):
    """Puts every item of the seed file in the table. Safe to run on every start: the items are whole puts."""
    path = Path(path)
    if not path.is_file():
        log.info("no seed file at %s", path)
        return 0
    from decimal import Decimal

    items = json.loads(path.read_text(encoding="utf-8"), parse_float=Decimal)["items"]
    for item in items:
        table.put_item(Item=item)
    return len(items)


def make_handler(api, checks):
    class Handler(BaseHTTPRequestHandler):
        server_version = "horta"

        def _send(self, status, body):
            data = json.dumps(body).encode()
            self.send_response(status)
            self.send_header("content-type", "application/json")
            self.send_header("cache-control", "no-store")
            self.send_header("content-length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)

        def _handle(self, method):
            try:
                path = self.path.split("?", 1)[0]
                if path.rstrip("/") == "/api/health":
                    self._send(*health.report(checks))
                    return
                if not path.startswith("/api/"):
                    self._send(404, {"error": "not found"})
                    return
                body = b""
                if method == "POST":
                    size = int(self.headers.get("content-length") or 0)
                    if size > MAX_BODY:
                        self._send(413, {"error": "body too large"})
                        return
                    body = self.rfile.read(size)
                self._send(*api.route(method, path, body))
            except Exception as error:  # noqa: BLE001 - one bad request must not stop the server
                log.exception("request failed")
                self._send(500, {"error": f"{type(error).__name__}: {error}"})

        def do_GET(self):  # noqa: N802 - http.server's name
            self._handle("GET")

        def do_POST(self):  # noqa: N802
            self._handle("POST")

        def log_message(self, fmt, *args):
            log.info("%s %s", self.address_string(), fmt % args)

    return Handler


def main():
    logging.basicConfig(level=logging.INFO, stream=sys.stdout)
    import boto3
    from botocore.config import Config

    env = os.environ
    config = Config(connect_timeout=2, read_timeout=3, retries={"max_attempts": 2})
    table = boto3.resource("dynamodb", config=config).Table(env["TABLE_NAME"])
    sqs, s3 = boto3.client("sqs", config=config), boto3.client("s3", config=config)
    cache = Valkey(env["CACHE_HOST"], env.get("CACHE_PORT", 6379), tls=env.get("CACHE_TLS", "true") == "true")
    api = Api(table=table, sqs=sqs, queue_url=env["QUEUE_URL"], s3=s3, bucket=env["BUCKET_NAME"], cache=cache)
    checks = health.build_checks(
        env, lambda_client=boto3.client("lambda", config=config), sqs=sqs,
        dynamodb=boto3.client("dynamodb", config=config), s3=s3, cache=cache, http_get=http_get,
    )
    try:
        log.info("seeded %d items", seed(table, env.get("SEED_FILE", "seed/data.json")))
    except Exception:  # noqa: BLE001 - the app still serves; /api/health shows what is wrong
        log.exception("seed failed")
    server = ThreadingHTTPServer(("0.0.0.0", int(env.get("PORT", "8080"))), make_handler(api, checks))  # noqa: S104
    server.serve_forever()


if __name__ == "__main__":
    main()
