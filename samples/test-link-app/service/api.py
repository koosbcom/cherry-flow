"""The /api/* logic of Horta do Bairro, written against injected clients so the tests use fakes.

- GET  /api/harvests        the harvests, from the cache (Valkey) or else DynamoDB
- POST /api/orders          writes the order to DynamoDB, its receipt to S3, and puts it on the SQS queue `orders`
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
        self.table.put_item(Item=dict(order, pk=f"order#{order_id}", status="queued"))
        try:
            self.s3.put_object(Bucket=self.bucket, Key=f"orders/{order_id}.json",
                               Body=json.dumps(order).encode(), ContentType="application/json")
            self.sqs.send_message(QueueUrl=self.queue_url, MessageBody=json.dumps(order))
        except Exception as error:  # noqa: BLE001
            # The worker never sees this order, so it must not stay "queued".
            log.error("order %s not queued: %s", order_id, error)
            self.table.put_item(Item=dict(order, pk=f"order#{order_id}", status="not_queued",
                                          error=f"{type(error).__name__}: {error}"))
            return 503, {"error": "the order could not be queued", "order_id": order_id}
        return 201, dict(order, status="queued")

    def order(self, order_id):
        if not SAFE_ID.match(order_id):
            return 404, {"error": "no such order"}
        item = self.table.get_item(Key={"pk": f"order#{order_id}"}).get("Item")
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
