"""Tests for the service's /api/* logic, its Valkey client, its HTTP handler and the seed file, all with fakes.

Run from this folder: python3 -m unittest -v api_test
"""

import email.message
import io
import json
import tempfile
import threading
import time
import unittest
import urllib.error
import urllib.request
import urllib.response
from decimal import Decimal
from pathlib import Path
from unittest import mock

import app
import health
from api import CACHE_KEY, Api
from cache import CacheError, Valkey

SEED = Path(__file__).resolve().parent.parent / "seed" / "data.json"


class ConditionalCheckFailed(Exception):
    """Looks like botocore's ClientError for a failed condition."""

    response = {"Error": {"Code": "ConditionalCheckFailedException"}}


class FakeTable:
    """Stands in for a boto3 DynamoDB Table; numbers come back as Decimal, as boto3 returns them."""

    def __init__(self, items=(), page_size=2):
        self.items = {item["pk"]: item for item in items}
        self.page_size = page_size
        self.fail_put = None
        self.reads = []

    def put_item(self, Item, ConditionExpression=None, ExpressionAttributeNames=None,  # noqa: N803
                 ExpressionAttributeValues=None):
        if self.fail_put:
            raise self.fail_put
        if ConditionExpression is not None:
            # The service's only condition: the stored item's status equals one value.
            assert ConditionExpression == "#s = :expected", ConditionExpression
            assert ExpressionAttributeNames == {"#s": "status"}
            current = self.items.get(Item["pk"])
            if not current or current.get("status") != ExpressionAttributeValues[":expected"]:
                raise ConditionalCheckFailed()
        self.items[Item["pk"]] = json.loads(json.dumps(Item), parse_int=Decimal, parse_float=Decimal)

    def get_item(self, Key, ConsistentRead=False):  # noqa: N803
        self.reads.append((Key["pk"], ConsistentRead))
        item = self.items.get(Key["pk"])
        return {"Item": item} if item else {}

    def scan(self, FilterExpression, ExpressionAttributeValues, ExclusiveStartKey=None):  # noqa: N803
        assert FilterExpression == "begins_with(pk, :p)"
        keys = sorted(self.items)
        start = keys.index(ExclusiveStartKey["pk"]) + 1 if ExclusiveStartKey else 0
        page = keys[start:start + self.page_size]
        found = [self.items[k] for k in page if k.startswith(ExpressionAttributeValues[":p"])]
        reply = {"Items": found}
        if start + self.page_size < len(keys):
            reply["LastEvaluatedKey"] = {"pk": page[-1]}
        return reply


class FakeSqs:
    def __init__(self, error=None, before_error=None):
        self.sent, self.error, self.before_error = [], error, before_error

    def send_message(self, QueueUrl, MessageBody):  # noqa: N803
        if self.error:
            if self.before_error:
                self.before_error(json.loads(MessageBody))
            raise self.error
        self.sent.append((QueueUrl, json.loads(MessageBody)))


class FakeS3:
    def __init__(self, error=None):
        self.objects, self.error = {}, error

    def put_object(self, Bucket, Key, Body, ContentType):  # noqa: N803
        if self.error:
            raise self.error
        self.objects[(Bucket, Key)] = json.loads(Body)


class FakeCache:
    def __init__(self, error=None):
        self.data, self.error, self.sets = {}, error, 0

    def get(self, key):
        if self.error:
            raise self.error
        return self.data.get(key)

    def set(self, key, value, ex):
        if self.error:
            raise self.error
        self.sets += 1
        self.data[key] = value.encode()
        return True


HARVESTS = [
    {"pk": "harvest#alface", "harvest_id": "alface", "name": "Alface", "unit": "maço",
     "price_cents": Decimal(450), "stock": Decimal(5)},
    {"pk": "harvest#cenoura", "harvest_id": "cenoura", "name": "Cenoura", "unit": "kg",
     "price_cents": Decimal(650), "stock": Decimal(3)},
    {"pk": "harvest#couve", "harvest_id": "couve", "name": "Couve", "unit": "maço",
     "price_cents": Decimal(500), "stock": Decimal(1)},
]


