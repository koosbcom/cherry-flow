"""Horta do Bairro orders worker: a Lambda fed by the SQS queue `orders`.

For each order it asks the fake external to approve the payment, then writes the order with its status and the
payment result to DynamoDB (one item per order, pk `order#<id>`).

Environment: TABLE_NAME (DynamoDB table), FAKE_EXTERNAL_URL (base URL that serves /fake-external/*).
The event source mapping must turn on ReportBatchItemFailures, so only the failed messages come back.
A direct invoke with {"healthcheck": true} (from the service's /api/health) returns {"ok": true} or the error.
"""

import json
import logging
import os
import urllib.parse
import urllib.request

log = logging.getLogger()
log.setLevel(logging.INFO)

# Kept short so a stuck call fails the message well before the Lambda timeout.
HTTP_TIMEOUT = 5
REQUIRED = ("order_id", "harvest_id", "quantity", "total_cents")


def external_route(base_url, route):
    """Returns <base_url without its trailing slash><route>. FAKE_EXTERNAL_URL must be http(s) with a host and
    no query or fragment; anything else raises ValueError before any call is made."""
    parts = urllib.parse.urlsplit(base_url or "")
    if parts.scheme not in ("http", "https") or not parts.hostname or parts.query or parts.fragment \
            or "?" in base_url or "#" in base_url:
        raise ValueError(f"FAKE_EXTERNAL_URL must be an http(s) URL with a host and no query or fragment: {base_url!r}")
    return urllib.parse.urlunsplit((parts.scheme, parts.netloc, parts.path.rstrip("/") + route, "", ""))


class _NoRedirect(urllib.request.HTTPRedirectHandler):
    """Turns a 3xx into an HTTPError: a redirect could turn the POST into a GET and fake a success."""

    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


def no_redirect_opener(*handlers):
    """urllib's opener without redirects. Tests pass a fake transport handler; production passes none."""
    return urllib.request.build_opener(_NoRedirect, *handlers).open


def http_pay(base_url, opener=None):
    """Returns pay(order_id, amount_cents) that POSTs to <base_url>/fake-external/payments.

    Raises ValueError at once for a bad FAKE_EXTERNAL_URL, so the health probe shows it. Any reply that is not
    2xx raises, so the order is retried and never recorded as processed.
    """
    url = external_route(base_url, "/fake-external/payments")
    opener = opener or no_redirect_opener()

    def pay(order_id, amount_cents):
        data = json.dumps({"order_id": order_id, "amount_cents": amount_cents}).encode()
        request = urllib.request.Request(url, data=data, method="POST",
                                         headers={"content-type": "application/json"})
        with opener(request, timeout=HTTP_TIMEOUT) as reply:
            status = getattr(reply, "status", None)
            if status is None or not 200 <= status < 300:
                raise RuntimeError(f"fake external answered {status}")
            return json.loads(reply.read())

    return pay


def parse(body):
    """Returns the order in the message, or None when it can never be processed."""
    try:
        order = json.loads(body)
    except (TypeError, ValueError):
        return None
    if not isinstance(order, dict) or any(key not in order for key in REQUIRED):
        return None
    if type(order["total_cents"]) is not int or type(order["quantity"]) is not int:
        return None
    return order


def process(event, table, pay):
    """Handles one SQS batch. Returns the messages to retry in Lambda's partial batch format."""
    failures = []
    for record in event.get("Records", []):
        message_id = record.get("messageId")
        order = parse(record.get("body"))
        if order is None:
            # A retry would fail the same way, so the message is logged and dropped.
            log.warning("dropping malformed message %s", message_id)
            continue
        try:
            payment = pay(order["order_id"], order["total_cents"])
            status = "paid" if payment.get("status") == "approved" else "payment_declined"
            item = dict(order, pk=f"order#{order['order_id']}", status=status, payment=payment)
            # A whole-item put: running the same message twice leaves the same item.
            table.put_item(Item=item)
        except Exception as error:  # noqa: BLE001 - any failure sends the message back to the queue
            log.error("order %s failed: %s: %s", order["order_id"], type(error).__name__, error)
            failures.append({"itemIdentifier": message_id})
    return {"batchItemFailures": failures}


def make_table(name):
    import boto3  # Imported here so the tests run without boto3.

    return boto3.resource("dynamodb").Table(name)


def make_pay(url):
    return http_pay(url)


_deps = {}


def _need(name):
    value = os.environ.get(name)
    if not value:
        raise RuntimeError(f"{name} is not set")
    return value


def handler(event, context):
    if event.get("healthcheck") is True:
        # The service's /api/health invokes this directly: build what a real batch needs, touch nothing.
        try:
            _deps_for(_need("TABLE_NAME"), _need("FAKE_EXTERNAL_URL"))
        except Exception as error:  # noqa: BLE001 - the probe reports any failure
            return {"ok": False, "error": f"{type(error).__name__}: {error}"}
        return {"ok": True}
    table, pay = _deps_for(os.environ["TABLE_NAME"], os.environ["FAKE_EXTERNAL_URL"])
    return process(event, table, pay)


def _deps_for(table_name, url):
    key = (table_name, url)
    if key not in _deps:
        _deps.clear()
        _deps[key] = (make_table(table_name), make_pay(url))
    return _deps[key]
