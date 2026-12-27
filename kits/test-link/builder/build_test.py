"""Tests for cherry-preview-builder (build.py) with in-memory fakes of every AWS client, the shell, HTTP and a fixed clock.

Run from this folder: python3 -m unittest -v build_test   (scripts/test-link-tests.sh does this).
The sample app samples/test-link-app (its cherry-preview.json included) is the fixture. Every id, e-mail and hash
below is invented.
"""
import email.message
import io
import json
import os
import re
import time
import unittest
import urllib.request
import urllib.response
import zipfile
from datetime import datetime, timezone
from pathlib import Path

import build

REPO = Path(__file__).resolve().parents[3]
SAMPLE = REPO / "samples" / "test-link-app"
NOW = 1_800_000_000  # fixed clock, epoch seconds
ENV_ID = "kkkkkkkkkkkkkkkkkkkkkkkkkk"
EXPIRES = NOW + 48 * 3600
SHA = "0123456789abcdef0123456789abcdef01234567"
PIN = f"exemplo/horta@{SHA}"
EMAIL = "pessoa.teste@exemplo.invalid"
HASH = "9f86d081884c7d659a2feaa0c55ad015a3bf4f1b2b0b822cd15d6c15b0f00a08"
EMAIL_RE = re.compile(r"[^\s@\"']+@[^\s@\"']+\.[a-z]{2,}", re.I)
HASH_RE = re.compile(r"\b[0-9a-f]{32,}\b", re.I)
REPO_URI = "111122223333.dkr.ecr.us-east-1.amazonaws.com/cherry-preview"
ENV = {
    "ENV_ID": ENV_ID,
    "PINS": PIN,
    "ARTIFACTS_BUCKET": "cherry-preview-ops-artifacts",
    "SANDBOXES_TABLE": "cherry-preview-sandboxes",
    "ECR_REPOSITORY_URI": REPO_URI,
    "DEPLOY_ROLE_ARN": "arn:aws:iam::111122223333:role/cherry-preview-deploy",
    "REAPER_ARN": "arn:aws:lambda:us-east-1:111122223333:function:cherry-preview-reaper",
    "ACCESS_TABLE": "cherry-preview-edge-access",
    "ACCESS_KVS_ARN": "arn:aws:cloudfront::111122223333:key-value-store/kvs-fake",
    "PREVIEW_DOMAIN": "preview.exemplo.invalid",
}
DATA_TABLE = f"cherry-preview-{ENV_ID}-data"


class FakeClientError(Exception):
    def __init__(self, code, message=""):
        super().__init__(f"An error occurred ({code}): {message}")
        self.response = {"Error": {"Code": code, "Message": message}}


def plain(attr):
    (kind, value), = attr.items()
    if kind == "N":
        number = float(value)
        return int(number) if number.is_integer() else number
    if kind == "L":
        return [plain(v) for v in value]
    if kind == "SS":
        return sorted(value)
    if kind == "M":
        return {k: plain(v) for k, v in value.items()}
    if kind == "BOOL":
        return value
    return value


class World:
    """Shared state of the fakes: the clock and the order in which things happened."""

    def __init__(self):
        self.now = NOW
        self.events = []
        self.logs = []

    def clock(self):
        return self.now

    def sleep(self, seconds):
        self.sleeps.append(seconds)
        self.now += seconds

    sleeps = None

    def note(self, what):
        self.events.append((what, self.now))


def evaluate(expression, item, names, values):
    """A small DynamoDB condition evaluator: OR, AND, NOT, parentheses, =, <>, IN, attribute_(not_)exists."""
    tokens = re.findall(r"attribute_not_exists|attribute_exists|<>|[()=,]|[#:]?[A-Za-z0-9_]+", expression)
    pos = [0]

    def peek():
        return tokens[pos[0]] if pos[0] < len(tokens) else None

    def take(expected=None):
        token = tokens[pos[0]]
        if expected is not None and token != expected:
            raise AssertionError(f"expected {expected} at {token} in {expression}")
        pos[0] += 1
        return token

    def operand():
        token = take()
        if token.startswith(":"):
            return values[token]
        return item.get(names.get(token, token))

    def factor():
        if peek() == "NOT":
            take()
            return not factor()
        if peek() == "(":
            take("(")
            result = disjunction()
            take(")")
            return result
        if peek() in ("attribute_exists", "attribute_not_exists"):
            function = take()
            take("(")
            name = take()
            take(")")
            present = names.get(name, name) in item
            return present if function == "attribute_exists" else not present
        left = operand()
        op = take()
        if op == "IN":
            take("(")
            options = [operand()]
            while peek() == ",":
                take(",")
                options.append(operand())
            take(")")
            return left in options
        right = operand()
        return left == right if op == "=" else left != right

    def conjunction():
        result = factor()
        while peek() == "AND":
            take()
            result = factor() and result
        return result

    def disjunction():
        result = conjunction()
        while peek() == "OR":
            take()
            result = conjunction() or result
        return result

    result = disjunction()
    assert pos[0] == len(tokens), expression
    return result


class FakeDynamo:
    def __init__(self, world):
        self.world = world
        self.tables = {ENV["SANDBOXES_TABLE"]: {}, ENV["ACCESS_TABLE"]: {}, DATA_TABLE: {}}
        self.calls = []
        self.fail_update = None

    failing_reads = None  # [reads to let through, reads to fail], armed by a test

    def get_item(self, TableName, Key, ConsistentRead=False):
        self.calls.append(("GetItem", TableName))
        if self.failing_reads is not None:
            if self.failing_reads[0] > 0:
                self.failing_reads[0] -= 1
            elif self.failing_reads[1] > 0:
                self.failing_reads[1] -= 1
                raise FakeClientError("ProvisionedThroughputExceededException", "slow down")
        key = Key["id"]["S"]
        item = self.tables[TableName].get(key)
        return {"Item": json.loads(json.dumps(item))} if item else {}

    def put_item(self, TableName, Item, **kwargs):
        self.calls.append(("PutItem", TableName))
        self.tables[TableName][Item["id"]["S"]] = Item

    def update_item(self, TableName, Key, UpdateExpression, ExpressionAttributeValues=None,
                    ExpressionAttributeNames=None, ConditionExpression=None, ReturnValues=None):
        self.calls.append(("UpdateItem", TableName))
        if self.fail_update and self.fail_update(TableName, UpdateExpression):
            raise FakeClientError("InternalServerError", "update refused by the test")
        names = ExpressionAttributeNames or {}
        values = ExpressionAttributeValues or {}
        key = Key["id"]["S"]
        item = self.tables[TableName].get(key, {})
        if ConditionExpression and not evaluate(ConditionExpression, item, names, values):
            raise FakeClientError("ConditionalCheckFailedException", "the condition failed")
        item = self.tables[TableName].setdefault(key, {"id": {"S": key}})
        sections = re.split(r"\b(SET|REMOVE|ADD)\b", UpdateExpression)
        updated = {}
        for i in range(1, len(sections), 2):
            verb, body = sections[i], sections[i + 1]
            for part in [p.strip() for p in body.split(",") if p.strip()]:
                if verb == "SET":
                    left, right = [s.strip() for s in part.split("=", 1)]
                    name = names.get(left, left)
                    item[name] = values[right]
                    updated[name] = values[right]
                elif verb == "REMOVE":
                    item.pop(names.get(part, part), None)
                else:
                    left, right = part.split()
                    name = names.get(left, left)
                    total = plain(item.get(name, {"N": "0"})) + plain(values[right])
                    item[name] = {"N": str(total)}
                    updated[name] = item[name]
        self.world.note(("update", TableName, tuple(sorted(updated))))
        return {"Attributes": updated} if ReturnValues else {}

    before_transact = None

    def transact_write_items(self, TransactItems):
        """All or nothing: every condition is checked first, then every update applied."""
        if self.before_transact:
            hook, self.before_transact = self.before_transact, None
            hook()
        self.calls.append(("TransactWriteItems", tuple(t["Update"]["TableName"] for t in TransactItems)))
        reasons = []
        for entry in TransactItems:
            update = entry["Update"]
            item = self.tables[update["TableName"]].get(update["Key"]["id"]["S"], {})
            condition = update.get("ConditionExpression")
            ok = not condition or evaluate(condition, item, update.get("ExpressionAttributeNames", {}),
                                           update.get("ExpressionAttributeValues", {}))
            reasons.append({"Code": "None" if ok else "ConditionalCheckFailed"})
        if any(r["Code"] != "None" for r in reasons):
            error = FakeClientError("TransactionCanceledException", "Transaction cancelled")
            error.response["CancellationReasons"] = reasons
            raise error
        for entry in TransactItems:
            update = dict(entry["Update"])
            update.pop("ConditionExpression", None)
            self.update_item(**update)
        return {}

    delete_errors = 0

    def delete_item(self, TableName, Key, **kwargs):
        self.calls.append(("DeleteItem", TableName))
        if self.delete_errors:
            self.delete_errors -= 1
            raise FakeClientError("ProvisionedThroughputExceededException", "slow down")
        self.tables[TableName].pop(Key["id"]["S"], None)
        self.world.note(("delete", TableName))

    def batch_write_item(self, RequestItems):
        for table, requests in RequestItems.items():
            self.calls.append(("BatchWriteItem", table))
            for request in requests:
                item = request["PutRequest"]["Item"]
                self.tables[table][item["pk"]["S"]] = item
        return {"UnprocessedItems": {}}

    def item(self, table, key):
        raw = self.tables[table].get(key)
        return {k: plain(v) for k, v in raw.items()} if raw else None