def make_api(**overrides):
    parts = {
        "table": FakeTable(HARVESTS), "sqs": FakeSqs(), "queue_url": "https://sqs.example.test/q/orders",
        "s3": FakeS3(), "bucket": "horta-files", "cache": FakeCache(),
        "new_id": lambda: "o-1", "clock": lambda: "2026-12-26T12:00:00Z",
    }
    parts.update(overrides)
    return Api(**parts), parts


class HarvestTests(unittest.TestCase):
    def test_lists_every_harvest_across_pages_as_plain_numbers(self):
        api, parts = make_api()
        parts["table"].put_item(Item={"pk": "order#x", "order_id": "x"})
        status, body = api.route("GET", "/api/harvests", b"")
        self.assertEqual(status, 200)
        self.assertEqual([h["harvest_id"] for h in body["harvests"]], ["alface", "cenoura", "couve"])
        self.assertEqual(body["harvests"][0]["price_cents"], 450)
        json.dumps(body)

    def test_the_second_read_comes_from_the_cache(self):
        api, parts = make_api()
        first = api.harvests()
        parts["table"].items.clear()
        self.assertEqual(api.harvests(), first)
        self.assertEqual(parts["cache"].sets, 1)
        self.assertIn(CACHE_KEY, parts["cache"].data)

    def test_a_broken_cache_falls_back_to_the_table(self):
        api, _ = make_api(cache=FakeCache(error=TimeoutError("timed out")))
        self.assertEqual(len(api.harvests()), 3)


