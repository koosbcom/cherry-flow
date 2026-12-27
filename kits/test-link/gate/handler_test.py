"""Tests for the e-mail gate (handler.py) with a fake access table, SES, KVS and secret, a fake clock and a fake wait.

Run from this folder: python3 -m unittest -v handler_test
No AWS account and no boto3 needed; nothing here sleeps.
"""

import base64
import hashlib
import hmac
import io
import json
import logging
import re
import unittest
from pathlib import Path
from urllib.parse import urlencode

import handler

HERE = Path(__file__).resolve().parent
VECTOR = json.loads((HERE.parent / "edge" / "cookie_vector.json").read_text(encoding="utf-8"))

KEY = VECTOR["key"]
ID = VECTOR["id"]
EXP = VECTOR["exp"]
NOW = EXP - 7 * 24 * 3600
SENDER = "no-reply@preview.example.test"
LISTED = "ana@exemplo.test"
OUTSIDER = "bia@exemplo.test"


def email_hash(address):
    return hashlib.sha256(address.strip().lower().encode()).hexdigest()


class ConditionFailed(Exception):
    """Stands in for botocore's ClientError with code ConditionalCheckFailedException."""

    def __init__(self):
        super().__init__("conditional check failed")
        self.response = {"Error": {"Code": "ConditionalCheckFailedException"}}


class NotFound(Exception):
    def __init__(self):
        super().__init__("not found")
        self.response = {"Error": {"Code": "ResourceNotFoundException"}}


# --- A small DynamoDB stand-in: typed values, and the expression grammar handler.py uses ---------------------------

def to_py(value):
    (kind, raw), = value.items()
    if kind == "S":
        return raw
    if kind == "N":
        return int(raw)
    if kind == "L":
        return [to_py(v) for v in raw]
    if kind == "SS":
        return set(raw)
    if kind == "M":
        return {k: to_py(v) for k, v in raw.items()}
    if kind == "BOOL":
        return raw
    raise AssertionError(f"unexpected type {kind}")


def to_typed(value):
    if isinstance(value, bool):
        return {"BOOL": value}
    if isinstance(value, int):
        return {"N": str(value)}
    if isinstance(value, str):
        return {"S": value}
    if isinstance(value, set):
        return {"SS": sorted(value)}
    if isinstance(value, list):
        return {"L": [to_typed(v) for v in value]}
    if isinstance(value, dict):
        return {"M": {k: to_typed(v) for k, v in value.items()}}
    raise AssertionError(f"unexpected value {value!r}")


MISSING = object()