class FakeKvs:
    def __init__(self, world):
        self.world = world
        self.entries = {}
        self.etag = 1
        self.puts = []

    after_describe = None

    after_get = None

    def get_key(self, KvsARN, Key):
        if Key not in self.entries:
            raise FakeClientError("ResourceNotFoundException", "no such key")
        answer = {"Key": Key, "Value": self.entries[Key], "ItemCount": len(self.entries)}
        if self.after_get:
            hook, self.after_get = self.after_get, None
            hook()
        return answer

    def probing(self):
        raw = self.entries.get(ENV_ID)
        return bool(raw) and "probe" in json.loads(raw)

    def describe_key_value_store(self, KvsARN):
        answer = {"ETag": f"etag-{self.etag}"}
        # Fires around the publication only, once the probe entry is in place.
        if self.after_describe and self.probing():
            hook, self.after_describe = self.after_describe, None
            hook()
        return answer

    before_put = None
    before_probe_put = None
    delete_errors = 0

    def delete_key(self, KvsARN, Key, IfMatch):
        if self.delete_errors:
            self.delete_errors -= 1
            raise FakeClientError("ThrottlingException", "Rate exceeded")
        if IfMatch != f"etag-{self.etag}":
            raise FakeClientError("ConflictException", "stale etag")
        if Key not in self.entries:
            raise FakeClientError("ResourceNotFoundException", "no such key")
        del self.entries[Key]
        self.etag += 1
        self.world.note(("kvs-delete", Key))
        return {"ETag": f"etag-{self.etag}"}

    def put_key(self, KvsARN, Key, Value, IfMatch):
        self.puts.append(json.loads(Value))
        probe = "probe" in json.loads(Value)
        if probe and self.before_probe_put:
            hook, self.before_probe_put = self.before_probe_put, None
            hook()
        if not probe and self.before_put:
            hook, self.before_put = self.before_put, None
            hook()
        if IfMatch != f"etag-{self.etag}":
            raise FakeClientError("ConflictException", "stale etag")
        self.entries[Key] = Value
        self.etag += 1
        self.world.note(("kvs-probe" if probe else "kvs", Key))
        return {"ETag": f"etag-{self.etag}"}


class FakeS3:
    def __init__(self):
        self.objects = {}

    def get_object(self, Bucket, Key):
        if (Bucket, Key) not in self.objects:
            raise FakeClientError("NoSuchKey", "The specified key does not exist.")
        return {"Body": io.BytesIO(self.objects[(Bucket, Key)])}

    def put_object(self, Bucket, Key, Body, **kwargs):
        self.objects[(Bucket, Key)] = Body if isinstance(Body, bytes) else Body.read()
        return {}


class FakeCfn:
    def __init__(self):
        self.events = []
        self.events_after_deploy = None
        self.stack = None  # before the deploy: None when the stack does not exist, else its describe_stacks entry
        self.describe_errors = 0

    def describe_stacks(self, StackName):
        if self.describe_errors:
            self.describe_errors -= 1
            raise FakeClientError("Throttling", "Rate exceeded")
        if self.stack is None:
            raise FakeClientError("ValidationError", f"Stack with id {StackName} does not exist")
        return {"Stacks": [dict(self.stack, StackName=StackName)]}

    def deployed(self):
        """The deploy adds its own events in front, newest first, as CloudFormation lists them."""
        if self.events_after_deploy is not None:
            self.events = self.events_after_deploy + self.events

    def describe_stack_resources(self, StackName):
        return {"StackResources": [
            {"LogicalResourceId": "DataTable", "ResourceType": "AWS::DynamoDB::Table",
             "PhysicalResourceId": DATA_TABLE},
            {"LogicalResourceId": "FilesBucket", "ResourceType": "AWS::S3::Bucket",
             "PhysicalResourceId": f"cherry-preview-{ENV_ID}-files"},
        ]}

    lookup_errors = 0

    event_lookups = 0

    def describe_stack_events(self, StackName):
        self.event_lookups += 1
        if self.lookup_errors:
            self.lookup_errors -= 1
            raise FakeClientError("Throttling", "Rate exceeded")
        if self.events is None:
            raise FakeClientError("ValidationError", f"Stack with id {StackName} does not exist")
        for n, event in enumerate(self.events):
            event.setdefault("EventId", f"event-{id(event)}")
        return {"StackEvents": self.events}


class FakeEcr:
    def describe_images(self, repositoryName, imageIds):
        return {"imageDetails": [{"imageDigest": "sha256:" + "ab" * 32, "imageTags": [imageIds[0]["imageTag"]]}]}


def reaper_call(dynamo):
    """The one reaper request a failed build sends: its id and the build token it put on the item."""
    build_run = dynamo.item(ENV["SANDBOXES_TABLE"], ENV_ID)["buildRun"]
    return [(ENV["REAPER_ARN"], "Event", {"id": ENV_ID, "buildRun": build_run})]


class FakeLambda:
    def __init__(self, world):
        self.world = world
        self.invokes = []

    def invoke(self, FunctionName, InvocationType, Payload):
        self.invokes.append((FunctionName, InvocationType, json.loads(Payload)))
        self.world.note(("reaper",))
        return {"StatusCode": 202}


class FakeRunner:
    """Records each command; `aws cloudformation deploy` answers deploy_result."""

    def __init__(self, world):
        self.world = world
        self.commands = []
        self.deploy_result = (0, "Successfully created/updated stack")
        self.cfn = None

    def __call__(self, argv, cwd=None, stdin=None):
        self.commands.append(list(argv))
        if argv[:3] == ["aws", "cloudformation", "deploy"]:
            self.world.note(("deploy",))
            if self.cfn is not None:
                self.cfn.deployed()
            return self.deploy_result
        if argv[:3] == ["aws", "ecr", "get-login-password"]:
            return 0, "not-a-real-password"
        return 0, ""

    def deploy(self):
        found = [c for c in self.commands if c[:3] == ["aws", "cloudformation", "deploy"]]
        return found[-1] if found else None


class FakeHttp:
    """Answers each health check with the next status; the last one repeats."""

    def __init__(self, world, statuses):
        self.world = world
        self.statuses = list(statuses)
        self.urls = []
        self.timeouts = []
        self.headers = []
        self.entries = []
        self.kvs = None

    def viewer_passes(self, headers):
        """viewer.js: the entry's probe in x-cherry-probe passes; otherwise only a published link mode does."""
        raw = self.kvs.entries.get(ENV_ID) if self.kvs is not None else json.dumps({"mode": "link", "exp": EXPIRES})
        entry = json.loads(raw) if raw else None
        self.entries.append(entry)
        if not entry:
            return False
        if entry.get("probe") and (headers or {}).get("x-cherry-probe") == entry["probe"]:
            return True
        return entry.get("mode") == "link"

    def __call__(self, url, timeout, headers=None):
        self.urls.append(url)
        self.timeouts.append(timeout)
        self.headers.append(dict(headers or {}))
        if not self.viewer_passes(headers):
            self.world.note(("health", 404))
            return 404, b"Not Found"
        status = self.statuses.pop(0) if len(self.statuses) > 1 else self.statuses[0]
        self.world.note(("health", status))
        if isinstance(status, Exception):
            raise status
        return status, b"{}"


def sample_zip():
    buffer = io.BytesIO()
    with zipfile.ZipFile(buffer, "w") as archive:
        for path in sorted(SAMPLE.rglob("*")):
            parts = path.relative_to(SAMPLE).parts
            if path.is_file() and "__pycache__" not in parts and "node_modules" not in parts:
                archive.write(path, "/".join(parts))
    return buffer.getvalue()


SAMPLE_ZIP = sample_zip()


def sample_zip_with(changes):
    """The sample's zip with some files replaced or added ({path: text})."""
    source = zipfile.ZipFile(io.BytesIO(SAMPLE_ZIP))
    buffer = io.BytesIO()
    with zipfile.ZipFile(buffer, "w") as archive:
        for name in source.namelist():
            if name not in changes:
                archive.writestr(name, source.read(name))
        for name, text in changes.items():
            archive.writestr(name, text)
    return buffer.getvalue()


def manifest_with(**fields):
    manifest = json.loads((SAMPLE / "cherry-preview.json").read_text(encoding="utf-8"))
    manifest.update(fields)
    return json.dumps(manifest)


def set_zip(s3, body):
    s3.objects[(ENV["ARTIFACTS_BUCKET"], f"{ENV_ID}/exemplo-horta.zip")] = body