class OrderTests(unittest.TestCase):
    def post(self, api, body):
        return api.route("POST", "/api/orders", json.dumps(body).encode())

    def test_an_order_is_written_stored_and_queued(self):
        api, parts = make_api()
        status, body = self.post(api, {"harvest_id": "alface", "quantity": 2, "customer": "Vizinha do 12"})
        self.assertEqual(status, 201)
        self.assertEqual(body["status"], "queued")
        self.assertEqual(body["total_cents"], 900)
        self.assertEqual(parts["table"].items["order#o-1"]["status"], "queued")
        self.assertEqual(parts["s3"].objects[("horta-files", "orders/o-1.json")]["order_id"], "o-1")
        self.assertEqual(parts["sqs"].sent, [("https://sqs.example.test/q/orders", {
            "order_id": "o-1", "harvest_id": "alface", "customer": "Vizinha do 12", "quantity": 2,
            "total_cents": 900, "created_at": "2026-12-26T12:00:00Z"})])

    def test_a_queue_failure_marks_the_order_as_maybe_queued(self):
        api, parts = make_api(sqs=FakeSqs(error=RuntimeError("queue is gone")))
        status, body = self.post(api, {"harvest_id": "alface", "quantity": 1, "customer": "Ana"})
        self.assertEqual((status, body["order_id"], body["status"]), (503, "o-1", "queue_unknown"))
        item = parts["table"].items["order#o-1"]
        self.assertEqual(item["status"], "queue_unknown")
        self.assertEqual(item["error"], "RuntimeError: queue is gone")

    def test_a_queue_timeout_after_the_worker_paid_keeps_paid(self):
        # SQS took the message, the worker paid the order, then the reply to the service timed out.
        table = FakeTable(HARVESTS)

        def worker_runs(order):
            table.put_item(Item=dict(order, pk=f"order#{order['order_id']}", status="paid",
                                     payment={"status": "approved", "payment_id": "pay_x"}))

        api, _ = make_api(table=table, sqs=FakeSqs(error=TimeoutError("read timed out"), before_error=worker_runs))
        status, body = self.post(api, {"harvest_id": "alface", "quantity": 1, "customer": "Ana"})
        self.assertEqual((status, body["status"]), (201, "paid"))
        item = table.items["order#o-1"]
        self.assertEqual(item["status"], "paid")
        self.assertEqual(item["payment"]["payment_id"], "pay_x")
        self.assertNotIn("error", item)

    def test_a_storage_failure_does_not_queue_the_order(self):
        api, parts = make_api(s3=FakeS3(error=RuntimeError("no bucket")))
        status, _ = self.post(api, {"harvest_id": "alface", "quantity": 1, "customer": "Ana"})
        self.assertEqual(status, 503)
        self.assertEqual(parts["sqs"].sent, [])
        self.assertEqual(parts["table"].items["order#o-1"]["status"], "not_queued")

    def test_a_retried_not_queued_write_still_answers_503(self):
        # The first conditional write lands, its reply is lost, the SDK retries and the condition now fails.
        api, parts = make_api(s3=FakeS3(error=RuntimeError("no bucket")))
        table, real_put = parts["table"], parts["table"].put_item

        def put_twice(**kwargs):
            real_put(**kwargs)
            if "ConditionExpression" in kwargs:
                real_put(**kwargs)

        table.put_item = put_twice
        status, body = self.post(api, {"harvest_id": "alface", "quantity": 1, "customer": "Ana"})
        self.assertEqual((status, body["status"]), (503, "not_queued"))
        self.assertEqual(parts["sqs"].sent, [])

    def test_a_retried_queue_unknown_write_still_answers_503(self):
        api, parts = make_api(sqs=FakeSqs(error=TimeoutError("read timed out")))
        table, real_put = parts["table"], parts["table"].put_item

        def put_twice(**kwargs):
            real_put(**kwargs)
            if "ConditionExpression" in kwargs:
                real_put(**kwargs)

        table.put_item = put_twice
        status, body = self.post(api, {"harvest_id": "alface", "quantity": 1, "customer": "Ana"})
        self.assertEqual((status, body["status"]), (503, "queue_unknown"))

    def test_a_storage_failure_never_overwrites_a_final_status(self):
        api, parts = make_api()

        def fail_after_paid(**kwargs):
            parts["table"].items["order#o-1"]["status"] = "paid"
            raise RuntimeError("no bucket")

        parts["s3"].put_object = fail_after_paid
        status, body = self.post(api, {"harvest_id": "alface", "quantity": 1, "customer": "Ana"})
        self.assertEqual((status, body["status"]), (201, "paid"))
        self.assertEqual(parts["table"].items["order#o-1"]["status"], "paid")

    def test_a_table_failure_queues_nothing(self):
        api, parts = make_api()
        parts["table"].fail_put = RuntimeError("throttled")
        with self.assertRaises(RuntimeError):
            self.post(api, {"harvest_id": "alface", "quantity": 1, "customer": "Ana"})
        self.assertEqual(parts["sqs"].sent, [])

    def test_bad_orders(self):
        api, _ = make_api()
        cases = [
            ({"harvest_id": "alface", "quantity": 0, "customer": "A"}, 400),
            ({"harvest_id": "alface", "quantity": 21, "customer": "A"}, 400),
            ({"harvest_id": "alface", "quantity": "2", "customer": "A"}, 400),
            ({"harvest_id": "alface", "quantity": True, "customer": "A"}, 400),
            ({"harvest_id": "alface", "quantity": 1, "customer": "  "}, 400),
            ({"harvest_id": "../x", "quantity": 1, "customer": "A"}, 400),
            ({"harvest_id": "nabo", "quantity": 1, "customer": "A"}, 404),
            ({"harvest_id": "couve", "quantity": 2, "customer": "A"}, 409),
            ([1, 2], 400),
        ]
        for body, expected in cases:
            self.assertEqual(self.post(api, body)[0], expected, body)
        self.assertEqual(api.route("POST", "/api/orders", b"{not json")[0], 400)
        self.assertEqual(api.route("POST", "/api/orders", b"")[0], 400)

    def test_reads_an_order_back_with_the_worker_status(self):
        api, parts = make_api()
        self.post(api, {"harvest_id": "alface", "quantity": 1, "customer": "Ana"})
        parts["table"].items["order#o-1"]["status"] = "paid"
        status, body = api.route("GET", "/api/orders/o-1", b"")
        self.assertEqual((status, body["status"], body["quantity"]), (200, "paid", 1))
        self.assertNotIn("pk", body)
        self.assertEqual(parts["table"].reads[-1], ("order#o-1", True))
        self.assertEqual(api.route("GET", "/api/orders/nope", b"")[0], 404)
        self.assertEqual(api.route("GET", "/api/orders/a%2Fb", b"")[0], 404)

    def test_routes(self):
        api, _ = make_api()
        self.assertEqual(api.route("POST", "/api/harvests", b"")[0], 405)
        self.assertEqual(api.route("GET", "/api/orders", b"")[0], 405)
        self.assertEqual(api.route("GET", "/api/nothing", b"")[0], 404)
        self.assertEqual(api.route("GET", "/api/harvests/?x=1", b"")[0], 200)