class FakeTable:
    """Interprets SET / ADD / REMOVE clauses, if_not_exists, `a + :v`, and conditions with AND, OR, NOT, parentheses,
    attribute_exists, attribute_not_exists and comparisons, as DynamoDB does (a comparison on a missing attribute is
    false). Records every call so tests can read what was written."""

    def __init__(self, items):
        self.items = {k: json.loads(json.dumps(v, default=sorted)) for k, v in items.items()}
        for item in self.items.values():
            if isinstance(item.get("emailHashes"), list) and item.pop("_ss", False):
                item["emailHashes"] = set(item["emailHashes"])
        self.calls = []
        self.hooks = []

    def after(self, kind, text, action):
        """Runs action() once, right after the first later call of `kind` whose expression contains `text`
        (get_item matches any text). Stands in for a concurrent request landing between two steps."""
        self.hooks.append([kind, text, action])

    def _fire(self, kind, expression=""):
        for hook in list(self.hooks):
            if hook[0] == kind and hook[1] in expression:
                self.hooks.remove(hook)
                hook[2]()

    # client API ---------------------------------------------------------------------------------------------------
    def get_item(self, TableName, Key, ConsistentRead=False, **_):
        self.calls.append(("get_item", TableName, Key))
        item = self.items.get(to_py(Key["id"]))
        found = {} if item is None else {"Item": {k: to_typed(v) for k, v in item.items()}}
        self._fire("get_item")
        return found

    def update_item(self, TableName, Key, UpdateExpression, ExpressionAttributeValues=None,
                    ExpressionAttributeNames=None, ConditionExpression=None, **_):
        self.calls.append(("update_item", TableName, Key, UpdateExpression, ExpressionAttributeNames or {},
                           ExpressionAttributeValues or {}, ConditionExpression))
        used = UpdateExpression + " " + (ConditionExpression or "")
        for placeholder in list(ExpressionAttributeValues or {}) + list(ExpressionAttributeNames or {}):
            if not re.search(re.escape(placeholder) + r"(?![\w])", used):
                # DynamoDB answers ValidationException for a value or name the expressions never use.
                raise AssertionError(f"{placeholder} is unused in the expressions (DynamoDB would refuse this update)")
        key = to_py(Key["id"])
        names = ExpressionAttributeNames or {}
        values = {k: to_py(v) for k, v in (ExpressionAttributeValues or {}).items()}
        current = self.items.get(key)
        item = json.loads(json.dumps(current, default=list)) if current is not None else {"id": key}
        if current is not None and isinstance(current.get("emailHashes"), set):
            item["emailHashes"] = set(current["emailHashes"])
        if ConditionExpression and not self._cond(ConditionExpression, item if current is not None else {}, names, values):
            raise ConditionFailed()
        for clause, body in self._clauses(UpdateExpression):
            for part in self._split_top(body, ","):
                part = part.strip()
                if clause == "SET":
                    path, expr = (s.strip() for s in part.split("=", 1))
                    self._put(item, path, self._value(expr, item, names, values), names)
                elif clause == "ADD":
                    path, val = part.split()
                    old = self._get(item, path, names)
                    if isinstance(values[val], set):
                        self._put(item, path, (set() if old is MISSING else set(old)) | values[val], names)
                    else:
                        self._put(item, path, (0 if old is MISSING else old) + values[val], names)
                elif clause == "REMOVE":
                    self._remove(item, part, names)
        self.items[key] = item
        self._fire("update_item", UpdateExpression)
        return {}

    def put_item(self, **_):
        raise AssertionError("the gate must never overwrite a whole item")

    def delete_item(self, **_):
        raise AssertionError("the gate must never delete an item")

    # helpers ------------------------------------------------------------------------------------------------------
    @staticmethod
    def _clauses(expr):
        found = list(re.finditer(r"\b(SET|ADD|REMOVE)\b", expr))
        for i, m in enumerate(found):
            end = found[i + 1].start() if i + 1 < len(found) else len(expr)
            yield m.group(1), expr[m.end():end]

    @staticmethod
    def _split_top(text, sep):
        depth, start, out = 0, 0, []
        for i, ch in enumerate(text):
            if ch == "(":
                depth += 1
            elif ch == ")":
                depth -= 1
            elif ch == sep and depth == 0:
                out.append(text[start:i])
                start = i + 1
        out.append(text[start:])
        return out

    @staticmethod
    def _path(path, names):
        return [names.get(p, p) for p in path.strip().split(".")]

    def _get(self, item, path, names):
        node = item
        for part in self._path(path, names):
            if not isinstance(node, dict) or part not in node:
                return MISSING
            node = node[part]
        return node

    def _put(self, item, path, value, names):
        parts = self._path(path, names)
        node = item
        for part in parts[:-1]:
            if not isinstance(node.get(part), dict):
                raise AssertionError(f"document path {path} does not exist (DynamoDB would refuse this update)")
            node = node[part]
        node[parts[-1]] = value

    def _remove(self, item, path, names):
        parts = self._path(path, names)
        node = item
        for part in parts[:-1]:
            node = node.get(part, {})
        node.pop(parts[-1], None)

    def _value(self, expr, item, names, values):
        expr = expr.strip()
        m = re.fullmatch(r"if_not_exists\((.+),\s*(:\w+)\)", expr)
        if m:
            got = self._get(item, m.group(1), names)
            return values[m.group(2)] if got is MISSING else got
        if "+" in expr:
            a, b = (s.strip() for s in expr.split("+", 1))
            return self._value(a, item, names, values) + self._value(b, item, names, values)
        if expr.startswith(":"):
            return values[expr]
        got = self._get(item, expr, names)
        if got is MISSING:
            raise AssertionError(f"{expr} is missing (DynamoDB would refuse this update)")
        return got

    def _cond(self, expr, item, names, values):
        expr = expr.strip()
        while expr.startswith("(") and expr.endswith(")") and self._split_top(expr[1:-1], "\0") == [expr[1:-1]] \
                and self._balanced(expr[1:-1]):
            expr = expr[1:-1].strip()
        for word in (" OR ", " AND "):
            parts = self._split_words(expr, word)
            if len(parts) > 1:
                results = [self._cond(p, item, names, values) for p in parts]
                return any(results) if word == " OR " else all(results)
        if expr.startswith("NOT "):
            return not self._cond(expr[4:], item, names, values)
        m = re.fullmatch(r"contains\((.+),\s*(:\w+)\)", expr)
        if m:
            got = self._get(item, m.group(1), names)
            return got is not MISSING and values[m.group(2)] in got
        m = re.fullmatch(r"(attribute_exists|attribute_not_exists)\((.+)\)", expr)
        if m:
            present = self._get(item, m.group(2), names) is not MISSING
            return present if m.group(1) == "attribute_exists" else not present
        m = re.fullmatch(r"(.+?)\s*(<=|>=|<>|<|>|=)\s*(.+)", expr)
        if m:
            left = self._get(item, m.group(1), names) if not m.group(1).startswith(":") else values[m.group(1)]
            right = values[m.group(3)] if m.group(3).startswith(":") else self._get(item, m.group(3), names)
            if left is MISSING or right is MISSING:
                return False
            return {"<": left < right, ">": left > right, "<=": left <= right, ">=": left >= right,
                    "=": left == right, "<>": left != right}[m.group(2)]
        raise AssertionError(f"condition not understood: {expr}")

    @staticmethod
    def _balanced(text):
        depth = 0
        for ch in text:
            depth += ch == "("
            depth -= ch == ")"
            if depth < 0:
                return False
        return depth == 0

    def _split_words(self, text, word):
        depth, start, out, i = 0, 0, [], 0
        while i < len(text):
            ch = text[i]
            if ch == "(":
                depth += 1
            elif ch == ")":
                depth -= 1
            elif depth == 0 and text.startswith(word, i):
                out.append(text[start:i])
                i += len(word)
                start = i
                continue
            i += 1
        out.append(text[start:])
        return out


class FakeSes:
    def __init__(self, fail=False):
        self.sent = []
        self.fail = fail

    def send_email(self, **kwargs):
        if self.fail:
            raise RuntimeError(f"SES refused {kwargs['Destination']['ToAddresses'][0]}")
        self.sent.append(kwargs)
        return {"MessageId": "fake"}


class FakeKvs:
    def __init__(self, store=None):
        self.store = dict(store or {})
        self.puts = []

    def get_key(self, KvsARN, Key):
        if Key not in self.store:
            raise NotFound()
        return {"Key": Key, "Value": self.store[Key]}

    def describe_key_value_store(self, KvsARN):
        return {"ETag": "etag-1"}

    def put_key(self, KvsARN, Key, Value, IfMatch):
        self.puts.append((Key, IfMatch))
        self.store[Key] = Value
        return {"ETag": "etag-2"}


class FakeSecrets:
    def __init__(self, value=KEY):
        self.value = value
        self.reads = 0

    def get_secret_value(self, SecretId):
        self.reads += 1
        return {"SecretString": self.value}


class Clock:
    def __init__(self, now=NOW):
        self.now = now

    def __call__(self):
        return self.now


class Waits:
    def __init__(self):
        self.calls = []

    def __call__(self, seconds):
        self.calls.append(seconds)


def item(**over):
    base = {"id": ID, "mode": "emails", "exp": EXP, "emailHashes": [email_hash(LISTED)]}
    base.update(over)
    return base


class Tasks:
    """Stands in for the async self-invoke: records each task; the test gate runs them after the answer is made,
    as Lambda would in another invocation. With auto off, they wait for drain()."""

    def __init__(self, auto=True, before=None):
        self.items = []
        self.auto = auto
        self.before = before
        self.run = None

    def __call__(self, task):
        if self.before:
            self.before()
        self.items.append(json.loads(json.dumps(task)))

    def drain(self):
        results = []
        while self.items:
            results.append(self.run(self.items.pop(0)))
        return results