def make(statuses=(200,), env=None, access=None, sandbox=None, health_timeout=None):
    world = World()
    world.sleeps = []
    dynamo, kvs, s3, cfn, lam = FakeDynamo(world), FakeKvs(world), FakeS3(), FakeCfn(), FakeLambda(world)
    s3.objects[(ENV["ARTIFACTS_BUCKET"], f"{ENV_ID}/exemplo-horta.zip")] = SAMPLE_ZIP
    item = {"id": {"S": ENV_ID}, "status": {"S": "building"}, "mode": {"S": "emails"},
            "expiresAt": {"N": str(EXPIRES)}, "deploy": {"N": "1"}}
    item.update(sandbox or {})
    dynamo.tables[ENV["SANDBOXES_TABLE"]][ENV_ID] = item
    dynamo.tables[ENV["SANDBOXES_TABLE"]]["counter#rulePriority"] = {
        "id": {"S": "counter#rulePriority"}, "rulePriority": {"N": "41"}}
    if access is not None:
        dynamo.tables[ENV["ACCESS_TABLE"]][ENV_ID] = access
    runner, http = FakeRunner(world), FakeHttp(world, statuses)
    runner.cfn = cfn
    http.kvs = kvs
    clients = {"dynamodb": dynamo, "kvs": kvs, "s3": s3, "cloudformation": cfn, "ecr": FakeEcr(), "lambda": lam}
    kwargs = {}
    if health_timeout is not None:
        kwargs["health_timeout"] = health_timeout
    builder = build.Builder(clients, dict(ENV, **(env or {})), run=runner, http_get=http, clock=world.clock,
                            sleep=world.sleep, log=world.logs.append, **kwargs)
    return builder, world, dynamo, kvs, s3, cfn, lam, runner, http


def flags(argv, flag):
    """The values after flag in argv, up to the next --flag."""
    start = argv.index(flag) + 1
    values = []
    for value in argv[start:]:
        if value.startswith("--"):
            break
        values.append(value)
    return values


class StackTests(unittest.TestCase):
    def test_the_stack_gets_both_tags_and_the_manifest_parameters(self):
        builder, world, dynamo, kvs, s3, cfn, lam, runner, http = make()
        self.assertTrue(builder.run())
        deploy = runner.deploy()
        self.assertEqual(flags(deploy, "--stack-name"), [f"cherry-preview-{ENV_ID}"])
        tags = dict(t.split("=", 1) for t in flags(deploy, "--tags"))
        self.assertEqual(tags["cherry-preview-id"], ENV_ID)
        self.assertEqual(build.parse_time(tags["cherry-preview-expires"]), EXPIRES)
        params = dict(p.split("=", 1) for p in flags(deploy, "--parameter-overrides"))
        self.assertEqual(params["EnvId"], ENV_ID)
        self.assertEqual(params["PreviewDomain"], ENV["PREVIEW_DOMAIN"])
        self.assertEqual(params["RulePriority"], "42")  # the counter's next number
        self.assertEqual(params["ArtifactsBucket"], ENV["ARTIFACTS_BUCKET"])
        # The manifest's image and function parameters.
        self.assertTrue(params["ServiceImageUri"].startswith(REPO_URI + "@sha256:"))
        self.assertTrue(params["CodePrefix"].startswith(ENV_ID + "/"))
        self.assertEqual(flags(deploy, "--role-arn"), [ENV["DEPLOY_ROLE_ARN"]])
        self.assertIn("--no-fail-on-empty-changeset", deploy)
        template = Path(flags(deploy, "--template-file")[0])
        self.assertEqual(template.name, "template.json")
        self.assertEqual(template.parent.name, "infra")

    def test_each_image_is_built_and_pushed_with_the_id_tag(self):
        builder, world, dynamo, kvs, s3, cfn, lam, runner, http = make()
        self.assertTrue(builder.run())
        tag = f"{REPO_URI}:{ENV_ID}-service"
        builds = [c for c in runner.commands if c[:2] == ["docker", "build"]]
        self.assertEqual(len(builds), 1)
        self.assertIn(tag, builds[0])
        self.assertTrue(builds[0][builds[0].index("-f") + 1].endswith("service/Dockerfile"))
        self.assertIn(["docker", "push", tag], runner.commands)

    def test_each_function_is_zipped_into_the_artifacts_bucket(self):
        builder, world, dynamo, kvs, s3, cfn, lam, runner, http = make()
        self.assertTrue(builder.run())
        params = dict(p.split("=", 1) for p in flags(runner.deploy(), "--parameter-overrides"))
        for name, folder in (("web-fn", "web"), ("worker", "worker"), ("fake-payments", "fake-payments")):
            body = s3.objects[(ENV["ARTIFACTS_BUCKET"], f"{params['CodePrefix']}/{name}.zip")]
            names = zipfile.ZipFile(io.BytesIO(body)).namelist()
            self.assertIn("handler.py", names, name)
            expected = sorted(p.name for p in (SAMPLE / folder).iterdir() if p.is_file())
            self.assertEqual(sorted(names), expected, name)

    def test_a_redeploy_keeps_the_rule_priority(self):
        builder, world, dynamo, kvs, s3, cfn, lam, runner, http = make()
        self.assertTrue(builder.run())
        builder2 = build.Builder(builder.clients, builder.env, run=runner, http_get=http, clock=world.clock,
                                 sleep=world.sleep, log=world.logs.append)
        self.assertTrue(builder2.run())
        params = dict(p.split("=", 1) for p in flags(runner.deploy(), "--parameter-overrides"))
        self.assertEqual(params["RulePriority"], "42")
        self.assertEqual(dynamo.item(ENV["SANDBOXES_TABLE"], "counter#rulePriority")["rulePriority"], 42)

    def test_seed_items_go_into_the_stacks_table(self):
        builder, world, dynamo, kvs, s3, cfn, lam, runner, http = make()
        self.assertTrue(builder.run())
        seed = json.loads((SAMPLE / "seed" / "data.json").read_text(encoding="utf-8"))["items"]
        self.assertEqual(len(dynamo.tables[DATA_TABLE]), len(seed))
        first = dynamo.item(DATA_TABLE, seed[0]["pk"])
        self.assertEqual(first["name"], seed[0]["name"])
        self.assertEqual(first["price_cents"], seed[0]["price_cents"])


class ReadyTests(unittest.TestCase):
    def access_writes(self, world):
        return [(e, t) for e, t in world.events
                if e[0] == "kvs" or (e[0] == "update" and e[1] == ENV["ACCESS_TABLE"])]

    def ready_writes(self, world):
        return [(e, t) for e, t in world.events
                if e[0] == "update" and e[1] == ENV["SANDBOXES_TABLE"] and "readyAt" in e[2]]

    def test_ready_and_access_are_written_only_after_the_health_answers(self):
        builder, world, dynamo, kvs, s3, cfn, lam, runner, http = make(statuses=(503, ConnectionError("down"), 404, 200))
        self.assertTrue(builder.run())
        order = [e for e, _ in world.events]
        healthy = max(i for i, e in enumerate(order) if e == ("health", 200))
        deploy = order.index(("deploy",))
        self.assertLess(deploy, min(i for i, e in enumerate(order) if e[0] == "health"))
        writes = [order.index(e) for e, _ in self.access_writes(world) + self.ready_writes(world)]
        self.assertEqual(len(writes), 3)  # table, KVS, then ready
        self.assertTrue(all(i > healthy for i in writes), order)
        self.assertLess(order.index(self.access_writes(world)[-1][0]), order.index(self.ready_writes(world)[0][0]))
        self.assertEqual(http.urls[0], f"https://{ENV_ID}.{ENV['PREVIEW_DOMAIN']}/api/health")
        self.assertEqual(world.sleeps, [10, 10, 10])
        self.assertEqual(dynamo.item(ENV["SANDBOXES_TABLE"], ENV_ID)["status"], "ready")
        self.assertEqual(lam.invokes, [])

    def test_the_access_entry_keeps_its_email_hashes_and_gets_mode_and_exp(self):
        access = {"id": {"S": ENV_ID}, "emailHashes": {"SS": [HASH, "1" * 64]}, "gateWindow": {"N": "3"}}
        builder, world, dynamo, kvs, s3, cfn, lam, runner, http = make(access=access)
        self.assertTrue(builder.run())
        item = dynamo.item(ENV["ACCESS_TABLE"], ENV_ID)
        self.assertEqual(item["emailHashes"], sorted([HASH, "1" * 64]))
        self.assertEqual(item["gateWindow"], 3)
        self.assertEqual(item["mode"], "emails")
        self.assertEqual(item["exp"], EXPIRES)
        self.assertNotIn(("PutItem", ENV["ACCESS_TABLE"]), dynamo.calls)
        self.assertIn(("UpdateItem", ENV["ACCESS_TABLE"]), dynamo.calls)
        self.assertEqual(json.loads(kvs.entries[ENV_ID]), {"mode": "emails", "exp": EXPIRES})

    def test_ready_at_is_the_fake_clock(self):
        builder, world, dynamo, kvs, s3, cfn, lam, runner, http = make(statuses=(500, 200))
        self.assertTrue(builder.run())
        item = dynamo.item(ENV["SANDBOXES_TABLE"], ENV_ID)
        self.assertEqual(item["status"], "ready")
        self.assertEqual(item["readyAt"], NOW + 10)  # one 10 s wait on the fake clock
        self.assertEqual(self.ready_writes(world)[0][1], NOW + 10)

    def test_the_link_mode_comes_from_the_sandbox_item(self):
        builder, world, dynamo, kvs, s3, cfn, lam, runner, http = make(sandbox={"mode": {"S": "link"}})
        self.assertTrue(builder.run())
        self.assertEqual(json.loads(kvs.entries[ENV_ID]), {"mode": "link", "exp": EXPIRES})
        self.assertEqual(dynamo.item(ENV["ACCESS_TABLE"], ENV_ID)["mode"], "link")


