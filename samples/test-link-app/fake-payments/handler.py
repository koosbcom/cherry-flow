"""Fake payments provider for Horta do Bairro: a Lambda behind /fake-external/*.

It approves invented payments by a fixed rule and never opens a network connection, so no real provider or
secret is involved. Accepts Lambda function URL / API Gateway v2 events and ALB events.

- GET  /fake-external/health     {"status": "ok"}
- POST /fake-external/payments   {"order_id", "amount_cents"} -> approved when 1 <= amount_cents <= 50000
"""

import base64
import hashlib
import json

MAX_CENTS = 50_000


def _request(event):
    method = event.get("httpMethod") or event.get("requestContext", {}).get("http", {}).get("method", "")
    path = event.get("rawPath") or event.get("path") or ""
    body = event.get("body") or ""
    if event.get("isBase64Encoded"):
        body = base64.b64decode(body).decode("utf-8", "replace")
    return method.upper(), path.rstrip("/"), body


def _reply(status, body):
    # isBase64Encoded is required in every reply to the ALB.
    return {"statusCode": status, "headers": {"content-type": "application/json"}, "body": json.dumps(body),
            "isBase64Encoded": False}


def decide(order_id, amount_cents):
    if type(amount_cents) is not int or not 1 <= amount_cents <= MAX_CENTS:
        return {"status": "declined", "reason": "amount_out_of_range"}
    # The same order always gets the same payment id, so a retried call changes nothing.
    payment_id = "pay_" + hashlib.sha256(order_id.encode()).hexdigest()[:12]
    return {"status": "approved", "payment_id": payment_id}


def handler(event, context):
    method, path, body = _request(event)
    if path == "/fake-external/health":
        return _reply(200, {"status": "ok"}) if method == "GET" else _reply(405, {"error": "use GET"})
    if path == "/fake-external/payments":
        if method != "POST":
            return _reply(405, {"error": "use POST"})
        try:
            payload = json.loads(body)
        except ValueError:
            return _reply(400, {"error": "send a JSON object"})
        if not isinstance(payload, dict) or not isinstance(payload.get("order_id"), str) or not payload["order_id"]:
            return _reply(400, {"error": "order_id is missing"})
        return _reply(200, decide(payload["order_id"], payload.get("amount_cents")))
    return _reply(404, {"error": "not found"})