def build(items=None, ses=None, kvs=None, clock=None, waits=None, secret=None, tasks=None):
    table = FakeTable({ID: item()} if items is None else items)
    ses = ses or FakeSes()
    kvs = kvs if kvs is not None else FakeKvs()
    clock = clock or Clock()
    waits = waits or Waits()
    tasks = tasks or Tasks()
    gate = handler.Gate(
        dynamodb=table, ses=ses, kvs=kvs, secrets=secret or FakeSecrets(),
        table_name="access", kvs_arn="arn:aws:cloudfront::111122223333:key-value-store/kvs",
        secret_id="arn:aws:secretsmanager:us-east-1:111122223333:secret:gate", sender=SENDER,
        clock=clock, wait=waits, enqueue=tasks,
    )
    tasks.run = gate.handle

    def handle(request):
        response = tasks.run(request)
        if tasks.auto:
            tasks.drain()
        return response

    gate.handle = handle
    gate.tasks = tasks
    return gate, table, ses, kvs, clock, waits


def event(method="GET", path="/_cherry/login", form=None, gate_id=ID, b64=False, headers=None):
    hdrs = {"content-type": "application/x-www-form-urlencoded"}
    if gate_id is not None:
        hdrs["x-cherry-id"] = gate_id
    hdrs.update(headers or {})
    body = urlencode(form) if form is not None else None
    if body is not None and b64:
        body = base64.b64encode(body.encode()).decode()
    return {
        "version": "2.0", "rawPath": path, "rawQueryString": "", "headers": hdrs,
        "requestContext": {"http": {"method": method, "path": path}},
        "body": body, "isBase64Encoded": b64,
    }


def sent_code(ses):
    text = ses.sent[-1]["Message"]["Body"]["Text"]["Data"]
    return re.search(r"\b(\d{6})\b", text).group(1)


def header(response, name):
    for key, value in response.get("headers", {}).items():
        if key.lower() == name.lower():
            return value
    return None


class LoginPageTests(unittest.TestCase):
    def test_get_login_is_a_form_with_noindex(self):
        gate, *_ = build()
        response = gate.handle(event())
        self.assertEqual(response["statusCode"], 200)
        self.assertIn('name="robots" content="noindex"', response["body"])
        self.assertIn("<form", response["body"])
        self.assertIn('name="email"', response["body"])
        self.assertEqual(header(response, "x-robots-tag"), "noindex")
        self.assertEqual(header(response, "cache-control"), "no-store")
        self.assertTrue(header(response, "content-type").startswith("text/html"))

    def test_login_page_signs_the_post_body_for_the_function_url(self):
        # CloudFront OAC to a Lambda function URL only signs a POST whose body hash comes in x-amz-content-sha256.
        gate, *_ = build()
        body = gate.handle(event())["body"]
        self.assertIn("x-amz-content-sha256", body)
        self.assertIn("crypto.subtle.digest", body)

    def test_unknown_path_or_method_is_404(self):
        gate, *_ = build()
        self.assertEqual(gate.handle(event(path="/_cherry/other"))["statusCode"], 404)
        self.assertEqual(gate.handle(event(method="DELETE"))["statusCode"], 404)

    def test_missing_id_header_is_404(self):
        gate, *_ = build()
        self.assertEqual(gate.handle(event(gate_id=None))["statusCode"], 404)
        self.assertEqual(gate.handle(event(method="POST", form={"email": LISTED}, gate_id=None))["statusCode"], 404)