class FailureTests(unittest.TestCase):
    def assert_failed(self, dynamo, lam, kvs, contains):
        item = dynamo.item(ENV["SANDBOXES_TABLE"], ENV_ID)
        self.assertEqual(item["status"], "failed")
        self.assertIn(contains, item["failure"])
        self.assertNotIn("readyAt", item)
        self.assertEqual(lam.invokes, reaper_call(dynamo))
        self.assertTrue(all("probe" in put for put in kvs.puts), kvs.puts)  # never published
        self.assertNotIn(("UpdateItem", ENV["ACCESS_TABLE"]), dynamo.calls)
        self.assertNotIn(("PutItem", ENV["ACCESS_TABLE"]), dynamo.calls)

    def test_the_health_limit_is_25_minutes(self):
        self.assertEqual(build.HEALTH_TIMEOUT_SECONDS, 25 * 60)
        self.assertEqual(build.HEALTH_POLL_SECONDS, 10)

    def test_a_health_that_never_answers_writes_failed_and_calls_the_reaper(self):
        builder, world, dynamo, kvs, s3, cfn, lam, runner, http = make(statuses=(503,), health_timeout=60)
        self.assertFalse(builder.run())
        self.assert_failed(dynamo, lam, kvs, "health")
        checks = [t for e, t in world.events if e[0] == "health"]
        started = checks[0]
        self.assertLess(checks[-1] - started, 60)
        self.assertGreaterEqual(world.now - started, 60)
        self.assertEqual(len(checks), 6)  # 0, 10, ... 50 s; none at the deadline

    def test_the_default_health_limit_waits_25_minutes_on_the_clock(self):
        builder, world, dynamo, kvs, s3, cfn, lam, runner, http = make(statuses=(ConnectionError("down"),))
        self.assertFalse(builder.run())
        self.assert_failed(dynamo, lam, kvs, "health")
        checks = [t for e, t in world.events if e[0] == "health"]
        self.assertEqual(checks[-1] - checks[0], 25 * 60 - 10)
        self.assertTrue(all(timeout <= 10 for timeout in http.timeouts))

    def test_a_failed_deploy_writes_failed_with_the_reason_and_calls_the_reaper(self):
        builder, world, dynamo, kvs, s3, cfn, lam, runner, http = make()
        runner.deploy_result = (255, "Failed to create/update the stack.")
        cfn.events_after_deploy = [
            {"LogicalResourceId": f"cherry-preview-{ENV_ID}", "ResourceType": "AWS::CloudFormation::Stack",
             "ResourceStatus": "ROLLBACK_IN_PROGRESS", "ResourceStatusReason": "The following resource(s) failed"},
            {"LogicalResourceId": "Cache", "ResourceType": "AWS::ElastiCache::ServerlessCache",
             "ResourceStatus": "CREATE_FAILED", "ResourceStatusReason": "Resource creation cancelled"},
            {"LogicalResourceId": "DataTable", "ResourceType": "AWS::DynamoDB::Table",
             "ResourceStatus": "CREATE_FAILED", "ResourceStatusReason": "Table limit exceeded"},
            {"LogicalResourceId": f"cherry-preview-{ENV_ID}", "ResourceType": "AWS::CloudFormation::Stack",
             "ResourceStatus": "CREATE_IN_PROGRESS", "ResourceStatusReason": "User Initiated"},
        ]
        self.assertFalse(builder.run())
        self.assert_failed(dynamo, lam, kvs, "DataTable: Table limit exceeded")
        self.assertEqual(http.urls, [])

    def test_a_failed_deploy_with_no_stack_events_keeps_the_cli_message(self):
        builder, world, dynamo, kvs, s3, cfn, lam, runner, http = make()
        runner.deploy_result = (255, "\nAn error occurred (ValidationError): Parameter RulePriority is invalid\n")
        self.assertFalse(builder.run())
        self.assert_failed(dynamo, lam, kvs, "Parameter RulePriority is invalid")

    def test_a_missing_artifact_fails_with_a_readable_reason(self):
        builder, world, dynamo, kvs, s3, cfn, lam, runner, http = make()
        s3.objects.clear()
        self.assertFalse(builder.run())
        self.assert_failed(dynamo, lam, kvs, "exemplo/horta")
        self.assertIsNone(runner.deploy())

    def test_a_zip_without_a_manifest_fails(self):
        builder, world, dynamo, kvs, s3, cfn, lam, runner, http = make()
        buffer = io.BytesIO()
        with zipfile.ZipFile(buffer, "w") as archive:
            archive.writestr("README.md", "nothing here")
        s3.objects[(ENV["ARTIFACTS_BUCKET"], f"{ENV_ID}/exemplo-horta.zip")] = buffer.getvalue()
        self.assertFalse(builder.run())
        self.assert_failed(dynamo, lam, kvs, "cherry-preview.json")

    def test_a_zip_reaching_outside_its_folder_fails(self):
        builder, world, dynamo, kvs, s3, cfn, lam, runner, http = make()
        buffer = io.BytesIO()
        with zipfile.ZipFile(buffer, "w") as archive:
            archive.writestr("../escape.txt", "no")
        s3.objects[(ENV["ARTIFACTS_BUCKET"], f"{ENV_ID}/exemplo-horta.zip")] = buffer.getvalue()
        self.assertFalse(builder.run())
        self.assert_failed(dynamo, lam, kvs, "outside")

    def test_a_failed_image_build_fails(self):
        builder, world, dynamo, kvs, s3, cfn, lam, runner, http = make()
        original = runner.__call__

        def failing(argv, cwd=None, stdin=None):
            if argv[:2] == ["docker", "build"]:
                runner.commands.append(list(argv))
                return 1, "step 3/7: no such file"
            return original(argv, cwd, stdin)

        builder.run_command = failing
        self.assertFalse(builder.run())
        self.assert_failed(dynamo, lam, kvs, "image service")

    def test_a_failed_access_write_fails_without_ready(self):
        builder, world, dynamo, kvs, s3, cfn, lam, runner, http = make()
        dynamo.fail_update = lambda table, expression: table == ENV["ACCESS_TABLE"]
        self.assertFalse(builder.run())
        item = dynamo.item(ENV["SANDBOXES_TABLE"], ENV_ID)
        self.assertEqual(item["status"], "failed")
        self.assertNotIn("readyAt", item)
        self.assertEqual(lam.invokes, reaper_call(dynamo))

    def test_a_link_already_being_deleted_is_left_alone(self):
        builder, world, dynamo, kvs, s3, cfn, lam, runner, http = make(sandbox={"status": {"S": "deleting"}})
        self.assertFalse(builder.run())
        self.assertEqual(dynamo.item(ENV["SANDBOXES_TABLE"], ENV_ID)["status"], "deleting")
        self.assertIsNone(runner.deploy())
        self.assertEqual(lam.invokes, [])
        self.assertEqual(kvs.entries, {})

    def test_deleting_started_during_the_build_stops_before_access(self):
        builder, world, dynamo, kvs, s3, cfn, lam, runner, http = make()

        def answer(url, timeout, headers=None):
            dynamo.tables[ENV["SANDBOXES_TABLE"]][ENV_ID]["status"] = {"S": "deleting"}
            return 200, b"{}"

        builder.http_get = answer
        self.assertFalse(builder.run())
        self.assertEqual(dynamo.item(ENV["SANDBOXES_TABLE"], ENV_ID)["status"], "deleting")
        self.assertEqual(kvs.entries, {})
        self.assertNotIn(("UpdateItem", ENV["ACCESS_TABLE"]), dynamo.calls)
        self.assertEqual(lam.invokes, [])

    def test_a_bad_env_id_is_refused_before_anything(self):
        builder, world, dynamo, kvs, s3, cfn, lam, runner, http = make(env={"ENV_ID": "../Not An Id"})
        self.assertFalse(builder.run())
        self.assertEqual(runner.commands, [])
        self.assertEqual(lam.invokes, [])

    def test_no_pins_fails(self):
        builder, world, dynamo, kvs, s3, cfn, lam, runner, http = make(env={"PINS": ""})
        self.assertFalse(builder.run())
        self.assert_failed(dynamo, lam, kvs, "PINS")

    def test_a_missing_expiry_fails(self):
        builder, world, dynamo, kvs, s3, cfn, lam, runner, http = make()
        del dynamo.tables[ENV["SANDBOXES_TABLE"]][ENV_ID]["expiresAt"]
        self.assertFalse(builder.run())
        self.assert_failed(dynamo, lam, kvs, "expiresAt")


class PinsTests(unittest.TestCase):
    def test_pins_are_read_as_json_or_separated_text(self):
        other = "exemplo/outro@" + "f" * 40
        self.assertEqual(build.parse_pins(f"{PIN} {other}"), [("exemplo", "horta", SHA), ("exemplo", "outro", "f" * 40)])
        self.assertEqual(build.parse_pins(f"{PIN},{other}"), build.parse_pins(json.dumps([PIN, other])))

    def test_a_bad_pin_is_refused(self):
        for bad in ("exemplo/horta", "../x@abc", "a/b@not-hex"):
            with self.assertRaises(build.BuildError):
                build.parse_pins(bad)