class FakeSocket:
    def __init__(self, reply):
        self.reply, self.sent, self.closed = reply, b"", False

    def settimeout(self, value):
        self.timeout = value

    def sendall(self, data):
        self.sent += data

    def recv(self, size):
        chunk, self.reply = self.reply[:3], self.reply[3:]  # A few bytes at a time, like a slow link.
        return chunk

    def close(self):
        self.closed = True


class ValkeyTests(unittest.TestCase):
    def client(self, reply):
        sock = FakeSocket(reply)
        return Valkey("cache.example.test", connect=lambda address, timeout: sock), sock

    def test_ping(self):
        cache, sock = self.client(b"+PONG\r\n")
        self.assertTrue(cache.ping())
        self.assertEqual(sock.sent, b"*1\r\n$4\r\nPING\r\n")
        self.assertTrue(sock.closed)

    def test_get_and_a_missing_key(self):
        cache, _ = self.client(b"$5\r\nhello\r\n")
        self.assertEqual(cache.get("k"), b"hello")
        cache, _ = self.client(b"$-1\r\n")
        self.assertIsNone(cache.get("k"))

    def test_set_with_expiry(self):
        cache, sock = self.client(b"+OK\r\n")
        self.assertTrue(cache.set("k", "v", ex=30))
        self.assertEqual(sock.sent, b"*5\r\n$3\r\nSET\r\n$1\r\nk\r\n$1\r\nv\r\n$2\r\nEX\r\n$2\r\n30\r\n")

    def test_an_error_reply_and_a_closed_connection_raise(self):
        cache, _ = self.client(b"-NOAUTH Authentication required\r\n")
        with self.assertRaisesRegex(CacheError, "NOAUTH"):
            cache.ping()
        cache, sock = self.client(b"+PO")
        with self.assertRaisesRegex(CacheError, "connection closed"):
            cache.ping()
        self.assertTrue(sock.closed)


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


class FakeConnection:
    """Enough of a socket for BaseHTTPRequestHandler."""

    def __init__(self, raw):
        self.raw, self.out = raw, io.BytesIO()

    def makefile(self, mode, *args, **kwargs):
        return io.BytesIO(self.raw)

    def sendall(self, data):
        self.out.write(data)


def serve(handler_class, raw):
    conn = FakeConnection(raw)
    with mock.patch.object(handler_class, "log_message", lambda *a: None):
        handler_class(conn, ("192.0.2.1", 1234), None)
    head, _, body = conn.out.getvalue().partition(b"\r\n\r\n")
    return int(head.split(b" ")[1]), json.loads(body)


