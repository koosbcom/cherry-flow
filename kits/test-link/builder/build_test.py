"""Tests for cherry-preview-builder (build.py) with in-memory fakes of every AWS client, the shell, HTTP and a fixed clock.

Run from this folder: python3 -m unittest -v build_test   (scripts/test-link-tests.sh does this).
The sample app samples/test-link-app (its cherry-preview.json included) is the fixture. Every id, e-mail and hash
below is invented.
"""
import io
import json
import os
import re
import unittest
import zipfile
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


class FakeDynamo:
    def __init__(self, world):
        self.world = world
        self.tables = {ENV["SANDBOXES_TABLE"]: {}, ENV["ACCESS_TABLE"]: {}, DATA_TABLE: {}}
        self.calls = []
        self.fail_update = None

    def get_item(self, TableName, Key, ConsistentRead=False):
        self.calls.append(("GetItem", TableName))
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
        item = self.tables[TableName].setdefault(key, {"id": {"S": key}})
        if ConditionExpression and "NOT" in ConditionExpression and "status" in item:
            going = {v["S"] for k, v in values.items() if k.startswith(":going")}
            if item["status"]["S"] in going:
                raise FakeClientError("ConditionalCheckFailedException", "the condition failed")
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

    def describe_key_value_store(self, KvsARN):
        return {"ETag": f"etag-{self.etag}"}

    def put_key(self, KvsARN, Key, Value, IfMatch):
        if IfMatch != f"etag-{self.etag}":
            raise FakeClientError("ConflictException", "stale etag")
        self.entries[Key] = Value
        self.etag += 1
        self.world.note(("kvs", Key))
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

    def describe_stack_resources(self, StackName):
        return {"StackResources": [
            {"LogicalResourceId": "DataTable", "ResourceType": "AWS::DynamoDB::Table",
             "PhysicalResourceId": DATA_TABLE},
            {"LogicalResourceId": "FilesBucket", "ResourceType": "AWS::S3::Bucket",
             "PhysicalResourceId": f"cherry-preview-{ENV_ID}-files"},
        ]}

    def describe_stack_events(self, StackName):
        return {"StackEvents": self.events}


class FakeEcr:
    def describe_images(self, repositoryName, imageIds):
        return {"imageDetails": [{"imageDigest": "sha256:" + "ab" * 32, "imageTags": [imageIds[0]["imageTag"]]}]}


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

    def __call__(self, argv, cwd=None, stdin=None):
        self.commands.append(list(argv))
        if argv[:3] == ["aws", "cloudformation", "deploy"]:
            self.world.note(("deploy",))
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

    def __call__(self, url, timeout):
        self.urls.append(url)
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
        self.assertEqual(lam.invokes, [(ENV["REAPER_ARN"], "Event", {"id": ENV_ID})])
        self.assertEqual(kvs.entries, {})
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
        self.assertLessEqual(checks[-1] - started, 60)
        self.assertGreaterEqual(world.now - started, 60)
        self.assertEqual(len(checks), 7)  # 0, 10, ... 60 s

    def test_the_default_health_limit_waits_25_minutes_on_the_clock(self):
        builder, world, dynamo, kvs, s3, cfn, lam, runner, http = make(statuses=(ConnectionError("down"),))
        self.assertFalse(builder.run())
        self.assert_failed(dynamo, lam, kvs, "health")
        checks = [t for e, t in world.events if e[0] == "health"]
        self.assertEqual(checks[-1] - checks[0], 25 * 60)

    def test_a_failed_deploy_writes_failed_with_the_reason_and_calls_the_reaper(self):
        builder, world, dynamo, kvs, s3, cfn, lam, runner, http = make()
        runner.deploy_result = (255, "Failed to create/update the stack.")
        cfn.events = [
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
        self.assertEqual(lam.invokes, [(ENV["REAPER_ARN"], "Event", {"id": ENV_ID})])

    def test_a_link_already_being_deleted_is_left_alone(self):
        builder, world, dynamo, kvs, s3, cfn, lam, runner, http = make(sandbox={"status": {"S": "deleting"}})
        self.assertFalse(builder.run())
        self.assertEqual(dynamo.item(ENV["SANDBOXES_TABLE"], ENV_ID)["status"], "deleting")
        self.assertIsNone(runner.deploy())
        self.assertEqual(lam.invokes, [])
        self.assertEqual(kvs.entries, {})

    def test_deleting_started_during_the_build_stops_before_access(self):
        builder, world, dynamo, kvs, s3, cfn, lam, runner, http = make()

        def answer(url, timeout):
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
        cfn.events = [{"LogicalResourceId": "DataTable", "ResourceStatus": "CREATE_FAILED",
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
