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
import threading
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


class _NoRedirect(urllib.request.HTTPRedirectHandler):
    """Turns a 3xx into an HTTPError: a redirect could turn the POST into a GET and fake a success."""

    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


def no_redirect_opener(*handlers):
    """urllib's opener without redirects. Tests pass a fake transport handler; production passes none."""
    return urllib.request.build_opener(_NoRedirect, *handlers).open


def http_get(url, opener=None):
    """Returns (status, body); an HTTP error status, a redirect included, is returned, not raised or followed."""
    opener = opener or no_redirect_opener()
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


class ThreadLocalTable:
    """A boto3 Table per thread: resources must not be shared between the server's threads."""

    def __init__(self, make):
        self.make, self.local = make, threading.local()

    def __getattr__(self, name):
        table = getattr(self.local, "table", None)
        if table is None:
            table = self.local.table = self.make()
        return getattr(table, name)


class Missing:
    """Stands in for a part whose variable is not set: every call raises, naming the variable."""

    def __init__(self, variable):
        self.variable = variable

    def __getattr__(self, name):
        def fail(*args, **kwargs):
            raise RuntimeError(f"{self.variable} is not set")
        return fail


class Boto3:
    """The real AWS side: clients are safe to share between threads, resources are not."""

    def __init__(self):
        import boto3
        from botocore.config import Config

        self.boto3 = boto3
        self.config = Config(connect_timeout=2, read_timeout=3, retries={"max_attempts": 2})

    def client(self, name):
        return self.boto3.client(name, config=self.config)

    def table(self, name):
        # A session per thread too: sessions are not thread safe either.
        return ThreadLocalTable(lambda: self.boto3.session.Session().resource("dynamodb", config=self.config).Table(name))


class Built:
    def __init__(self, handler, table, cache):
        self.handler, self.table, self.cache = handler, table, cache

    def seed(self, path):
        if isinstance(self.table, Missing):
            log.info("no table, so no seed")
            return 0
        return seed(self.table, path)


def build(env, aws, make_cache=Valkey, get=None):
    """Wires the app from the environment. A missing variable never stops the server: /api/health names it."""
    get = get or http_get
    table = aws.table(env["TABLE_NAME"]) if env.get("TABLE_NAME") else Missing("TABLE_NAME")
    if env.get("CACHE_HOST"):
        cache = make_cache(env["CACHE_HOST"], env.get("CACHE_PORT", 6379), tls=env.get("CACHE_TLS", "true") == "true")
    else:
        cache = Missing("CACHE_HOST")
    sqs, s3 = aws.client("sqs"), aws.client("s3")
    api = Api(table=table, sqs=sqs, queue_url=env.get("QUEUE_URL", ""), s3=s3, bucket=env.get("BUCKET_NAME", ""),
              cache=cache)
    checks = health.build_checks(env, lambda_client=aws.client("lambda"), sqs=sqs, dynamodb=aws.client("dynamodb"),
                                 s3=s3, cache=cache, http_get=get)
    return Built(make_handler(api, checks), table, cache)


def main():
    logging.basicConfig(level=logging.INFO, stream=sys.stdout)
    env = os.environ
    built = build(env, Boto3())
    try:
        log.info("seeded %d items", built.seed(env.get("SEED_FILE", "seed/data.json")))
    except Exception:  # noqa: BLE001 - the app still serves; /api/health shows what is wrong
        log.exception("seed failed")
    server = ThreadingHTTPServer(("0.0.0.0", int(env.get("PORT", "8080"))), built.handler)  # noqa: S104
    server.serve_forever()


if __name__ == "__main__":
    main()