class HttpTests(unittest.TestCase):
    def setUp(self):
        api, _ = make_api()
        self.handler = app.make_handler(api, {name: (lambda: None) for name in health.COMPONENTS})

    def test_health_over_http(self):
        status, body = serve(self.handler, b"GET /api/health HTTP/1.1\r\nHost: x\r\n\r\n")
        self.assertEqual((status, set(body.values())), (200, {"ok"}))
        self.assertEqual(len(body), 8)

    def test_a_post_over_http(self):
        payload = json.dumps({"harvest_id": "alface", "quantity": 1, "customer": "Ana"}).encode()
        raw = b"POST /api/orders HTTP/1.1\r\nHost: x\r\nContent-Length: %d\r\n\r\n%s" % (len(payload), payload)
        self.assertEqual(serve(self.handler, raw)[0], 201)

    def test_a_large_body_is_refused(self):
        raw = b"POST /api/orders HTTP/1.1\r\nHost: x\r\nContent-Length: 999999\r\n\r\n"
        self.assertEqual(serve(self.handler, raw)[0], 413)

    def test_an_error_inside_is_a_500(self):
        api, parts = make_api()
        parts["table"].scan = mock.Mock(side_effect=RuntimeError("throttled"))
        parts["cache"].data.clear()
        handler = app.make_handler(api, {})
        status, body = serve(handler, b"GET /api/harvests HTTP/1.1\r\nHost: x\r\n\r\n")
        self.assertEqual((status, body["error"]), (500, "RuntimeError: throttled"))

    def test_http_get_does_not_follow_a_redirect(self):
        transport = FakeTransport(REDIRECT, (200, {}, b'{"status": "ok"}'))
        status, _ = app.http_get("https://example.test/fake-external/health", opener=app.no_redirect_opener(transport))
        self.assertEqual(status, 302)
        self.assertEqual(transport.requests, [("GET", "https://example.test/fake-external/health")])

    def test_a_redirected_external_is_an_error_in_health(self):
        transport = FakeTransport(REDIRECT, (200, {}, b'{"status": "ok"}'))
        opener = app.no_redirect_opener(transport)
        checks = health.build_checks(
            {"FAKE_EXTERNAL_URL": "https://example.test"}, lambda_client=None, sqs=None, dynamodb=None, s3=None,
            cache=None, http_get=lambda url: app.http_get(url, opener=opener))
        _, body = health.report(checks)
        self.assertEqual(body["external"], "RuntimeError: fake external answered 302")

    def test_http_get_refuses_redirects_by_default(self):
        transport = FakeTransport(REDIRECT, (200, {}, b'{"status": "ok"}'))
        real = app.no_redirect_opener
        with mock.patch.object(app, "no_redirect_opener", lambda: real(transport)):
            status, _ = app.http_get("https://example.test/fake-external/health")
        self.assertEqual((status, len(transport.requests)), (302, 1))

    def test_http_get_returns_error_statuses(self):
        def opener(request, timeout):
            raise urllib.error.HTTPError(request.full_url, 502, "bad", {}, io.BytesIO(b"down"))

        self.assertEqual(app.http_get("https://example.test/x", opener=opener), (502, b"down"))


class FakeAws:
    """What app.build needs from boto3: clients and a table factory."""

    def __init__(self):
        import health_test

        self.fakes = {"lambda": health_test.FakeLambda(), "sqs": health_test.FakeSqs(),
                      "dynamodb": health_test.FakeDynamo(), "s3": health_test.FakeS3()}

    def client(self, name):
        return self.fakes[name]

    def table(self, name):
        return FakeTable(HARVESTS)


FULL_ENV = {
    "WEB_FUNCTION_NAME": "horta-web-fn", "WORKER_FUNCTION_NAME": "horta-worker",
    "QUEUE_URL": "https://sqs.example.test/q/orders", "TABLE_NAME": "horta", "BUCKET_NAME": "horta-files",
    "CACHE_HOST": "cache.example.test", "FAKE_EXTERNAL_URL": "https://example.test/",
}