class HealthRequestTests(unittest.TestCase):
    """F2: the manifest endpoint's own answer counts; a redirect is not followed."""

    class FakeHttps(urllib.request.HTTPSHandler):
        @staticmethod
        def reply(body, headers, url, code, msg):
            response = urllib.response.addinfourl(io.BytesIO(body), headers, url, code)
            response.msg = msg
            return response

        def https_open(self, request):
            url = request.full_url
            if url.endswith("/api/health"):
                headers = email.message.Message()
                headers["Location"] = "https://login.exemplo.invalid/entrar"
                return self.reply(b"", headers, url, 302, "Found")
            return self.reply(b"login page", email.message.Message(), url, 200, "OK")

    def test_the_fake_server_redirects_to_a_200_page(self):
        reply = urllib.request.build_opener(self.FakeHttps()).open("https://x.exemplo.invalid/api/health")
        self.assertEqual(reply.status, 200)  # urllib's default follows it

    def test_a_redirect_to_a_200_page_is_not_healthy(self):
        opener = build.health_opener(self.FakeHttps())
        status, _body = build.http_get("https://x.exemplo.invalid/api/health", 5, opener=opener)
        self.assertEqual(status, 302)
        self.assertFalse(build.healthy(status, b"", {"path": "/api/health", "status": 200}))
        self.assertFalse(build.healthy(status, b"", {"path": "/api/health"}))


class HealthDeadlineTests(unittest.TestCase):
    """F3: each probe fits in the time left, and an answer after the limit does not publish."""

    def test_each_probe_is_bounded_by_the_time_left(self):
        builder, world, dynamo, kvs, s3, cfn, lam, runner, http = make(statuses=(503,), health_timeout=15)
        self.assertFalse(builder.run())
        self.assertEqual(http.timeouts, [10, 5])

    def test_a_healthy_answer_arriving_after_the_limit_is_refused(self):
        builder, world, dynamo, kvs, s3, cfn, lam, runner, http = make(health_timeout=60)
        calls = []

        def slow(url, timeout, headers=None):
            calls.append(world.now)
            if len(calls) == 1:
                world.now += 30
                return 503, b""
            world.now += 31  # answers past the 60 s limit
            return 200, b"{}"

        builder.http_get = slow
        self.assertFalse(builder.run())
        item = dynamo.item(ENV["SANDBOXES_TABLE"], ENV_ID)
        self.assertEqual(item["status"], "failed")
        self.assertNotIn("readyAt", item)
        self.assertTrue(all("probe" in put for put in kvs.puts), kvs.puts)  # never published
        self.assertNotIn(("UpdateItem", ENV["ACCESS_TABLE"]), dynamo.calls)
        self.assertEqual(lam.invokes, reaper_call(dynamo))


class RaceTests(unittest.TestCase):
    """F6: publication and failure stay with the current deploy and give way to the reaper's claim."""

    def sandbox(self, dynamo):
        return dynamo.tables[ENV["SANDBOXES_TABLE"]][ENV_ID]

    def reaper_claims(self, dynamo, kvs, deleting):
        def claim():
            item = self.sandbox(dynamo)
            item["deleteRun"] = {"S": "reaper-run"}
            dynamo.tables[ENV["ACCESS_TABLE"]].pop(ENV_ID, None)
            if kvs.entries.pop(ENV_ID, None) is not None:
                kvs.etag += 1
            if deleting:
                item["status"] = {"S": "deleting"}
        return claim

    def assert_taken_back(self, builder, dynamo, kvs, lam):
        self.assertFalse(builder.run())
        self.assertEqual(kvs.entries, {})
        self.assertNotIn(ENV_ID, dynamo.tables[ENV["ACCESS_TABLE"]])
        item = dynamo.item(ENV["SANDBOXES_TABLE"], ENV_ID)
        self.assertNotIn(item["status"], ("ready", "failed"))
        self.assertNotIn("readyAt", item)
        self.assertEqual(lam.invokes, [])

    def test_a_reaper_claim_between_the_access_writes_takes_the_entry_back(self):
        access = {"id": {"S": ENV_ID}, "emailHashes": {"SS": [HASH]}}
        builder, world, dynamo, kvs, s3, cfn, lam, runner, http = make(access=access)
        kvs.before_put = self.reaper_claims(dynamo, kvs, deleting=False)
        self.assert_taken_back(builder, dynamo, kvs, lam)

    def test_a_reaper_that_reached_deleting_before_ready_takes_the_entry_back(self):
        builder, world, dynamo, kvs, s3, cfn, lam, runner, http = make()
        kvs.before_put = self.reaper_claims(dynamo, kvs, deleting=True)
        self.assert_taken_back(builder, dynamo, kvs, lam)

    def test_an_older_build_does_not_mark_a_newer_deploy_ready(self):
        builder, world, dynamo, kvs, s3, cfn, lam, runner, http = make()

        def newer_build_starts(url, timeout, headers=None):
            self.sandbox(dynamo)["buildRun"] = {"S": "newer-build"}
            self.sandbox(dynamo)["deploy"] = {"N": "2"}
            return 200, b"{}"

        builder.http_get = newer_build_starts
        self.assertFalse(builder.run())
        item = dynamo.item(ENV["SANDBOXES_TABLE"], ENV_ID)
        self.assertEqual(item["status"], "building")
        self.assertEqual(item["buildRun"], "newer-build")
        self.assertTrue(all("probe" in put for put in kvs.puts), kvs.puts)  # never published
        self.assertEqual(lam.invokes, [])

    def test_a_newer_build_that_takes_over_while_the_older_publishes_keeps_its_ready(self):
        builder, world, dynamo, kvs, s3, cfn, lam, runner, http = make()

        def newer_build_finishes():
            self.sandbox(dynamo)["buildRun"] = {"S": "newer-build"}
            self.sandbox(dynamo)["status"] = {"S": "ready"}
            self.sandbox(dynamo)["readyAt"] = {"N": str(NOW + 5)}

        kvs.before_put = newer_build_finishes
        self.assertFalse(builder.run())
        item = dynamo.item(ENV["SANDBOXES_TABLE"], ENV_ID)
        self.assertEqual((item["status"], item["readyAt"], item["buildRun"]), ("ready", NOW + 5, "newer-build"))
        # The newer build owns the link: its access entry stays.
        self.assertIn(ENV_ID, kvs.entries)
        self.assertEqual(lam.invokes, [])

    def test_an_older_build_that_fails_leaves_the_newer_deploy_alone(self):
        builder, world, dynamo, kvs, s3, cfn, lam, runner, http = make(statuses=(503,), health_timeout=20)

        def newer_build_finishes(url, timeout, headers=None):
            self.sandbox(dynamo)["buildRun"] = {"S": "newer-build"}
            self.sandbox(dynamo)["status"] = {"S": "ready"}
            return 503, b""

        builder.http_get = newer_build_finishes
        self.assertFalse(builder.run())
        item = dynamo.item(ENV["SANDBOXES_TABLE"], ENV_ID)
        self.assertEqual(item["status"], "ready")
        self.assertNotIn("failure", item)
        self.assertEqual(lam.invokes, [])


class DeployReasonTests(unittest.TestCase):
    """F7: stack events count only when this deploy made them."""

    def test_a_deploy_rejected_before_any_new_event_keeps_the_cli_reason(self):
        builder, world, dynamo, kvs, s3, cfn, lam, runner, http = make()
        cfn.events = [
            {"LogicalResourceId": "DataTable", "ResourceType": "AWS::DynamoDB::Table",
             "ResourceStatus": "CREATE_FAILED", "ResourceStatusReason": "Table limit exceeded"},
            {"LogicalResourceId": f"cherry-preview-{ENV_ID}", "ResourceType": "AWS::CloudFormation::Stack",
             "ResourceStatus": "CREATE_IN_PROGRESS", "ResourceStatusReason": "User Initiated"},
        ]
        runner.deploy_result = (255, "An error occurred (ValidationError): Parameter RulePriority is invalid")
        self.assertFalse(builder.run())
        failure = dynamo.item(ENV["SANDBOXES_TABLE"], ENV_ID)["failure"]
        self.assertIn("Parameter RulePriority is invalid", failure)
        self.assertNotIn("Table limit", failure)

    def test_a_new_stack_with_no_events_yet_reads_the_deploys_events(self):
        builder, world, dynamo, kvs, s3, cfn, lam, runner, http = make()
        cfn.events = None  # the stack does not exist before this deploy
        cfn.events_after_deploy = [
            {"LogicalResourceId": "Cache", "ResourceType": "AWS::ElastiCache::ServerlessCache",
             "ResourceStatus": "CREATE_FAILED", "ResourceStatusReason": "Quota reached"},
            {"LogicalResourceId": f"cherry-preview-{ENV_ID}", "ResourceType": "AWS::CloudFormation::Stack",
             "ResourceStatus": "CREATE_IN_PROGRESS", "ResourceStatusReason": "User Initiated"}]
        original = cfn.deployed

        def deployed():
            cfn.events = []
            original()

        cfn.deployed = deployed
        runner.deploy_result = (255, "Failed to create/update the stack.")
        self.assertFalse(builder.run())
        self.assertIn("Cache: Quota reached", dynamo.item(ENV["SANDBOXES_TABLE"], ENV_ID)["failure"])


