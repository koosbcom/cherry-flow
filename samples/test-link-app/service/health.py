"""/api/health: proves each of the eight components answers, each reported as `ok` or its error."""

import json
import time
import urllib.parse
from concurrent.futures import ThreadPoolExecutor
from concurrent.futures import TimeoutError as FutureTimeout

COMPONENTS = ("web", "service", "function", "queue", "database", "cache", "storage", "external")
# Each check carries its own client timeout; this caps the whole report if one still hangs.
REPORT_TIMEOUT = 8


def external_route(base_url, route):
    """Returns <base_url without its trailing slash><route>. FAKE_EXTERNAL_URL must be http(s) with a host and
    no query or fragment; anything else raises ValueError before any call is made."""
    parts = urllib.parse.urlsplit(base_url or "")
    if parts.scheme not in ("http", "https") or not parts.hostname or parts.query or parts.fragment \
            or "?" in base_url or "#" in base_url:
        raise ValueError(f"FAKE_EXTERNAL_URL must be an http(s) URL with a host and no query or fragment: {base_url!r}")
    return urllib.parse.urlunsplit((parts.scheme, parts.netloc, parts.path.rstrip("/") + route, "", ""))


def _need(env, name):
    value = env.get(name)
    if not value:
        raise RuntimeError(f"{name} is not set")
    return value


def build_checks(env, *, lambda_client, sqs, dynamodb, s3, cache, http_get):
    """Returns {component: check}. A check returns on success and raises with the reason on failure."""

    def probe(variable):
        # Invokes the Lambda with {"healthcheck": true}: it runs its real code path without side effects, so a
        # missing page, a missing variable or a crash in the handler shows here, not just the function's state.
        def check():
            name = _need(env, variable)
            reply = lambda_client.invoke(FunctionName=name, InvocationType="RequestResponse",
                                         Payload=json.dumps({"healthcheck": True}).encode())
            try:
                payload = json.loads(reply["Payload"].read())
            except ValueError:
                payload = None
            if reply.get("FunctionError"):
                detail = payload if isinstance(payload, dict) else {}
                raise RuntimeError(f"{name}: {detail.get('errorType', reply['FunctionError'])}: "
                                   f"{detail.get('errorMessage', '')}")
            if not isinstance(payload, dict) or "ok" not in payload:
                raise RuntimeError(f"{name}: unexpected reply")
            if payload["ok"] is not True:
                raise RuntimeError(f"{name}: {payload.get('error', 'not ok')}")
        return check

    def queue():
        sqs.get_queue_attributes(QueueUrl=_need(env, "QUEUE_URL"), AttributeNames=["QueueArn"])

    def database():
        table = dynamodb.describe_table(TableName=_need(env, "TABLE_NAME"))["Table"]
        if table.get("TableStatus") != "ACTIVE":
            raise RuntimeError(f"{table.get('TableName')} is {table.get('TableStatus')}")

    def cache_check():
        if not cache.ping():
            raise RuntimeError("cache did not answer PONG")

    def storage():
        s3.head_bucket(Bucket=_need(env, "BUCKET_NAME"))

    def external():
        status, body = http_get(external_route(_need(env, "FAKE_EXTERNAL_URL"), "/fake-external/health"))
        if not 200 <= status < 300:
            raise RuntimeError(f"fake external answered {status}")
        if json.loads(body).get("status") != "ok":
            raise RuntimeError("fake external is not ok")

    return {
        "web": probe("WEB_FUNCTION_NAME"),
        # The service is the process answering this request.
        "service": lambda: None,
        "function": probe("WORKER_FUNCTION_NAME"),
        "queue": queue,
        "database": database,
        "cache": cache_check,
        "storage": storage,
        "external": external,
    }


def _run(check):
    try:
        check()
        return "ok"
    except Exception as error:  # noqa: BLE001 - the report shows any failure
        return f"{type(error).__name__}: {error}"


def report(checks):
    """Runs the checks side by side. Returns (HTTP status, {component: "ok" or the error})."""
    body = {}
    pool = ThreadPoolExecutor(max_workers=len(COMPONENTS))
    deadline = time.monotonic() + REPORT_TIMEOUT
    try:
        futures = {name: pool.submit(_run, checks[name]) for name in COMPONENTS if name in checks}
        for name in COMPONENTS:
            if name not in futures:
                body[name] = "error: no check"
                continue
            try:
                body[name] = futures[name].result(timeout=max(0, deadline - time.monotonic()))
            except FutureTimeout:
                body[name] = f"TimeoutError: no answer in {REPORT_TIMEOUT} s"
    finally:
        # Answer without waiting on a check that hangs past the cap.
        pool.shutdown(wait=False, cancel_futures=True)
    code = 200 if all(value == "ok" for value in body.values()) else 503
    return code, body