class RequestCodeTests(unittest.TestCase):
    def test_same_body_status_and_wait_inside_and_outside_the_list(self):
        gate_in, _, ses_in, _, _, waits_in = build()
        gate_out, _, ses_out, _, _, waits_out = build()
        inside = gate_in.handle(event("POST", form={"email": LISTED}))
        outside = gate_out.handle(event("POST", form={"email": OUTSIDER}))
        self.assertEqual(inside["statusCode"], outside["statusCode"])
        self.assertEqual(inside["body"], outside["body"])
        self.assertEqual(inside["headers"], outside["headers"])
        self.assertEqual(waits_in.calls, waits_out.calls)
        self.assertEqual(waits_in.calls, [handler.HOLD_SECONDS])
        self.assertEqual(handler.HOLD_SECONDS, 1.5)
        self.assertNotIn(LISTED, inside["body"])

    def test_slow_ses_does_not_change_the_answer_time(self):
        # F1: SES runs in a separate invocation, so a send over 1.5 s cannot stretch the answer for a listed address.
        clock_in, clock_out = Clock(), Clock()

        class Slow(FakeSes):
            def send_email(self, **kwargs):
                clock_in.now += 3
                return super().send_email(**kwargs)

        gate_in, _, ses_in, _, _, waits_in = build(ses=Slow(), clock=clock_in)
        gate_out, _, ses_out, _, _, waits_out = build(clock=clock_out)
        started = clock_in.now
        gate_in.handle(event("POST", form={"email": LISTED}))
        gate_out.handle(event("POST", form={"email": OUTSIDER}))
        self.assertEqual(waits_in.calls, [handler.HOLD_SECONDS])
        self.assertEqual(waits_out.calls, [handler.HOLD_SECONDS])
        self.assertEqual(len(ses_in.sent), 1)
        self.assertEqual(ses_out.sent, [])
        self.assertEqual(clock_in.now - started, 3, "the 3 s went to the background task, after the answer")

    def test_answer_does_no_table_or_ses_work(self):
        # Inside and outside the list the answer does the same thing: hand one task over, then hold.
        for address in (LISTED, OUTSIDER):
            tasks = Tasks(auto=False)
            gate, table, ses, kvs, _, waits = build(tasks=tasks)
            gate.handle(event("POST", form={"email": address}))
            self.assertEqual(table.calls, [], address)
            self.assertEqual(ses.sent, [], address)
            self.assertEqual(kvs.puts, [], address)
            self.assertEqual(len(tasks.items), 1)
            self.assertEqual(sorted(tasks.items[0]), ["at", "cherryGateTask", "email", "emailHash", "id", "rid"])
            self.assertEqual(waits.calls, [handler.HOLD_SECONDS])

    def test_post_never_calls_ses_and_answers_alike_when_ses_takes_3_s(self):
        # Decider, F1: the POST only normalises, hashes, makes a nonce, hands one task over and holds to 1.5 s.
        answers = {}
        for address in (LISTED, OUTSIDER):
            clock = Clock()

            class Slow(FakeSes):
                def send_email(self, **kwargs):
                    clock.now += 3
                    return super().send_email(**kwargs)

            tasks = Tasks(auto=False)
            gate, table, ses, _, _, waits = build(ses=Slow(), clock=clock, tasks=tasks)
            response = gate.handle(event("POST", form={"email": "  " + address.upper() + " "}))
            self.assertEqual(ses.sent, [], address)
            self.assertEqual(table.calls, [], address)
            self.assertEqual(len(tasks.items), 1)
            task = tasks.items[0]
            self.assertEqual(task["email"], address)
            self.assertEqual(task["emailHash"], email_hash(address))
            self.assertRegex(task["rid"], r"^[0-9a-f]{32}$")
            answers[address] = (response["statusCode"], response["body"], response["headers"], waits.calls, gate, ses)
        listed, outsider = answers[LISTED], answers[OUTSIDER]
        self.assertEqual(listed[:4], outsider[:4])
        self.assertEqual(listed[3], [handler.HOLD_SECONDS])
        listed[4].tasks.drain()
        outsider[4].tasks.drain()
        self.assertEqual(len(listed[5].sent), 1)
        self.assertEqual(outsider[5].sent, [])

    def test_quota_dedupe_and_code_are_one_conditional_update(self):
        # Decider, F7: one UpdateItem charges the quota, records rid in reqIds and writes the code.
        tasks = Tasks(auto=False)
        gate, table, ses, *_ = build(tasks=tasks)
        gate.handle(event("POST", form={"email": LISTED}))
        rid = tasks.items[0]["rid"]
        tasks.drain()
        charges = [c for c in table.calls if c[0] == "update_item" and "gateSends" in c[3]]
        self.assertEqual(len(charges), 1)
        _, _, _, expression, names, values, condition = charges[0]
        self.assertIn("gateCodes.#h", expression)
        self.assertIn("reqIds", expression)
        self.assertIn("NOT contains(reqIds, :rid)", condition)
        self.assertIn("contains(emailHashes, :mh)", condition)
        self.assertEqual(table.items[ID]["reqIds"], {rid})
        self.assertEqual(len(ses.sent), 1)

    def test_req_ids_are_cleared_when_the_hour_resets(self):
        tasks = Tasks(auto=False)
        gate, table, ses, _, clock, _ = build(tasks=tasks)
        for _ in range(2):
            gate.handle(event("POST", form={"email": LISTED}))
        tasks.drain()
        self.assertEqual(len(table.items[ID]["reqIds"]), 2)
        clock.now += 3600
        gate.handle(event("POST", form={"email": LISTED}))
        rid = tasks.items[0]["rid"]
        tasks.drain()
        self.assertEqual(table.items[ID]["reqIds"], {rid})
        self.assertEqual(len(table.items[ID]["prevReqIds"] - {"-"}), 2)
        self.assertEqual(table.items[ID]["gateSends"], 1)
        self.assertEqual(len(ses.sent), 3)

    def test_a_task_whose_hash_does_not_match_its_email_does_nothing(self):
        tasks = Tasks(auto=False)
        gate, table, ses, *_ = build(tasks=tasks)
        gate.handle(event("POST", form={"email": LISTED}))
        tasks.items[0]["emailHash"] = email_hash(OUTSIDER)
        tasks.drain()
        self.assertEqual(ses.sent, [])
        self.assertNotIn("gateSends", table.items[ID])

    def test_a_redelivery_across_the_window_change_sends_nothing(self):
        # Verifier, round 4: A is handled 1 s before the hour ends, B opens the next hour, then A is delivered again.
        tasks = Tasks(auto=False)
        gate, table, ses, _, clock, _ = build(tasks=tasks)
        gate.handle(event("POST", form={"email": LISTED}))
        tasks.drain()
        clock.now = NOW + 3599
        gate.handle(event("POST", form={"email": LISTED}))
        task_a = json.loads(json.dumps(tasks.items[0]))
        tasks.drain()
        first_a = sent_code(ses)
        clock.now = NOW + 3600
        gate.handle(event("POST", form={"email": OUTSIDER}))
        tasks.drain()
        self.assertEqual(table.items[ID]["gateSends"], 1)
        clock.now = NOW + 3601
        tasks.run(task_a)
        self.assertEqual(len(ses.sent), 2)
        self.assertEqual(table.items[ID]["gateSends"], 1)
        self.assertEqual(gate.handle(event("POST", form={"email": LISTED, "code": first_a}))["statusCode"], 302)

    def test_a_task_older_than_the_redelivery_limit_does_nothing(self):
        # Lambda keeps an async event at most MaximumEventAgeInSeconds; anything older is not a real delivery.
        tasks = Tasks(auto=False)
        gate, table, ses, _, clock, _ = build(tasks=tasks)
        gate.handle(event("POST", form={"email": LISTED}))
        clock.now += handler.MAX_TASK_AGE + 1
        tasks.drain()
        self.assertEqual(ses.sent, [])
        self.assertNotIn("gateSends", table.items[ID])
        self.assertLess(handler.MAX_TASK_AGE, handler.WINDOW_SECONDS)

    def test_a_task_delivered_twice_sends_once_and_counts_once(self):
        # F7: Lambda may deliver one async event more than once. The second delivery must change nothing.
        tasks = Tasks(auto=False)
        gate, table, ses, *_ = build(tasks=tasks)
        gate.handle(event("POST", form={"email": LISTED}))
        task = tasks.items[0]
        tasks.run(json.loads(json.dumps(task)))
        first = sent_code(ses)
        tasks.run(json.loads(json.dumps(task)))
        self.assertEqual(len(ses.sent), 1)
        self.assertEqual(table.items[ID]["gateSends"], 1)
        self.assertEqual(gate.handle(event("POST", form={"email": LISTED, "code": first}))["statusCode"], 302)

    def test_a_duplicate_outside_the_list_counts_once(self):
        tasks = Tasks(auto=False)
        gate, table, *_ = build(tasks=tasks)
        gate.handle(event("POST", form={"email": OUTSIDER}))
        task = tasks.items[0]
        for _ in range(3):
            tasks.run(json.loads(json.dumps(task)))
        self.assertEqual(table.items[ID]["gateSends"], 1)

    def test_each_post_gets_its_own_request_id(self):
        tasks = Tasks(auto=False)
        gate, table, ses, *_ = build(tasks=tasks)
        gate.handle(event("POST", form={"email": LISTED}))
        gate.handle(event("POST", form={"email": LISTED}))
        self.assertNotEqual(tasks.items[0]["rid"], tasks.items[1]["rid"])
        tasks.drain()
        self.assertEqual(len(ses.sent), 2)
        self.assertEqual(table.items[ID]["gateSends"], 2)

    def test_a_task_without_a_request_id_does_nothing(self):
        gate, table, ses, *_ = build()
        gate.tasks.run({"cherryGateTask": "send", "id": ID, "email": LISTED})
        self.assertEqual(ses.sent, [])
        self.assertNotIn("gateSends", table.items[ID])

    def test_wait_is_what_is_left_of_the_hold(self):
        clock = Clock()

        def slow_handoff():
            clock.now += 0.4

        gate, _, _, _, _, waits = build(clock=clock, tasks=Tasks(before=slow_handoff))
        gate.handle(event("POST", form={"email": LISTED}))
        self.assertEqual(len(waits.calls), 1)
        self.assertAlmostEqual(waits.calls[0], 1.1, places=5)

    def test_failed_handoff_answers_the_same(self):
        def broken():
            raise RuntimeError("lambda throttled")

        gate, _, ses, _, _, waits = build(tasks=Tasks(before=broken))
        reference, *_ = build()
        failed = gate.handle(event("POST", form={"email": LISTED}))
        normal = reference.handle(event("POST", form={"email": OUTSIDER}))
        self.assertEqual((failed["statusCode"], failed["body"]), (normal["statusCode"], normal["body"]))
        self.assertEqual(waits.calls, [handler.HOLD_SECONDS])
        self.assertEqual(ses.sent, [])

    def test_a_task_never_comes_from_a_function_url_request(self):
        gate, _, ses, *_ = build()
        forged = event("POST", form={"email": LISTED})
        forged["headers"]["cherryGateTask"] = "send"
        forged["body"] = "cherryGateTask=send&email=" + LISTED
        gate.handle(forged)
        self.assertEqual(len(ses.sent), 1, "the form is a normal request; only the task it queues sends")

    def test_code_is_not_sent_when_the_entry_changes_before_it_is_saved(self):
        # F4: the entry is read, then deleted, moved to link mode or the address leaves the list before the code is
        # written. No code is saved and no e-mail goes out.
        changes = (
            lambda t: t.items.pop(ID),
            lambda t: t.items[ID].update(mode="link"),
            lambda t: t.items[ID].update(emailHashes=[]),
        )
        for change in changes:
            gate, table, ses, *_ = build()
            table.after("get_item", "", lambda: change(table))
            gate.handle(event("POST", form={"email": LISTED}))
            self.assertEqual(ses.sent, [])
            self.assertNotIn(email_hash(LISTED), (table.items.get(ID) or {}).get("gateCodes", {}))

    def test_code_request_writes_the_kvs_key_first(self):
        # F2: by the time the code arrives by e-mail, __hmac has had time to reach the edge.
        gate, _, ses, kvs, *_ = build()
        gate.handle(event("POST", form={"email": LISTED}))
        self.assertEqual(kvs.store.get("__hmac"), KEY)
        self.assertEqual(len(ses.sent), 1)

    def test_no_code_goes_out_while_the_kvs_key_cannot_be_written(self):
        class BrokenKvs(FakeKvs):
            def describe_key_value_store(self, KvsARN):
                raise RuntimeError("throttled")

        gate, table, ses, *_ = build(kvs=BrokenKvs())
        gate.handle(event("POST", form={"email": LISTED}))
        self.assertEqual(ses.sent, [])

    def test_only_a_listed_email_reaches_ses(self):
        gate, _, ses, *_ = build()
        gate.handle(event("POST", form={"email": OUTSIDER}))
        self.assertEqual(ses.sent, [])
        gate.handle(event("POST", form={"email": "  ANA@Exemplo.TEST "}))
        self.assertEqual(len(ses.sent), 1)
        message = ses.sent[0]
        self.assertEqual(message["Source"], SENDER)
        self.assertEqual(message["Destination"], {"ToAddresses": [LISTED]})
        self.assertRegex(message["Message"]["Body"]["Text"]["Data"], r"\b\d{6}\b")

    def test_email_hashes_as_a_string_set_work_too(self):
        table_items = {ID: dict(item(emailHashes=[email_hash(LISTED)]), _ss=True)}
        gate, table, ses, *_ = build(items=table_items)
        self.assertIsInstance(table.items[ID]["emailHashes"], set)
        gate.handle(event("POST", form={"email": LISTED}))
        self.assertEqual(len(ses.sent), 1)

    def test_base64_body_is_read(self):
        gate, _, ses, *_ = build()
        gate.handle(event("POST", form={"email": LISTED}, b64=True))
        self.assertEqual(len(ses.sent), 1)

    def test_code_is_stored_as_a_hash_with_ten_minutes_and_no_tries(self):
        gate, table, ses, *_ = build()
        gate.handle(event("POST", form={"email": LISTED}))
        code = sent_code(ses)
        stored = table.items[ID]["gateCodes"][email_hash(LISTED)]
        self.assertNotIn(code, json.dumps(table.items[ID], default=list))
        self.assertEqual(stored["exp"], NOW + 600)
        self.assertEqual(stored["tries"], 0)
        self.assertEqual(len(stored["hash"]), 64)

    def test_updates_are_partial_and_never_touch_mode_exp_or_email_hashes(self):
        gate, table, ses, *_ = build()
        before = {k: table.items[ID][k] for k in ("mode", "exp", "emailHashes")}
        gate.handle(event("POST", form={"email": LISTED}))
        gate.handle(event("POST", form={"email": LISTED, "code": sent_code(ses)}))
        gate.handle(event("POST", form={"email": LISTED, "code": "000000"}))
        self.assertEqual({k: table.items[ID][k] for k in ("mode", "exp", "emailHashes")}, before)
        updates = [c for c in table.calls if c[0] == "update_item"]
        self.assertTrue(updates)
        for _, _, _, expression, names, _, condition in updates:
            written = re.sub(r"#\w+", lambda m: names.get(m.group(0), m.group(0)), expression)
            for protected in ("mode", "exp", "emailHashes"):
                self.assertIsNone(re.search(rf"(SET|ADD|REMOVE|,)\s*{protected}\b", written), written)
            self.assertIn("attribute_exists(id)", condition or "", "an update must never create an item")

    def test_unknown_id_creates_nothing_and_answers_the_same(self):
        gate, table, ses, _, _, waits = build(items={})
        response = gate.handle(event("POST", form={"email": LISTED}))
        reference, *_ = build()
        self.assertEqual(response["body"], reference.handle(event("POST", form={"email": OUTSIDER}))["body"])
        self.assertEqual(table.items, {})
        self.assertEqual(ses.sent, [])
        self.assertEqual(waits.calls, [handler.HOLD_SECONDS])

    def test_link_mode_or_expired_entry_sends_nothing(self):
        for entry in (item(mode="link"), item(exp=NOW)):
            gate, _, ses, *_ = build(items={ID: entry})
            gate.handle(event("POST", form={"email": LISTED}))
            self.assertEqual(ses.sent, [], entry)

    def test_sixth_request_in_the_hour_answers_the_same_and_sends_nothing(self):
        gate, _, ses, _, clock, waits = build()
        first = gate.handle(event("POST", form={"email": LISTED}))
        for _ in range(4):
            clock.now += 60
            gate.handle(event("POST", form={"email": LISTED}))
        self.assertEqual(len(ses.sent), 5)
        clock.now += 60
        sixth = gate.handle(event("POST", form={"email": LISTED}))
        self.assertEqual(len(ses.sent), 5)
        self.assertEqual((sixth["statusCode"], sixth["body"], sixth["headers"]),
                         (first["statusCode"], first["body"], first["headers"]))
        self.assertEqual(waits.calls[-1], handler.HOLD_SECONDS)

    def test_requests_outside_the_list_count_toward_the_hour(self):
        gate, _, ses, _, clock, _ = build()
        for _ in range(5):
            gate.handle(event("POST", form={"email": OUTSIDER}))
        gate.handle(event("POST", form={"email": LISTED}))
        self.assertEqual(ses.sent, [])

    def test_a_new_hour_allows_requests_again(self):
        gate, _, ses, _, clock, _ = build()
        for _ in range(6):
            gate.handle(event("POST", form={"email": LISTED}))
        self.assertEqual(len(ses.sent), 5)
        clock.now += 3600
        gate.handle(event("POST", form={"email": LISTED}))
        self.assertEqual(len(ses.sent), 6)

    def test_ses_failure_answers_the_same(self):
        gate, *_ = build(ses=FakeSes(fail=True))
        reference, *_ = build()
        failed = gate.handle(event("POST", form={"email": LISTED}))
        normal = reference.handle(event("POST", form={"email": OUTSIDER}))
        self.assertEqual((failed["statusCode"], failed["body"]), (normal["statusCode"], normal["body"]))

    def test_table_failure_answers_the_same_and_still_waits(self):
        class Broken(FakeTable):
            def get_item(self, **kwargs):
                raise RuntimeError("throttled")

        gate, _, ses, _, _, waits = build()
        gate.dynamodb = Broken({})
        reference, *_ = build()
        failed = gate.handle(event("POST", form={"email": LISTED}))
        normal = reference.handle(event("POST", form={"email": OUTSIDER}))
        self.assertEqual((failed["statusCode"], failed["body"]), (normal["statusCode"], normal["body"]))
        self.assertEqual(waits.calls, [handler.HOLD_SECONDS])

    def test_oversized_or_empty_email_answers_the_same(self):
        gate, _, ses, *_ = build()
        reference, *_ = build()
        normal = reference.handle(event("POST", form={"email": OUTSIDER}))
        for form in ({"email": ""}, {}, {"email": "x" * 10000}):
            response = gate.handle(event("POST", form=form))
            self.assertEqual((response["statusCode"], response["body"]), (normal["statusCode"], normal["body"]))
        self.assertEqual(ses.sent, [])