class ManifestTests(unittest.TestCase):
    def test_a_manifest_name_shaped_like_a_hash_is_not_logged(self):
        builder, world, dynamo, kvs, s3, cfn, lam, runner, http = make()
        image = {"name": HASH, "context": ".", "dockerfile": "service/Dockerfile", "param": "ServiceImageUri"}
        set_zip(s3, sample_zip_with({"cherry-preview.json": manifest_with(images=[image])}))
        self.assertTrue(builder.run())
        text = "\n".join(world.logs)
        self.assertNotIn(HASH, text)
        self.assertIsNone(HASH_RE.search(text), text)

    def test_a_yaml_template_gets_the_artifacts_bucket(self):
        builder, world, dynamo, kvs, s3, cfn, lam, runner, http = make()
        yaml = ("AWSTemplateFormatVersion: '2010-09-09'\nParameters:\n  EnvId:\n    Type: String\n"
                "  ArtifactsBucket:\n    Type: String\n  CodePrefix:\n    Type: String\nResources: {}\n")
        set_zip(s3, sample_zip_with({"infra/template.yaml": yaml,
                                     "cherry-preview.json": manifest_with(template="infra/template.yaml")}))
        self.assertTrue(builder.run())
        deploy = runner.deploy()
        self.assertTrue(flags(deploy, "--template-file")[0].endswith("template.yaml"))
        params = dict(p.split("=", 1) for p in flags(deploy, "--parameter-overrides"))
        self.assertEqual(params["ArtifactsBucket"], ENV["ARTIFACTS_BUCKET"])
        self.assertTrue(params["CodePrefix"].startswith(ENV_ID + "/"))

    def test_seed_items_keep_attributes_starting_with_an_underscore(self):
        builder, world, dynamo, kvs, s3, cfn, lam, runner, http = make()
        seed = {"_note": "invented", "items": [{"pk": "harvest#rabanete", "_id": "r-1", "name": "Rabanete"}]}
        set_zip(s3, sample_zip_with({"seed/data.json": json.dumps(seed)}))
        self.assertTrue(builder.run())
        self.assertEqual(dynamo.item(DATA_TABLE, "harvest#rabanete"),
                         {"pk": "harvest#rabanete", "_id": "r-1", "name": "Rabanete"})


class TakeoverTests(unittest.TestCase):
    """F6 round 2: an older build never overwrites a newer build's access entry, even with other values."""

    def newer_publishes(self, dynamo, kvs, bump=True):
        def publish():
            item = dynamo.tables[ENV["SANDBOXES_TABLE"]][ENV_ID]
            item.update({"buildRun": {"S": "newer-build"}, "mode": {"S": "link"}, "status": {"S": "ready"},
                         "readyAt": {"N": str(NOW + 5)}})
            access = dynamo.tables[ENV["ACCESS_TABLE"]].setdefault(ENV_ID, {"id": {"S": ENV_ID}})
            access.update({"mode": {"S": "link"}, "exp": {"N": str(EXPIRES)}})
            kvs.entries[ENV_ID] = json.dumps({"mode": "link", "exp": EXPIRES})
            if bump:
                kvs.etag += 1
        return publish

    def assert_newer_kept(self, builder, dynamo, kvs, lam):
        self.assertFalse(builder.run())
        self.assertEqual(json.loads(kvs.entries[ENV_ID]), {"mode": "link", "exp": EXPIRES})
        self.assertEqual(dynamo.item(ENV["ACCESS_TABLE"], ENV_ID)["mode"], "link")
        item = dynamo.item(ENV["SANDBOXES_TABLE"], ENV_ID)
        self.assertEqual((item["status"], item["readyAt"], item["buildRun"]), ("ready", NOW + 5, "newer-build"))
        self.assertEqual(lam.invokes, [])

    def test_a_newer_publication_before_the_older_kvs_put_is_kept_through_the_retry(self):
        builder, world, dynamo, kvs, s3, cfn, lam, runner, http = make()  # the older build is in emails mode
        kvs.before_put = self.newer_publishes(dynamo, kvs)
        self.assert_newer_kept(builder, dynamo, kvs, lam)

    def test_a_newer_publication_right_after_the_older_reads_the_etag_is_kept(self):
        builder, world, dynamo, kvs, s3, cfn, lam, runner, http = make()
        kvs.after_describe = self.newer_publishes(dynamo, kvs)
        self.assert_newer_kept(builder, dynamo, kvs, lam)

    def test_a_newer_publication_before_the_older_table_write_is_kept(self):
        builder, world, dynamo, kvs, s3, cfn, lam, runner, http = make()
        dynamo.before_transact = self.newer_publishes(dynamo, kvs)
        self.assert_newer_kept(builder, dynamo, kvs, lam)
        self.assertNotIn(("UpdateItem", ENV["ACCESS_TABLE"]), dynamo.calls)


class WholeRequestDeadlineTests(unittest.TestCase):
    """F3 round 2: a probe that trickles its answer is cut at its deadline, not at each read's timeout."""

    class SlowHttps(urllib.request.HTTPSHandler):
        def https_open(self, request):
            time.sleep(2)
            response = urllib.response.addinfourl(io.BytesIO(b"{}"), email.message.Message(), request.full_url, 200)
            response.msg = "OK"
            return response

    def test_a_slow_answer_is_cut_at_the_deadline(self):
        started = time.monotonic()
        with self.assertRaises(TimeoutError):
            build.http_get("https://x.exemplo.invalid/api/health", 0.3, opener=build.health_opener(self.SlowHttps()))
        self.assertLess(time.monotonic() - started, 1.5)


class EventOwnershipTests(unittest.TestCase):
    """F7 round 2: when the events before the deploy cannot be read, no event is trusted."""

    def test_an_unreadable_event_history_keeps_the_cli_reason(self):
        builder, world, dynamo, kvs, s3, cfn, lam, runner, http = make()
        cfn.events = [{"LogicalResourceId": "Cache", "ResourceType": "AWS::ElastiCache::ServerlessCache",
                       "ResourceStatus": "CREATE_FAILED", "ResourceStatusReason": "Quota reached"}]
        cfn.lookup_errors = 1  # the lookup before the deploy is throttled
        runner.deploy_result = (255, "An error occurred (ValidationError): Parameter RulePriority is invalid")
        self.assertFalse(builder.run())
        failure = dynamo.item(ENV["SANDBOXES_TABLE"], ENV_ID)["failure"]
        self.assertIn("Parameter RulePriority is invalid", failure)
        self.assertNotIn("Quota", failure)


class ProbeTests(unittest.TestCase):
    """F1: health reaches the unpublished app through the viewer with a random probe on this id's KVS entry."""

    def test_health_goes_through_the_probe_before_the_link_is_published(self):
        builder, world, dynamo, kvs, s3, cfn, lam, runner, http = make(statuses=(503, 200))
        self.assertTrue(builder.run())
        first = kvs.puts[0]
        self.assertEqual(first["mode"], "building")
        self.assertEqual(first["exp"], EXPIRES)
        self.assertGreaterEqual(len(first["probe"]), 20)
        for entry, headers in zip(http.entries, http.headers):
            self.assertEqual(entry, first)  # nothing was published while health ran
            self.assertEqual(headers, {"x-cherry-probe": first["probe"]})
        self.assertEqual(json.loads(kvs.entries[ENV_ID]), {"mode": "emails", "exp": EXPIRES})
        self.assertEqual(dynamo.item(ENV["SANDBOXES_TABLE"], ENV_ID)["status"], "ready")

    def test_the_probe_entry_is_written_after_the_claim_and_before_the_deploy(self):
        builder, world, dynamo, kvs, s3, cfn, lam, runner, http = make()
        self.assertTrue(builder.run())
        order = [e for e, _ in world.events]
        claim = next(i for i, e in enumerate(order) if e[0] == "update" and "buildRun" in e[2])
        probe = order.index(("kvs-probe", ENV_ID))
        self.assertLess(claim, probe)
        self.assertLess(probe, order.index(("deploy",)))

    def test_an_existing_entry_keeps_its_mode_and_exp_while_building(self):
        builder, world, dynamo, kvs, s3, cfn, lam, runner, http = make()
        kvs.entries[ENV_ID] = json.dumps({"mode": "link", "exp": EXPIRES - 100})
        self.assertTrue(builder.run())
        self.assertEqual({k: v for k, v in kvs.puts[0].items() if k != "probe"}, {"mode": "link", "exp": EXPIRES - 100})
        self.assertEqual(json.loads(kvs.entries[ENV_ID]), {"mode": "emails", "exp": EXPIRES})

    def test_each_build_has_its_own_probe_and_never_logs_it(self):
        builder, world, dynamo, kvs, s3, cfn, lam, runner, http = make()
        self.assertTrue(builder.run())
        again = build.Builder(builder.clients, builder.env, run=runner, http_get=http, clock=world.clock,
                              sleep=world.sleep, log=world.logs.append)
        self.assertTrue(again.run())
        probes = [p["probe"] for p in kvs.puts if "probe" in p]
        self.assertEqual(len(probes), 2)
        self.assertNotEqual(probes[0], probes[1])
        text = "\n".join(world.logs + [json.dumps(dynamo.item(ENV["SANDBOXES_TABLE"], ENV_ID))])
        for value in probes:
            self.assertNotIn(value, text)

    def test_a_failed_build_leaves_the_link_unpublished(self):
        builder, world, dynamo, kvs, s3, cfn, lam, runner, http = make(statuses=(503,), health_timeout=20)
        self.assertFalse(builder.run())
        self.assertEqual(json.loads(kvs.entries[ENV_ID])["mode"], "building")  # 404 to all but the probe
        self.assertEqual(lam.invokes, reaper_call(dynamo))