class StartupTests(unittest.TestCase):
    def test_missing_variables_start_the_server_and_health_names_them(self):
        env = {k: v for k, v in FULL_ENV.items() if k not in ("TABLE_NAME", "CACHE_HOST", "QUEUE_URL", "BUCKET_NAME")}
        built = app.build(env, FakeAws())
        status, body = serve(built.handler, b"GET /api/health HTTP/1.1\r\nHost: x\r\n\r\n")
        self.assertEqual(status, 503)
        self.assertEqual(body["database"], "RuntimeError: TABLE_NAME is not set")
        self.assertEqual(body["cache"], "RuntimeError: CACHE_HOST is not set")
        self.assertEqual(body["queue"], "RuntimeError: QUEUE_URL is not set")
        self.assertEqual(body["storage"], "RuntimeError: BUCKET_NAME is not set")
        self.assertEqual(body["service"], "ok")
        status, body = serve(built.handler, b"GET /api/harvests HTTP/1.1\r\nHost: x\r\n\r\n")
        self.assertEqual((status, body["error"]), (500, "RuntimeError: TABLE_NAME is not set"))
        self.assertEqual(built.seed(SEED), 0)

    def test_a_full_environment_starts_healthy(self):
        class Cache:
            def __init__(self, host, port, tls):
                self.where = (host, port, tls)

            def ping(self):
                return True

        built = app.build(FULL_ENV, FakeAws(), make_cache=Cache, get=lambda url: (200, b'{"status": "ok"}'))
        self.assertEqual(built.cache.where, ("cache.example.test", 6379, True))
        status, body = serve(built.handler, b"GET /api/health HTTP/1.1\r\nHost: x\r\n\r\n")
        self.assertEqual((status, set(body.values())), (200, {"ok"}), body)
        self.assertGreater(built.seed(SEED), 0)

    def test_main_serves_even_when_the_environment_is_empty(self):
        served = {}

        class Server:
            def __init__(self, address, handler):
                served["address"], served["handler"] = address, handler

            def serve_forever(self):
                served["running"] = True

        with mock.patch.dict(app.os.environ, {}, clear=True), mock.patch.object(app, "Boto3", FakeAws), \
                mock.patch.object(app, "ThreadingHTTPServer", Server):
            app.main()
        self.assertEqual((served["address"], served["running"]), (("0.0.0.0", 8080), True))
        status, body = serve(served["handler"], b"GET /api/health HTTP/1.1\r\nHost: x\r\n\r\n")
        self.assertEqual(status, 503)
        self.assertEqual(body["database"], "RuntimeError: TABLE_NAME is not set")
        self.assertEqual(body["web"], "RuntimeError: WEB_FUNCTION_NAME is not set")


class ThreadTableTests(unittest.TestCase):
    def test_each_thread_gets_its_own_table(self):
        made = []

        def make():
            made.append(FakeTable(HARVESTS))
            return made[-1]

        table = app.ThreadLocalTable(make)
        table.get_item(Key={"pk": "harvest#alface"})
        table.get_item(Key={"pk": "harvest#alface"})
        thread = threading.Thread(target=lambda: table.get_item(Key={"pk": "harvest#couve"}))
        thread.start()
        thread.join()
        self.assertEqual(len(made), 2)
        self.assertEqual([r[0] for r in made[0].reads], ["harvest#alface", "harvest#alface"])
        self.assertEqual([r[0] for r in made[1].reads], ["harvest#couve"])


class HealthTimeoutTests(unittest.TestCase):
    def test_a_hanging_check_is_cut_at_the_cap(self):
        checks = {name: (lambda: None) for name in health.COMPONENTS}
        checks["external"] = lambda: time.sleep(2)
        with mock.patch.object(health, "REPORT_TIMEOUT", 0.2):
            started = time.monotonic()
            code, body = health.report(checks)
        self.assertLess(time.monotonic() - started, 1.5)
        self.assertEqual(code, 503)
        self.assertEqual(body["external"], "TimeoutError: no answer in 0.2 s")
        self.assertEqual(body["queue"], "ok")


class SeedTests(unittest.TestCase):
    def test_the_seed_file_loads_and_serves(self):
        table = FakeTable(page_size=100)
        self.assertGreater(app.seed(table, SEED), 0)
        api, _ = make_api(table=table)
        harvests = api.harvests()
        self.assertGreaterEqual(len(harvests), 3)
        for item in harvests:
            self.assertEqual(item["pk"], f"harvest#{item['harvest_id']}")
            self.assertIsInstance(item["price_cents"], int)
            self.assertIsInstance(item["stock"], int)
        for item in table.items.values():
            self.assertRegex(item["pk"], r"^(harvest|order)#[a-z0-9-]+$")

    def test_seeding_twice_changes_nothing(self):
        table = FakeTable(page_size=100)
        app.seed(table, SEED)
        once = dict(table.items)
        app.seed(table, SEED)
        self.assertEqual(table.items, once)

    def test_a_missing_seed_file_seeds_nothing(self):
        with tempfile.TemporaryDirectory() as folder:
            self.assertEqual(app.seed(FakeTable(), Path(folder) / "none.json"), 0)


if __name__ == "__main__":
    unittest.main()