class VerifyCodeTests(unittest.TestCase):
    def request_code(self, **kw):
        parts = build(**kw)
        gate, _, ses, *_ = parts
        gate.handle(event("POST", form={"email": LISTED}))
        return parts, sent_code(ses)

    def test_right_code_sets_the_cookie_and_redirects(self):
        (gate, *_), code = self.request_code()
        response = gate.handle(event("POST", form={"email": LISTED, "code": code}))
        self.assertEqual(response["statusCode"], 302)
        self.assertEqual(header(response, "location"), "/")
        cookie = response["cookies"][0]
        self.assertTrue(cookie.startswith("cf_preview="))
        for flag in ("HttpOnly", "Secure", "SameSite=Lax", "Path=/"):
            self.assertIn(flag, cookie)

    def test_cookie_matches_cookie_vector_json(self):
        self.assertEqual(handler.cookie_value(KEY, ID, EXP), VECTOR["cookie"])
        (gate, *_), code = self.request_code()
        response = gate.handle(event("POST", form={"email": LISTED, "code": code}))
        cookie = response["cookies"][0]
        self.assertEqual(cookie.split(";")[0], f"cf_preview={VECTOR['cookie']}")
        self.assertIn(f"Max-Age={EXP - NOW}", cookie)
        self.assertIn("Expires=", cookie)

    def test_code_is_single_use(self):
        (gate, *_), code = self.request_code()
        self.assertEqual(gate.handle(event("POST", form={"email": LISTED, "code": code}))["statusCode"], 302)
        self.assertNotEqual(gate.handle(event("POST", form={"email": LISTED, "code": code}))["statusCode"], 302)

    def test_wrong_code_is_refused_without_a_cookie(self):
        (gate, *_), code = self.request_code()
        wrong = "%06d" % ((int(code) + 1) % 1000000)
        response = gate.handle(event("POST", form={"email": LISTED, "code": wrong}))
        self.assertNotEqual(response["statusCode"], 302)
        self.assertFalse(response.get("cookies"))

    def test_expired_code_is_refused(self):
        (gate, _, _, _, clock, _), code = self.request_code()
        clock.now += 600
        response = gate.handle(event("POST", form={"email": LISTED, "code": code}))
        self.assertNotEqual(response["statusCode"], 302)
        self.assertFalse(response.get("cookies"))

    def test_code_just_before_expiry_is_accepted(self):
        (gate, _, _, _, clock, _), code = self.request_code()
        clock.now += 599
        self.assertEqual(gate.handle(event("POST", form={"email": LISTED, "code": code}))["statusCode"], 302)

    def test_sixth_try_is_refused_even_with_the_right_code(self):
        (gate, table, *_), code = self.request_code()
        wrong = "%06d" % ((int(code) + 1) % 1000000)
        for _ in range(5):
            self.assertNotEqual(gate.handle(event("POST", form={"email": LISTED, "code": wrong}))["statusCode"], 302)
        self.assertEqual(table.items[ID]["gateCodes"][email_hash(LISTED)]["tries"], 5)
        response = gate.handle(event("POST", form={"email": LISTED, "code": code}))
        self.assertNotEqual(response["statusCode"], 302)
        self.assertFalse(response.get("cookies"))

    def test_fifth_try_with_the_right_code_is_accepted(self):
        (gate, *_), code = self.request_code()
        wrong = "%06d" % ((int(code) + 1) % 1000000)
        for _ in range(4):
            gate.handle(event("POST", form={"email": LISTED, "code": wrong}))
        self.assertEqual(gate.handle(event("POST", form={"email": LISTED, "code": code}))["statusCode"], 302)

    def test_code_for_another_email_is_refused(self):
        (gate, *_), code = self.request_code()
        response = gate.handle(event("POST", form={"email": OUTSIDER, "code": code}))
        self.assertNotEqual(response["statusCode"], 302)

    def test_code_is_refused_after_the_entry_leaves_emails_mode_or_the_list(self):
        for change in ({"mode": "link"}, {"emailHashes": []}, {"exp": NOW}):
            (gate, table, *_), code = self.request_code()
            table.items[ID].update(change)
            self.assertNotEqual(gate.handle(event("POST", form={"email": LISTED, "code": code}))["statusCode"], 302,
                                change)

    def test_refusals_look_the_same(self):
        (gate, _, _, _, clock, _), code = self.request_code()
        wrong = "%06d" % ((int(code) + 1) % 1000000)
        a = gate.handle(event("POST", form={"email": LISTED, "code": wrong}))
        b = gate.handle(event("POST", form={"email": OUTSIDER, "code": wrong}))
        c = gate.handle(event("POST", form={"email": LISTED, "code": "abc"}))
        self.assertEqual({(r["statusCode"], r["body"]) for r in (a, b, c)}, {(a["statusCode"], a["body"])})

    def test_kvs_gets_the_key_from_the_secret_when_missing(self):
        kvs = FakeKvs()
        (gate, *_), code = self.request_code(kvs=kvs)
        self.assertEqual(kvs.store["__hmac"], KEY)
        self.assertEqual(kvs.puts, [("__hmac", "etag-1")])

    def test_kvs_key_is_left_alone_when_present(self):
        kvs = FakeKvs({"__hmac": KEY})
        (gate, *_), code = self.request_code(kvs=kvs)
        gate.handle(event("POST", form={"email": LISTED, "code": code}))
        self.assertEqual(kvs.puts, [])

    def test_missing_kvs_key_does_not_spend_the_code(self):
        # F2: the key vanished (or never got there): write it, ask him to try again, and keep the code and its tries.
        kvs = FakeKvs()
        (gate, table, *_), code = self.request_code(kvs=kvs)
        del kvs.store["__hmac"]
        first = gate.handle(event("POST", form={"email": LISTED, "code": code}))
        self.assertNotEqual(first["statusCode"], 302)
        self.assertFalse(first.get("cookies"))
        self.assertEqual(table.items[ID]["gateCodes"][email_hash(LISTED)]["tries"], 0)
        self.assertEqual(kvs.store["__hmac"], KEY)
        self.assertEqual(gate.handle(event("POST", form={"email": LISTED, "code": code}))["statusCode"], 302)

    def test_kvs_failure_does_not_spend_the_code(self):
        class FlakyKvs(FakeKvs):
            broken = False

            def get_key(self, KvsARN, Key):
                if self.broken:
                    raise RuntimeError("throttled")
                return super().get_key(KvsARN, Key)

        kvs = FlakyKvs({"__hmac": KEY})
        (gate, table, *_), code = self.request_code(kvs=kvs)
        kvs.broken = True
        failed = gate.handle(event("POST", form={"email": LISTED, "code": code}))
        self.assertNotEqual(failed["statusCode"], 302)
        self.assertEqual(table.items[ID]["gateCodes"][email_hash(LISTED)]["tries"], 0)
        kvs.broken = False
        self.assertEqual(gate.handle(event("POST", form={"email": LISTED, "code": code}))["statusCode"], 302)

    def test_kvs_wait_page_is_the_same_for_everyone(self):
        # The "try again" answer comes before the code is looked at, so it says nothing about the list.
        kvs = FakeKvs()
        (gate, *_), code = self.request_code(kvs=kvs)
        del kvs.store["__hmac"]
        listed = gate.handle(event("POST", form={"email": LISTED, "code": code}))
        del kvs.store["__hmac"]
        outsider = gate.handle(event("POST", form={"email": OUTSIDER, "code": "123456"}))
        self.assertEqual((listed["statusCode"], listed["body"]), (outsider["statusCode"], outsider["body"]))

    # F2: the KVS API shows the key before every edge location has it.
    def cookie_from(self, response):
        return response["cookies"][0].split(";")[0].split("=", 1)[1]

    def login_with_cookie(self, gate, value, style="cookies"):
        request = event()
        if style == "cookies":
            request["cookies"] = ["other=1", f"cf_preview={value}"]
        else:
            request["headers"]["cookie"] = f"other=1; cf_preview={value}"
        return gate.handle(request)

    def test_bounced_back_with_a_valid_cookie_waits_for_the_edge_instead_of_asking_again(self):
        # The viewer refused the fresh cookie (the key has not reached this edge yet) and sent him to the login page.
        # The gate sees the cookie is good, so it keeps him signed in and retries / until the edge catches up.
        (gate, *_), code = self.request_code()
        granted = gate.handle(event("POST", form={"email": LISTED, "code": code}))
        value = self.cookie_from(granted)
        self.assertEqual(value, VECTOR["cookie"])
        for style in ("cookies", "header"):
            response = self.login_with_cookie(gate, value, style)
            self.assertEqual(response["statusCode"], 200)
            self.assertNotIn("<form", response["body"])
            self.assertIn('http-equiv="refresh"', response["body"])
            self.assertIn("url=/", response["body"])
            self.assertEqual(header(response, "x-robots-tag"), "noindex")
            self.assertEqual(header(response, "cache-control"), "no-store")

    def test_a_wrong_or_stale_cookie_gets_the_login_form(self):
        gate, table, _, _, clock, _ = build()
        other = handler.cookie_value(KEY, "another-id", EXP)
        for value in (other, "", "x" * 64, VECTOR["cookie"][:-1] + "0"):
            self.assertIn("<form", self.login_with_cookie(gate, value)["body"], value)
        clock.now = EXP
        self.assertIn("<form", self.login_with_cookie(gate, VECTOR["cookie"])["body"])
        clock.now = NOW
        table.items[ID]["mode"] = "link"
        self.assertIn("<form", self.login_with_cookie(gate, VECTOR["cookie"])["body"])

    def test_cookie_check_failure_falls_back_to_the_login_form(self):
        class Broken(FakeTable):
            def get_item(self, **kwargs):
                raise RuntimeError("throttled")

        gate, *_ = build()
        gate.dynamodb = Broken({})
        response = self.login_with_cookie(gate, VECTOR["cookie"])
        self.assertEqual(response["statusCode"], 200)
        self.assertIn("<form", response["body"])

    # F3: concurrent requests on the same address.
    def test_a_check_never_removes_a_code_issued_meanwhile(self):
        for step in ("get_item", "tries"):
            (gate, table, ses, *_), old = self.request_code()
            kind = "get_item" if step == "get_item" else "update_item"
            table.after(kind, "" if step == "get_item" else "tries",
                        lambda: gate.handle(event("POST", form={"email": LISTED})))
            response = gate.handle(event("POST", form={"email": LISTED, "code": old}))
            self.assertNotEqual(response["statusCode"], 302, step)
            new = sent_code(ses)
            self.assertEqual(len(ses.sent), 2)
            self.assertIn(email_hash(LISTED), table.items[ID]["gateCodes"], step)
            self.assertEqual(gate.handle(event("POST", form={"email": LISTED, "code": new}))["statusCode"], 302, step)

    def test_two_checks_with_the_same_code_let_only_one_in(self):
        (gate, table, *_), code = self.request_code()
        second = []
        table.after("update_item", "tries",
                    lambda: second.append(gate.handle(event("POST", form={"email": LISTED, "code": code}))))
        first = gate.handle(event("POST", form={"email": LISTED, "code": code}))
        statuses = sorted([first["statusCode"], second[0]["statusCode"]])
        self.assertEqual(statuses, [200, 302])