class FenceTests(unittest.TestCase):
    """F6 round 3: a reaper that finishes between the ownership read and a put never leaves the link reachable."""

    def reaper_finishes(self, dynamo, kvs):
        def finish():
            item = dynamo.tables[ENV["SANDBOXES_TABLE"]][ENV_ID]
            item.update({"deleteRun": {"S": "reaper-run"}, "status": {"S": "deleted"}})
            dynamo.tables[ENV["ACCESS_TABLE"]].pop(ENV_ID, None)
            if kvs.entries.pop(ENV_ID, None) is not None:
                kvs.etag += 1
        return finish

    def assert_gone(self, builder, dynamo, kvs, lam):
        self.assertFalse(builder.run())
        self.assertNotIn(ENV_ID, kvs.entries)
        self.assertNotIn(ENV_ID, dynamo.tables[ENV["ACCESS_TABLE"]])
        self.assertEqual(dynamo.item(ENV["SANDBOXES_TABLE"], ENV_ID)["status"], "deleted")
        self.assertEqual(lam.invokes, [])

    def test_a_reaper_finishing_before_the_probe_put_of_an_absent_key(self):
        builder, world, dynamo, kvs, s3, cfn, lam, runner, http = make()
        kvs.before_probe_put = self.reaper_finishes(dynamo, kvs)
        self.assert_gone(builder, dynamo, kvs, lam)
        self.assertIsNone(runner.deploy())

    def test_a_reaper_finishing_before_the_publication_put(self):
        builder, world, dynamo, kvs, s3, cfn, lam, runner, http = make()
        kvs.before_put = self.reaper_finishes(dynamo, kvs)
        self.assert_gone(builder, dynamo, kvs, lam)

    def test_taking_the_entry_back_retries_transient_errors(self):
        builder, world, dynamo, kvs, s3, cfn, lam, runner, http = make()
        kvs.before_probe_put = self.reaper_finishes(dynamo, kvs)
        kvs.delete_errors = 2
        dynamo.delete_errors = 2
        self.assert_gone(builder, dynamo, kvs, lam)


class CliReasonTests(unittest.TestCase):
    """F7 round 3: stack events are read only when the CLI says the stack operation itself failed."""

    def test_a_cli_rejection_keeps_its_message_even_when_new_events_exist(self):
        builder, world, dynamo, kvs, s3, cfn, lam, runner, http = make()
        cfn.events_after_deploy = [
            {"LogicalResourceId": "Cache", "ResourceType": "AWS::ElastiCache::ServerlessCache",
             "ResourceStatus": "CREATE_FAILED", "ResourceStatusReason": "Quota reached"}]
        runner.deploy_result = (255, "An error occurred (ValidationError): Parameter RulePriority is invalid")
        self.assertFalse(builder.run())
        failure = dynamo.item(ENV["SANDBOXES_TABLE"], ENV_ID)["failure"]
        self.assertIn("Parameter RulePriority is invalid", failure)
        self.assertNotIn("Quota", failure)


class TakeBackEvidenceTests(unittest.TestCase):
    """F6 round 4: a build that lost its item deletes access only on a read that shows the reaper's claim."""

    def newer_publishes_then_reads_fail(self, dynamo, kvs, failures):
        def publish():
            item = dynamo.tables[ENV["SANDBOXES_TABLE"]][ENV_ID]
            item.update({"buildRun": {"S": "newer-build"}, "mode": {"S": "link"}, "status": {"S": "ready"},
                         "readyAt": {"N": str(NOW + 5)}})
            access = dynamo.tables[ENV["ACCESS_TABLE"]].setdefault(ENV_ID, {"id": {"S": ENV_ID}})
            access.update({"mode": {"S": "link"}, "exp": {"N": str(EXPIRES)}})
            kvs.entries[ENV_ID] = json.dumps({"mode": "link", "exp": EXPIRES})
            kvs.etag += 1
            # The older build's next ownership read sees the takeover; the reads after it are throttled.
            dynamo.failing_reads = [1, failures]
        return publish

    def assert_newer_kept(self, builder, dynamo, kvs, lam):
        self.assertFalse(builder.run())
        self.assertEqual(json.loads(kvs.entries[ENV_ID]), {"mode": "link", "exp": EXPIRES})
        self.assertEqual(dynamo.item(ENV["ACCESS_TABLE"], ENV_ID)["mode"], "link")
        self.assertEqual(dynamo.item(ENV["SANDBOXES_TABLE"], ENV_ID)["status"], "ready")
        self.assertNotIn(("DeleteItem", ENV["ACCESS_TABLE"]), dynamo.calls)
        self.assertEqual(lam.invokes, [])

    def test_a_throttled_read_is_retried_before_deciding(self):
        builder, world, dynamo, kvs, s3, cfn, lam, runner, http = make()
        kvs.before_put = self.newer_publishes_then_reads_fail(dynamo, kvs, failures=2)
        self.assert_newer_kept(builder, dynamo, kvs, lam)

    def test_an_unreadable_item_is_no_evidence_of_the_reaper(self):
        builder, world, dynamo, kvs, s3, cfn, lam, runner, http = make()
        kvs.before_put = self.newer_publishes_then_reads_fail(dynamo, kvs, failures=1000)
        self.assert_newer_kept(builder, dynamo, kvs, lam)
        self.assertTrue(any('"take-back-unknown"' in line for line in world.logs))


class StackEventsOnlyOnStackFailureTests(unittest.TestCase):
    """F7 round 4: no stack event is read unless the CLI says the stack operation failed."""

    def test_a_cli_rejection_reads_no_stack_events(self):
        builder, world, dynamo, kvs, s3, cfn, lam, runner, http = make()
        runner.deploy_result = (255, "An error occurred (ValidationError): Parameter RulePriority is invalid")
        self.assertFalse(builder.run())
        self.assertEqual(cfn.event_lookups, 0)
        self.assertIn("Parameter RulePriority is invalid", dynamo.item(ENV["SANDBOXES_TABLE"], ENV_ID)["failure"])

    def test_a_successful_deploy_reads_no_stack_events(self):
        builder, world, dynamo, kvs, s3, cfn, lam, runner, http = make()
        self.assertTrue(builder.run())
        self.assertEqual(cfn.event_lookups, 0)

    def test_a_stack_failure_whose_operation_started_before_this_deploy_keeps_the_cli_message(self):
        builder, world, dynamo, kvs, s3, cfn, lam, runner, http = make()
        old = datetime.fromtimestamp(NOW - 3600, tz=timezone.utc)
        cfn.stack = {"StackStatus": "UPDATE_ROLLBACK_COMPLETE", "LastUpdatedTime": old}
        cfn.events = [
            {"LogicalResourceId": "DataTable", "ResourceType": "AWS::DynamoDB::Table", "Timestamp": old,
             "ResourceStatus": "CREATE_FAILED", "ResourceStatusReason": "Table limit exceeded"},
            {"LogicalResourceId": f"cherry-preview-{ENV_ID}", "ResourceType": "AWS::CloudFormation::Stack",
             "Timestamp": old, "ResourceStatus": "CREATE_IN_PROGRESS", "ResourceStatusReason": "User Initiated"},
        ]
        runner.deploy_result = (255, "Failed to create/update the stack. Run describe-stack-events for details")
        self.assertFalse(builder.run())
        failure = dynamo.item(ENV["SANDBOXES_TABLE"], ENV_ID)["failure"]
        self.assertNotIn("Table limit", failure)
        self.assertIn("describe-stack-events", failure)

    def test_a_stack_failure_of_this_deploy_names_the_resource(self):
        builder, world, dynamo, kvs, s3, cfn, lam, runner, http = make()
        now = datetime.fromtimestamp(NOW, tz=timezone.utc)
        cfn.events_after_deploy = [
            {"LogicalResourceId": "Cache", "ResourceType": "AWS::ElastiCache::ServerlessCache", "Timestamp": now,
             "ResourceStatus": "CREATE_FAILED", "ResourceStatusReason": "Quota reached"},
            {"LogicalResourceId": f"cherry-preview-{ENV_ID}", "ResourceType": "AWS::CloudFormation::Stack",
             "Timestamp": now, "ResourceStatus": "CREATE_IN_PROGRESS", "ResourceStatusReason": "User Initiated"},
        ]
        runner.deploy_result = (255, "Failed to create/update the stack.")
        self.assertFalse(builder.run())
        self.assertIn("Cache: Quota reached", dynamo.item(ENV["SANDBOXES_TABLE"], ENV_ID)["failure"])


class ProbeEntryReadTests(unittest.TestCase):
    """F13: the probe's mode and exp come from the entry as read under the ETag the put is conditioned on."""

    def test_a_write_after_the_probe_reads_the_entry_is_not_undone(self):
        builder, world, dynamo, kvs, s3, cfn, lam, runner, http = make()
        kvs.entries[ENV_ID] = json.dumps({"mode": "link", "exp": EXPIRES - 100})

        def app_switches_to_emails():
            kvs.entries[ENV_ID] = json.dumps({"mode": "emails", "exp": EXPIRES - 50})
            kvs.etag += 1

        kvs.after_get = app_switches_to_emails
        self.assertTrue(builder.run())
        during = http.entries[0]
        self.assertEqual((during["mode"], during["exp"]), ("emails", EXPIRES - 50))


