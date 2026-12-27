"""The /api/* logic of Horta do Bairro, written against injected clients so the tests use fakes.

- GET  /api/harvests        the harvests, from the cache (Valkey) or else DynamoDB
- POST /api/orders          writes the order to DynamoDB, its receipt to S3, and puts it on the SQS queue `orders`;
                            when S3 fails it is `not_queued`, when SQS fails `queue_unknown` (a final worker status wins)
- GET  /api/orders/<id>     one order, with the status the worker wrote
"""

import json
import logging
import re
import uuid
from datetime import datetime, timezone
from decimal import Decimal

log = logging.getLogger("horta")

CACHE_KEY = "horta:harvests"
CACHE_SECONDS = 30
MAX_QUANTITY = 20
WORKER_FINAL = ("paid", "payment_declined")
SAFE_ID = re.compile(r"^[A-Za-z0-9-]{1,64}$")


def plain(value):
    """Turns the Decimals the DynamoDB resource returns into ints and floats."""
    if isinstance(value, Decimal):
        return int(value) if value == value.to_integral_value() else float(value)
    if isinstance(value, dict):
        return {k: plain(v) for k, v in value.items()}
    if isinstance(value, list):
        return [plain(v) for v in value]
    return value


def _condition_failed(error):
    return getattr(error, "response", {}).get("Error", {}).get("Code") == "ConditionalCheckFailedException"


def now_iso():
    return datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


class Api:
    def __init__(self, *, table, sqs, queue_url, s3, bucket, cache, new_id=lambda: str(uuid.uuid4()), clock=now_iso):
        self.table, self.sqs, self.queue_url = table, sqs, queue_url
        self.s3, self.bucket, self.cache = s3, bucket, cache
        self.new_id, self.clock = new_id, clock

    # Harvests

    def _scan_harvests(self):
        items, start = [], None
        while True:
            args = {"FilterExpression": "begins_with(pk, :p)", "ExpressionAttributeValues": {":p": "harvest#"}}
            if start:
                args["ExclusiveStartKey"] = start
            page = self.table.scan(**args)
            items.extend(plain(page.get("Items", [])))
            start = page.get("LastEvaluatedKey")
            if not start:
                return sorted(items, key=lambda item: item["pk"])

    def harvests(self):
        # The cache only speeds things up: when it fails, the list comes from DynamoDB.
        try:
            cached = self.cache.get(CACHE_KEY)
            if cached:
                return json.loads(cached)
        except Exception as error:  # noqa: BLE001
            log.warning("cache read failed: %s", error)
        items = self._scan_harvests()
        try:
            self.cache.set(CACHE_KEY, json.dumps(items), ex=CACHE_SECONDS)
        except Exception as error:  # noqa: BLE001
            log.warning("cache write failed: %s", error)
        return items

    # Orders

    def create_order(self, body):
        if not isinstance(body, dict):
            return 400, {"error": "send a JSON object"}
        harvest_id, quantity = body.get("harvest_id"), body.get("quantity")
        customer = str(body.get("customer") or "").strip()[:60]
        if not isinstance(harvest_id, str) or not SAFE_ID.match(harvest_id):
            return 400, {"error": "harvest_id is missing"}
        if type(quantity) is not int or not 1 <= quantity <= MAX_QUANTITY:
            return 400, {"error": f"quantity must be a whole number from 1 to {MAX_QUANTITY}"}
        if not customer:
            return 400, {"error": "customer is missing"}
        harvest = self.table.get_item(Key={"pk": f"harvest#{harvest_id}"}).get("Item")
        if not harvest:
            return 404, {"error": f"no harvest {harvest_id}"}
        harvest = plain(harvest)
        if quantity > harvest.get("stock", 0):
            return 409, {"error": f"only {harvest.get('stock', 0)} left"}

        order_id = self.new_id()
        order = {
            "order_id": order_id, "harvest_id": harvest_id, "customer": customer, "quantity": quantity,
            "total_cents": quantity * harvest["price_cents"], "created_at": self.clock(),
        }
        for value, variable in ((self.bucket, "BUCKET_NAME"), (self.queue_url, "QUEUE_URL")):
            if not value:
                raise RuntimeError(f"{variable} is not set")
        self.table.put_item(Item=dict(order, pk=f"order#{order_id}", status="queued"))
        try:
            self.s3.put_object(Bucket=self.bucket, Key=f"orders/{order_id}.json",
                               Body=json.dumps(order).encode(), ContentType="application/json")
        except Exception as error:  # noqa: BLE001
            # Nothing was sent, so the worker will never see this order.
            return self._not_queued(order, "not_queued", error)
        try:
            self.sqs.send_message(QueueUrl=self.queue_url, MessageBody=json.dumps(order))
        except Exception as error:  # noqa: BLE001
            # A timeout can come after SQS took the message, so the worker may still process it.
            return self._not_queued(order, "queue_unknown", error)
        return 201, dict(order, status="queued")

    def _not_queued(self, order, status, error):
        """Marks the order, unless the worker already wrote its own status, which always wins."""
        order_id = order["order_id"]
        log.error("order %s %s: %s", order_id, status, error)
        try:
            self.table.put_item(
                Item=dict(order, pk=f"order#{order_id}", status=status, error=f"{type(error).__name__}: {error}"),
                ConditionExpression="#s = :expected", ExpressionAttributeNames={"#s": "status"},
                ExpressionAttributeValues={":expected": "queued"},
            )
        except Exception as put_error:  # noqa: BLE001
            if not _condition_failed(put_error):
                raise
            # Only a final status from the worker means the order went through. Anything else, including this
            # same write retried by the SDK after its first reply was lost, is still a failed order.
            code, current = self.order(order_id)
            if code == 200 and current.get("status") in WORKER_FINAL:
                return 201, current
            return 503, {"error": "the order could not be queued", "order_id": order_id, "status": status}
        return 503, {"error": "the order could not be queued", "order_id": order_id, "status": status}

    def order(self, order_id):
        if not SAFE_ID.match(order_id):
            return 404, {"error": "no such order"}
        # A strong read: the page asks right after the order is written and right after the worker writes.
        item = self.table.get_item(Key={"pk": f"order#{order_id}"}, ConsistentRead=True).get("Item")
        if not item:
            return 404, {"error": "no such order"}
        item = plain(item)
        item.pop("pk", None)
        return 200, item

    def route(self, method, path, body):
        """Returns (status, JSON body) for /api/* other than /api/health."""
        path = path.split("?", 1)[0].rstrip("/")
        if path == "/api/harvests":
            return (200, {"harvests": self.harvests()}) if method == "GET" else (405, {"error": "use GET"})
        if path == "/api/orders":
            if method != "POST":
                return 405, {"error": "use POST"}
            try:
                parsed = json.loads(body or b"null")
            except ValueError:
                return 400, {"error": "send a JSON object"}
            return self.create_order(parsed)
        if path.startswith("/api/orders/"):
            return self.order(path[len("/api/orders/"):]) if method == "GET" else (405, {"error": "use GET"})
        return 404, {"error": "not found"}