class LoggingTests(unittest.TestCase):
    def test_logs_hold_no_email_code_or_id(self):
        stream = io.StringIO()
        capture = logging.StreamHandler(stream)
        capture.setLevel(logging.DEBUG)
        root = logging.getLogger()
        root.addHandler(capture)
        old_level = root.level
        root.setLevel(logging.DEBUG)
        try:
            gate, _, ses, _, clock, _ = build()
            gate.handle(event())
            gate.handle(event("POST", form={"email": LISTED}))
            code = sent_code(ses)
            gate.handle(event("POST", form={"email": OUTSIDER}))
            gate.handle(event("POST", form={"email": LISTED, "code": "000001"}))
            gate.handle(event("POST", form={"email": LISTED, "code": code}))
            failing, *_ = build(ses=FakeSes(fail=True))
            failing.handle(event("POST", form={"email": LISTED}))
        finally:
            root.removeHandler(capture)
            root.setLevel(old_level)
        text = stream.getvalue()
        self.assertTrue(text.strip(), "the gate should log something")
        for secret in (LISTED, OUTSIDER, code, ID, email_hash(LISTED), KEY, VECTOR["cookie"]):
            self.assertNotIn(secret, text)


class EntryPointTests(unittest.TestCase):
    def test_lambda_handler_uses_the_configured_gate(self):
        gate, *_ = build()
        old = handler._GATE
        handler._GATE = gate
        try:
            self.assertEqual(handler.handler(event(), None)["statusCode"], 200)
        finally:
            handler._GATE = old

    def test_sender_comes_from_the_environment(self):
        env = {"SENDER": SENDER, "ACCESS_TABLE": "t", "KVS_ARN": "k", "SECRET_ARN": "s"}
        settings = handler.settings_from(env)
        self.assertEqual(settings["sender"], SENDER)
        with self.assertRaises(KeyError):
            handler.settings_from({k: v for k, v in env.items() if k != "SENDER"})

    def test_never_sends_from_the_inbox_domain(self):
        env = {"SENDER": "no-reply@inbox.preview.example.test", "ACCESS_TABLE": "t", "KVS_ARN": "k",
               "SECRET_ARN": "s"}
        with self.assertRaises(ValueError):
            handler.settings_from(env)

    def test_zip_requirements_bring_the_crt_for_sigv4a(self):
        # F2: the KeyValueStore API signs with SigV4A, which botocore only does with awscrt; Lambda's bundled boto3
        # has no awscrt, so the gate's zip carries its own boto3 and botocore[crt].
        lines = [l.strip() for l in (HERE / "requirements.txt").read_text(encoding="utf-8").splitlines()
                 if l.strip() and not l.startswith("#")]
        self.assertTrue(any(re.fullmatch(r"botocore\[crt\]==[\d.]+", l) for l in lines), lines)
        self.assertTrue(any(re.fullmatch(r"boto3==[\d.]+", l) for l in lines), lines)

    def test_default_gate_refuses_to_start_without_the_crt(self):
        with self.assertRaises(RuntimeError):
            handler.require_crt(False)
        handler.require_crt(True)

    def test_task_handoff_is_an_async_self_invoke(self):
        calls = []

        class FakeLambda:
            def invoke(self, **kwargs):
                calls.append(kwargs)
                return {"StatusCode": 202}

        handoff = handler.self_invoke(FakeLambda(), "gate-fn")
        handoff({"cherryGateTask": "send", "id": ID, "email": LISTED})
        self.assertEqual(calls[0]["FunctionName"], "gate-fn")
        self.assertEqual(calls[0]["InvocationType"], "Event")
        self.assertEqual(json.loads(calls[0]["Payload"]), {"cherryGateTask": "send", "id": ID, "email": LISTED})

    def test_handler_imports_only_the_standard_library_and_boto3(self):
        source = (HERE / "handler.py").read_text(encoding="utf-8")
        modules = set(re.findall(r"^\s*(?:import|from)\s+([a-zA-Z_][\w]*)", source, re.M))
        allowed = {"base64", "hashlib", "hmac", "html", "json", "logging", "os", "secrets", "time", "urllib", "uuid",
                   "email", "boto3", "botocore", "datetime"}
        self.assertLessEqual(modules, allowed)


if __name__ == "__main__":
    unittest.main()