class FailEvidenceTests(unittest.TestCase):
    """F6 round 4, same defect in fail(): the reaper is called only after failed was written on this build's item."""

    def failing_failed_write(self, dynamo, times):
        count = [times]

        def refuse(table, expression):
            if table == ENV["SANDBOXES_TABLE"] and ":failed" in expression and count[0] > 0:
                count[0] -= 1
                return True
            return False
        return refuse

    def test_a_throttled_failed_write_is_retried_then_the_reaper_called(self):
        builder, world, dynamo, kvs, s3, cfn, lam, runner, http = make(statuses=(503,), health_timeout=20)
        dynamo.fail_update = self.failing_failed_write(dynamo, 2)
        self.assertFalse(builder.run())
        self.assertEqual(dynamo.item(ENV["SANDBOXES_TABLE"], ENV_ID)["status"], "failed")
        self.assertEqual(lam.invokes, reaper_call(dynamo))

    def test_an_unwritable_failed_status_does_not_call_the_reaper(self):
        builder, world, dynamo, kvs, s3, cfn, lam, runner, http = make(statuses=(503,), health_timeout=20)
        dynamo.fail_update = self.failing_failed_write(dynamo, 1000)
        self.assertFalse(builder.run())
        self.assertEqual(dynamo.item(ENV["SANDBOXES_TABLE"], ENV_ID)["status"], "building")
        self.assertEqual(lam.invokes, [])
        self.assertTrue(any('"status-write-failed"' in line for line in world.logs))

    def test_a_failure_before_the_claim_writes_nothing_and_calls_no_reaper(self):
        builder, world, dynamo, kvs, s3, cfn, lam, runner, http = make()
        dynamo.failing_reads = [0, 1]  # the first read of the item fails
        self.assertFalse(builder.run())
        self.assertNotIn(("UpdateItem", ENV["SANDBOXES_TABLE"]), dynamo.calls)
        self.assertEqual(dynamo.item(ENV["SANDBOXES_TABLE"], ENV_ID)["status"], "building")
        self.assertEqual(lam.invokes, [])
        self.assertEqual(kvs.entries, {})


class OperationOwnershipTests(unittest.TestCase):
    """F7 round 5: an event counts only when its operation began after the stack's last update before this deploy."""

    def stack_events(self, when, reason):
        stamp = datetime.fromtimestamp(when, tz=timezone.utc)
        return [
            {"LogicalResourceId": "DataTable", "ResourceType": "AWS::DynamoDB::Table", "Timestamp": stamp,
             "ResourceStatus": "UPDATE_FAILED", "ResourceStatusReason": reason},
            {"LogicalResourceId": f"cherry-preview-{ENV_ID}", "ResourceType": "AWS::CloudFormation::Stack",
             "Timestamp": stamp, "ResourceStatus": "UPDATE_IN_PROGRESS", "ResourceStatusReason": "User Initiated"},
        ]

    def run_failing(self, cfn_setup):
        builder, world, dynamo, kvs, s3, cfn, lam, runner, http = make()
        cfn_setup(cfn)
        runner.deploy_result = (255, "Failed to create/update the stack. Run describe-stack-events for details")
        self.assertFalse(builder.run())
        return dynamo.item(ENV["SANDBOXES_TABLE"], ENV_ID)["failure"]

    def test_a_failure_from_seconds_before_the_deploy_keeps_the_cli_message(self):
        def setup(cfn):
            cfn.stack = {"StackStatus": "UPDATE_ROLLBACK_COMPLETE",
                         "LastUpdatedTime": datetime.fromtimestamp(NOW - 10, tz=timezone.utc)}
            cfn.events = self.stack_events(NOW - 10, "Old table error")
        failure = self.run_failing(setup)
        self.assertNotIn("Old table error", failure)
        self.assertIn("describe-stack-events", failure)

    def test_an_operation_newer_than_the_last_update_names_the_resource(self):
        def setup(cfn):
            cfn.stack = {"StackStatus": "UPDATE_COMPLETE",
                         "LastUpdatedTime": datetime.fromtimestamp(NOW - 10, tz=timezone.utc)}
            cfn.events = self.stack_events(NOW - 10, "Old table error")
            cfn.events_after_deploy = self.stack_events(NOW + 5, "New table error")
        self.assertIn("DataTable: New table error", self.run_failing(setup))

    def test_events_without_their_operation_start_keep_the_cli_message(self):
        def setup(cfn):
            cfn.events_after_deploy = self.stack_events(NOW + 5, "New table error")[:1]
        self.assertNotIn("New table error", self.run_failing(setup))

    def test_an_unreadable_stack_before_the_deploy_keeps_the_cli_message(self):
        def setup(cfn):
            cfn.describe_errors = 1
            cfn.events_after_deploy = self.stack_events(NOW + 5, "New table error")
        self.assertNotIn("New table error", self.run_failing(setup))

    def test_the_stack_before_the_deploy_is_read_but_no_event(self):
        builder, world, dynamo, kvs, s3, cfn, lam, runner, http = make()
        runner.deploy_result = (255, "An error occurred (ValidationError): Parameter RulePriority is invalid")
        self.assertFalse(builder.run())
        self.assertEqual(cfn.event_lookups, 0)


class ObservedClaimTests(unittest.TestCase):
    """F6 round 5: a reaper claim the build saw is the evidence; a later unreadable item does not erase it."""

    def test_a_seen_reaper_claim_takes_the_probe_back_even_when_reads_then_fail(self):
        builder, world, dynamo, kvs, s3, cfn, lam, runner, http = make()

        def reaper_finishes_then_reads_fail():
            item = dynamo.tables[ENV["SANDBOXES_TABLE"]][ENV_ID]
            item.update({"deleteRun": {"S": "reaper-run"}, "status": {"S": "deleted"}})
            dynamo.failing_reads = [1, 1000]  # the read after the put sees the claim; every later read fails

        kvs.before_probe_put = reaper_finishes_then_reads_fail
        self.assertFalse(builder.run())
        self.assertNotIn(ENV_ID, kvs.entries)
        self.assertIsNone(runner.deploy())
        self.assertEqual(lam.invokes, [])


class ReaperRequestTests(unittest.TestCase):
    """F6 round 5: fail() fences its reaper request to this build with {"id", "buildRun"}."""

    def test_the_reaper_request_names_this_build(self):
        builder, world, dynamo, kvs, s3, cfn, lam, runner, http = make(statuses=(503,), health_timeout=20)
        self.assertFalse(builder.run())
        self.assertEqual(lam.invokes, [(ENV["REAPER_ARN"], "Event", {"id": ENV_ID, "buildRun": builder.build_run})])
        self.assertEqual(dynamo.item(ENV["SANDBOXES_TABLE"], ENV_ID)["buildRun"], builder.build_run)
        self.assertRegex(builder.build_run, r"^[A-Za-z0-9_-]{1,64}$")  # the reaper's BUILD_RUN_PATTERN


class LogTests(unittest.TestCase):
    def all_text(self, world, dynamo):
        item = dynamo.item(ENV["SANDBOXES_TABLE"], ENV_ID)
        return "\n".join(world.logs + [item.get("failure", "")])

    def assert_clean(self, text):
        self.assertTrue(text)
        self.assertNotIn(EMAIL, text)
        self.assertNotIn(HASH, text)
        self.assertNotIn(SHA, text)
        self.assertIsNone(EMAIL_RE.search(text), text)
        self.assertIsNone(HASH_RE.search(text), text)

    def test_no_log_holds_an_email_or_a_hash_on_ready(self):
        access = {"id": {"S": ENV_ID}, "emailHashes": {"SS": [HASH]}}
        builder, world, dynamo, kvs, s3, cfn, lam, runner, http = make(access=access, statuses=(503, 200))
        self.assertTrue(builder.run())
        self.assert_clean(self.all_text(world, dynamo))
        for line in world.logs:
            json.loads(line)

    def test_no_log_holds_an_email_or_a_hash_on_failure(self):
        access = {"id": {"S": ENV_ID}, "emailHashes": {"SS": [HASH]}}
        builder, world, dynamo, kvs, s3, cfn, lam, runner, http = make(access=access)
        runner.deploy_result = (255, f"failed for {EMAIL} with {HASH} at {SHA}")
        cfn.events_after_deploy = [{"LogicalResourceId": "DataTable", "ResourceStatus": "CREATE_FAILED",
                                    "ResourceStatusReason": f"owner {EMAIL} key {HASH}"}]
        self.assertFalse(builder.run())
        self.assert_clean(self.all_text(world, dynamo))

    def test_no_log_holds_an_email_or_a_hash_on_a_health_timeout(self):
        builder, world, dynamo, kvs, s3, cfn, lam, runner, http = make(
            statuses=(ConnectionError(f"refused for {EMAIL} {HASH}"),), health_timeout=20)
        self.assertFalse(builder.run())
        self.assert_clean(self.all_text(world, dynamo))


if __name__ == "__main__":
    unittest.main()
