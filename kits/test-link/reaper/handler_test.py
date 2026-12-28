"""Tests for cherry-preview-reaper (handler.py) with in-memory fakes of every AWS client and a fixed clock.

Run from this folder: python3 -m unittest -v handler_test   (scripts/test-link-tests.sh does this).
Every id, e-mail and hash below is invented.
"""
import json
import re
import unittest

import handler

NOW = 1_800_000_000.0  # fixed clock, epoch seconds
HOUR = 3600.0
ENV = {
    "SANDBOXES_TABLE": "cherry-preview-sandboxes",
    "ACCESS_TABLE": "cherry-preview-edge-access",
    "ACCESS_KVS_ARN": "arn:aws:cloudfront::111122223333:key-value-store/kvs-fake",
    "ARTIFACTS_BUCKET": "cherry-preview-ops-artifacts",
    "ECR_REPOSITORY": "cherry-preview",
    "SCHEDULE_GROUP": "cherry-preview",
    "DEPLOY_ROLE_ARN": "arn:aws:iam::111122223333:role/cherry-preview-deploy",
}
ID_A = "aaaaaaaaaaaaaaaaaaaaaaaaaa"
ID_B = "bbbbbbbbbbbbbbbbbbbbbbbbbb"
ID_C = "cccccccccccccccccccccccccc"
ID_D = "dddddddddddddddddddddddddd"
ID_E = "eeeeeeeeeeeeeeeeeeeeeeeeee"
ID_F = "ffffffffffffffffffffffffff"
ID_G = "gggggggggggggggggggggggggg"
EMAIL = "pessoa.teste@exemplo.invalid"
HASH = "9f86d081884c7d659a2feaa0c55ad015a3bf4f1b2b0b822cd15d6c15b0f00a08"
EMAIL_RE = re.compile(r"[^\s@\"']+@[^\s@\"']+\.[a-z]{2,}", re.I)
HASH_RE = re.compile(r"\b[0-9a-f]{32,}\b", re.I)


class FakeClientError(Exception):
    def __init__(self, code, message=""):
        super().__init__(f"An error occurred ({code}): {message}")
        self.response = {"Error": {"Code": code, "Message": message}}


def typed(value):
    if isinstance(value, bool):
        return {"BOOL": value}
    if isinstance(value, (int, float)):
        return {"N": repr(value) if isinstance(value, float) else str(value)}
    if isinstance(value, list):
        return {"L": [typed(v) for v in value]}
    return {"S": value}


def plain(attr):
    (kind, value), = attr.items()
    if kind == "N":
        return float(value)
    if kind == "L":
        return [plain(v) for v in value]
    return value


class World:
    """All fake AWS state plus one ordered log of every call, shared by the fake clients."""

    def __init__(self):
        self.calls = []
        self.sandboxes = {}  # id -> {attr: typed}
        self.access = {}  # id -> item
        self.kvs = {}  # key -> value
        self.kvs_etag = 1
        self.kvs_conflicts = 0
        self.buckets = {}  # name -> {"tags": {}, "versions": [(key, version)], "markers": [...]}
        self.bucket_errors = {}  # name -> error message on delete_objects
        self.artifacts = []  # keys in the artifacts bucket
        self.stacks = {}  # name -> dict
        self.images = []  # tags in ECR
        self.schedules = set()
        self.logs = []
        self.hooks = {}  # (service, op) -> function run once, just before that call is served
        self.update_errors = {}  # (id, status written) -> error code raised by update_item
        self.kvs_gone = False
        self.artifacts_gone = False
        self.repo_gone_on_delete = False
        self.get_errors = set()  # ids whose get_item fails

    def call(self, service, op, **kw):
        self.calls.append((service, op, kw))
        hook = self.hooks.pop((service, op), None)
        if hook:
            hook()

    def index(self, service, op, **match):
        for i, (s, o, kw) in enumerate(self.calls):
            if s == service and o == op and all(kw.get(k) == v for k, v in match.items()):
                return i
        return -1

    def ops(self, service, op):
        return [kw for s, o, kw in self.calls if s == service and o == op]

    def item(self, env_id):
        raw = self.sandboxes.get(env_id)
        return None if raw is None else {k: plain(v) for k, v in raw.items()}

    def put(self, env_id, **attrs):
        self.sandboxes[env_id] = {"id": {"S": env_id}, **{k: typed(v) for k, v in attrs.items()}}

    def add_env(self, env_id, *, expires=NOW + HOUR, status="ready", item=True, stack=True, tag=True,
                bucket=True, delete_result="DELETE_COMPLETE", **extra):
        if item:
            self.put(env_id, status=status, expiresAt=expires, **extra)
        self.access[env_id] = {"id": {"S": env_id}, "emails": {"L": [{"S": EMAIL}]}, "hashes": {"L": [{"S": HASH}]}}
        self.kvs[env_id] = json.dumps({"mode": "emails", "exp": int(expires)})
        bucket_name = f"cherry-preview-env-{env_id}-web"
        if bucket:
            self.buckets[bucket_name] = {"tags": {handler.ID_TAG: env_id},
                                         "versions": [("index.html", "v1"), ("index.html", "v2")],
                                         "markers": [("old.txt", "m1")]}
        if stack:
            tags = [{"Key": handler.ID_TAG, "Value": env_id}]
            if tag:
                tags.append({"Key": handler.EXPIRES_TAG, "Value": str(int(expires))})
            self.stacks[f"cherry-preview-{env_id}"] = {
                "StackId": f"arn:aws:cloudformation:us-east-1:111122223333:stack/cherry-preview-{env_id}/x",
                "StackStatus": "CREATE_COMPLETE", "Tags": tags, "delete_result": delete_result,
                "resources": [bucket_name] if bucket else [], "events": []}
        self.images += [env_id, f"{env_id}-api"]
        self.artifacts.append(f"{env_id}/owner-repo.zip")
        self.schedules.add(f"cherry-preview-{env_id}")


def not_found(code="ResourceNotFoundException"):
    return FakeClientError(code, "not found")


class FakeDynamo:
    def __init__(self, w):
        self.w = w

    def table(self, name):
        return self.w.sandboxes if name == ENV["SANDBOXES_TABLE"] else self.w.access

    def get_item(self, TableName, Key, ConsistentRead=False):
        self.w.call("dynamodb", "get_item", TableName=TableName, id=Key["id"]["S"])
        if Key["id"]["S"] in self.w.get_errors:
            raise FakeClientError("InternalServerError", "try again")
        item = self.table(TableName).get(Key["id"]["S"])
        return {"Item": dict(item)} if item else {}

    def delete_item(self, TableName, Key):
        self.w.call("dynamodb", "delete_item", TableName=TableName, id=Key["id"]["S"])
        self.table(TableName).pop(Key["id"]["S"], None)
        return {}

    def scan(self, TableName, ConsistentRead=False, ExclusiveStartKey=None):
        self.w.call("dynamodb", "scan", TableName=TableName)
        items = sorted(self.table(TableName).values(), key=lambda i: i["id"]["S"])
        start = 0
        if ExclusiveStartKey:
            start = [i["id"]["S"] for i in items].index(ExclusiveStartKey["id"]["S"]) + 1
        page = items[start:start + 2]  # small pages to exercise LastEvaluatedKey
        out = {"Items": [dict(i) for i in page]}
        if start + 2 < len(items):
            out["LastEvaluatedKey"] = {"id": page[-1]["id"]}
        return out

    def update_item(self, TableName, Key, UpdateExpression, ExpressionAttributeNames=None,
                    ExpressionAttributeValues=None, ConditionExpression=None):
        env_id = Key["id"]["S"]
        names = ExpressionAttributeNames or {}
        values = ExpressionAttributeValues or {}
        self.w.call("dynamodb", "update_item", TableName=TableName, id=env_id, expr=UpdateExpression,
                    values={k: plain(v) for k, v in values.items()})
        code = self.w.update_errors.get((env_id, plain(values[":status"]) if ":status" in values else None))
        if code:
            raise FakeClientError(code, "write refused")
        current = self.table(TableName).get(env_id, {})
        if ConditionExpression and not check_condition(ConditionExpression, current, names, values):
            raise FakeClientError("ConditionalCheckFailedException", "The conditional request failed")
        item = self.table(TableName).setdefault(env_id, {"id": {"S": env_id}})
        sections = re.split(r"\b(SET|REMOVE)\b", UpdateExpression)
        mode = None
        for part in sections:
            part = part.strip()
            if part in ("SET", "REMOVE"):
                mode = part
                continue
            if not part:
                continue
            for clause in [c.strip() for c in part.split(",")] if mode == "REMOVE" else split_set(part):
                if mode == "REMOVE":
                    item.pop(names.get(clause, clause), None)
                    continue
                left, right = [s.strip() for s in clause.split("=", 1)]
                attr = names.get(left, left)
                item[attr] = typed(eval_value(right, item, names, values))
        return {}


_MISSING = object()


def check_condition(expr, item, names, values):
    """The few ConditionExpression forms the reaper uses: attribute_not_exists, =, <>, AND, OR and parentheses.
    A comparison with a missing attribute is false, as in DynamoDB."""
    def attr(name):
        key = names.get(name, name)
        return plain(item[key]) if key in item else _MISSING

    def compare(a, op, b):
        if a is _MISSING or b is _MISSING:
            return False
        if op == "<":
            return a < b
        return a == b if op == "=" else a != b

    text = re.sub(r"attribute_not_exists\((#\w+)\)", lambda m: f"(A({m.group(1)!r}) is M)", expr)
    text = re.sub(r"attribute_exists\((#\w+)\)", lambda m: f"(A({m.group(1)!r}) is not M)", text)
    text = re.sub(r"(#\w+)\s*(=|<>|<)\s*(:\w+)", lambda m: f"C(A({m.group(1)!r}), {m.group(2)!r}, V({m.group(3)!r}))",
                  text)
    text = text.replace(" AND ", " and ").replace(" OR ", " or ")
    return eval(text, {"__builtins__": {}},
                {"A": attr, "V": lambda k: plain(values[k]), "C": compare, "M": _MISSING})


def split_set(text):
    out, depth, cur = [], 0, ""
    for ch in text:
        if ch == "(":
            depth += 1
        elif ch == ")":
            depth -= 1
        if ch == "," and depth == 0:
            out.append(cur.strip())
            cur = ""
        else:
            cur += ch
    if cur.strip():
        out.append(cur.strip())
    return out


def eval_value(expr, item, names, values):
    if "+" in expr:
        a, b = expr.split("+", 1)
        return eval_value(a.strip(), item, names, values) + eval_value(b.strip(), item, names, values)
    m = re.fullmatch(r"if_not_exists\((\S+?),\s*(\S+?)\)", expr)
    if m:
        attr = names.get(m.group(1), m.group(1))
        return plain(item[attr]) if attr in item else plain(values[m.group(2)])
    return plain(values[expr])


class FakeKvs:
    def __init__(self, w):
        self.w = w

    def describe_key_value_store(self, KvsARN):
        self.w.call("kvs", "describe_key_value_store", KvsARN=KvsARN)
        if self.w.kvs_gone:
            raise not_found()
        return {"ETag": f"etag-{self.w.kvs_etag}"}

    def delete_key(self, KvsARN, Key, IfMatch):
        self.w.call("kvs", "delete_key", KvsARN=KvsARN, Key=Key, IfMatch=IfMatch)
        if self.w.kvs_conflicts:
            self.w.kvs_conflicts -= 1
            self.w.kvs_etag += 1
            raise FakeClientError("ConflictException", "etag changed")
        if IfMatch != f"etag-{self.w.kvs_etag}":
            raise FakeClientError("ConflictException", "etag mismatch")
        if Key not in self.w.kvs:
            raise not_found()
        del self.w.kvs[Key]
        self.w.kvs_etag += 1
        return {"ETag": f"etag-{self.w.kvs_etag}"}


class FakeS3:
    def __init__(self, w):
        self.w = w

    def list_object_versions(self, Bucket, Prefix="", KeyMarker=None, VersionIdMarker=None):
        self.w.call("s3", "list_object_versions", Bucket=Bucket)
        b = self.w.buckets.get(Bucket)
        if b is None:
            raise FakeClientError("NoSuchBucket", "gone")
        return {"Versions": [{"Key": k, "VersionId": v} for k, v in b["versions"]],
                "DeleteMarkers": [{"Key": k, "VersionId": v} for k, v in b["markers"]], "IsTruncated": False}

    def list_objects_v2(self, Bucket, Prefix="", ContinuationToken=None):
        self.w.call("s3", "list_objects_v2", Bucket=Bucket, Prefix=Prefix)
        if self.w.artifacts_gone:
            raise FakeClientError("NoSuchBucket", "gone")
        return {"Contents": [{"Key": k} for k in self.w.artifacts if k.startswith(Prefix)], "IsTruncated": False}

    def delete_objects(self, Bucket, Delete):
        self.w.call("s3", "delete_objects", Bucket=Bucket, Objects=Delete["Objects"])
        if Bucket in self.w.bucket_errors:
            first = Delete["Objects"][0]
            return {"Errors": [{"Key": first["Key"], "Code": "AccessDenied", "Message": self.w.bucket_errors[Bucket]}]}
        if Bucket == ENV["ARTIFACTS_BUCKET"]:
            gone = {o["Key"] for o in Delete["Objects"]}
            self.w.artifacts = [k for k in self.w.artifacts if k not in gone]
            return {}
        b = self.w.buckets.get(Bucket)
        if b is None:
            raise FakeClientError("NoSuchBucket", "gone")
        gone = {(o["Key"], o.get("VersionId")) for o in Delete["Objects"]}
        b["versions"] = [v for v in b["versions"] if v not in gone]
        b["markers"] = [v for v in b["markers"] if v not in gone]
        return {}


class FakeTagging:
    def __init__(self, w):
        self.w = w

    def get_resources(self, TagFilters, ResourceTypeFilters=None, PaginationToken=""):
        self.w.call("tagging", "get_resources", TagFilters=TagFilters)
        key, values = TagFilters[0]["Key"], TagFilters[0]["Values"]
        out = [{"ResourceARN": f"arn:aws:s3:::{name}"} for name, b in sorted(self.w.buckets.items())
               if b["tags"].get(key) in values]
        return {"ResourceTagMappingList": out, "PaginationToken": ""}


class FakeCfn:
    def __init__(self, w):
        self.w = w

    def find(self, name_or_id):
        for name, s in self.w.stacks.items():
            if name_or_id in (name, s["StackId"]):
                return name, s
        return None, None

    def describe_stacks(self, StackName):
        self.w.call("cfn", "describe_stacks", StackName=StackName)
        name, s = self.find(StackName)
        if s is None or (StackName == name and s["StackStatus"] == "DELETE_COMPLETE"):
            raise FakeClientError("ValidationError", f"Stack with id {StackName} does not exist")
        if s["StackStatus"] == "DELETE_IN_PROGRESS" and s["delete_result"] != "hang":
            s["StackStatus"] = s["delete_result"]
            if s["delete_result"] == "DELETE_FAILED":
                s["events"] = [{"ResourceStatus": "DELETE_FAILED", "LogicalResourceId": "WebBucket",
                                "ResourceStatusReason": f"The bucket you tried to delete is not empty ({EMAIL})"}]
        return {"Stacks": [{"StackName": name, "StackId": s["StackId"], "StackStatus": s["StackStatus"],
                            "Tags": s["Tags"]}]}

    def describe_stack_resources(self, StackName):
        self.w.call("cfn", "describe_stack_resources", StackName=StackName)
        _, s = self.find(StackName)
        if s is None:
            raise FakeClientError("ValidationError", f"Stack with id {StackName} does not exist")
        return {"StackResources": [{"ResourceType": "AWS::S3::Bucket", "PhysicalResourceId": b}
                                   for b in s["resources"]]}

    def describe_stack_events(self, StackName):
        self.w.call("cfn", "describe_stack_events", StackName=StackName)
        _, s = self.find(StackName)
        return {"StackEvents": list(s["events"]) if s else []}

    def delete_stack(self, StackName, RoleARN=None):
        self.w.call("cfn", "delete_stack", StackName=StackName, RoleARN=RoleARN)
        _, s = self.find(StackName)
        if s is not None and s["StackStatus"] != "DELETE_COMPLETE":
            s["StackStatus"] = "DELETE_IN_PROGRESS"
        return {}

    def list_stacks(self, StackStatusFilter=None, NextToken=None):
        self.w.call("cfn", "list_stacks")
        return {"StackSummaries": [{"StackName": n, "StackId": s["StackId"], "StackStatus": s["StackStatus"]}
                                   for n, s in sorted(self.w.stacks.items())
                                   if StackStatusFilter is None or s["StackStatus"] in StackStatusFilter]}


class FakeEcr:
    def __init__(self, w):
        self.w = w

    def list_images(self, repositoryName, filter=None, nextToken=None):
        self.w.call("ecr", "list_images", repositoryName=repositoryName)
        return {"imageIds": [{"imageTag": t, "imageDigest": f"sha256:{i:064x}"} for i, t in enumerate(self.w.images)]}

    def batch_delete_image(self, repositoryName, imageIds):
        self.w.call("ecr", "batch_delete_image", imageIds=imageIds)
        if self.w.repo_gone_on_delete:
            raise FakeClientError("RepositoryNotFoundException", "gone")
        gone = {i["imageTag"] for i in imageIds}
        self.w.images = [t for t in self.w.images if t not in gone]
        return {"imageIds": imageIds, "failures": []}


class FakeScheduler:
    def __init__(self, w):
        self.w = w

    def delete_schedule(self, Name, GroupName):
        self.w.call("scheduler", "delete_schedule", Name=Name, GroupName=GroupName)
        if Name not in self.w.schedules:
            raise not_found()
        self.w.schedules.remove(Name)
        return {}


class Clock:
    def __init__(self, now=NOW):
        self.now = now

    def __call__(self):
        return self.now

    def sleep(self, seconds):
        self.now += seconds


def make(w, now=NOW, budget=600):
    clock = Clock(now)
    clients = {"dynamodb": FakeDynamo(w), "kvs": FakeKvs(w), "s3": FakeS3(w), "tagging": FakeTagging(w),
               "cloudformation": FakeCfn(w), "ecr": FakeEcr(w), "scheduler": FakeScheduler(w)}
    return handler.Reaper(clients, ENV, clock=clock, sleep=clock.sleep, log=w.logs.append, budget=budget), clock


class DeleteOneTests(unittest.TestCase):
    def test_access_goes_before_the_stack_and_buckets_are_emptied_first(self):
        w = World()
        w.add_env(ID_A)
        w.add_env(ID_B)
        reaper, _ = make(w)
        result = reaper.run({"id": ID_A})
        self.assertEqual(result, {"deleted": [ID_A], "failed": [], "skipped": []})
        stack_delete = w.index("cfn", "delete_stack", StackName=f"cherry-preview-{ID_A}")
        self.assertGreater(stack_delete, -1)
        self.assertEqual(w.ops("cfn", "delete_stack")[0]["RoleARN"], ENV["DEPLOY_ROLE_ARN"])
        kvs_delete = w.index("kvs", "delete_key", Key=ID_A)
        access_delete = w.index("dynamodb", "delete_item", TableName=ENV["ACCESS_TABLE"], id=ID_A)
        deleting = next(i for i, (s, o, kw) in enumerate(w.calls)
                        if o == "update_item" and kw["values"].get(":status") == "deleting")
        emptied = w.index("s3", "delete_objects", Bucket=f"cherry-preview-env-{ID_A}-web")
        self.assertTrue(-1 < kvs_delete < deleting, "the KVS entry goes before deleting is written")
        self.assertTrue(-1 < access_delete < deleting, "the access item goes before deleting is written")
        self.assertTrue(deleting < emptied < stack_delete, "buckets are emptied after deleting, before the stack")
        objects = w.ops("s3", "delete_objects")[0]["Objects"]
        self.assertEqual({(o["Key"], o["VersionId"]) for o in objects},
                         {("index.html", "v1"), ("index.html", "v2"), ("old.txt", "m1")}, "every version and marker")
        self.assertNotIn(ID_A, w.kvs)
        self.assertNotIn(ID_A, w.access)
        self.assertNotIn(f"cherry-preview-{ID_A}", w.schedules)
        self.assertEqual(w.images, [ID_B, f"{ID_B}-api"], "only this id's images go")
        self.assertEqual(w.artifacts, [f"{ID_B}/owner-repo.zip"])
        self.assertEqual(w.stacks[f"cherry-preview-{ID_A}"]["StackStatus"], "DELETE_COMPLETE")
        item = w.item(ID_A)
        self.assertEqual(item["status"], "deleted")
        self.assertEqual(item["deletedAt"], NOW)
        self.assertIn(ID_B, w.kvs)
        self.assertEqual(w.stacks[f"cherry-preview-{ID_B}"]["StackStatus"], "CREATE_COMPLETE")

    def test_a_kvs_etag_conflict_is_retried(self):
        w = World()
        w.add_env(ID_A)
        w.kvs_conflicts = 1
        reaper, _ = make(w)
        reaper.run({"id": ID_A})
        self.assertNotIn(ID_A, w.kvs)
        self.assertEqual(w.item(ID_A)["status"], "deleted")

    def test_every_step_passes_when_the_resources_are_already_gone(self):
        w = World()
        w.put(ID_A, status="delete-failed", expiresAt=NOW - HOUR, failedAt=NOW - HOUR, deleteAttempts=1)
        reaper, _ = make(w)
        self.assertEqual(reaper.run({"id": ID_A})["deleted"], [ID_A])
        self.assertEqual(w.item(ID_A)["status"], "deleted")
        self.assertNotIn("reason", w.item(ID_A))
        self.assertEqual(w.ops("cfn", "delete_stack"), [], "no stack, nothing to delete")

    def test_a_failed_stack_delete_writes_delete_failed_with_the_reason(self):
        w = World()
        w.add_env(ID_A, delete_result="DELETE_FAILED")
        reaper, _ = make(w)
        result = reaper.run({"id": ID_A})
        self.assertEqual(result["failed"], [ID_A])
        item = w.item(ID_A)
        self.assertEqual(item["status"], "delete-failed")
        self.assertIn("WebBucket", item["reason"])
        self.assertIn("not empty", item["reason"])
        self.assertEqual(item["failedAt"], NOW)
        self.assertEqual(item["deleteAttempts"], 1)
        self.assertNotIn(ID_A, w.kvs, "the link stays closed")
        self.assertIn(f"cherry-preview-{ID_A}", w.schedules, "the steps after the stack did not run")

    def test_a_bucket_that_cannot_be_emptied_fails_before_the_stack_delete(self):
        w = World()
        w.add_env(ID_A)
        w.bucket_errors[f"cherry-preview-env-{ID_A}-web"] = "Access Denied"
        reaper, _ = make(w)
        reaper.run({"id": ID_A})
        self.assertEqual(w.ops("cfn", "delete_stack"), [])
        item = w.item(ID_A)
        self.assertEqual(item["status"], "delete-failed")
        self.assertIn("Access Denied", item["reason"])
        self.assertIn(f"cherry-preview-env-{ID_A}-web", item["reason"])

    def test_a_stack_delete_that_outlives_the_budget_is_a_failure(self):
        w = World()
        w.add_env(ID_A, delete_result="hang")
        reaper, clock = make(w, budget=120)
        reaper.run({"id": ID_A})
        item = w.item(ID_A)
        self.assertEqual(item["status"], "delete-failed")
        self.assertIn("still deleting", item["reason"])
        self.assertLessEqual(clock.now - NOW, 120 + handler.POLL_SECONDS)

    def test_a_failure_writing_the_status_does_not_hide_the_first_error(self):
        w = World()
        w.add_env(ID_A, delete_result="DELETE_FAILED")
        w.update_errors[(ID_A, "delete-failed")] = "ProvisionedThroughputExceededException"
        reaper, _ = make(w)
        self.assertEqual(reaper.run({"id": ID_A})["failed"], [ID_A])
        self.assertTrue(any("WebBucket" in line for line in w.logs), w.logs)
        lines = [json.loads(line) for line in w.logs]
        self.assertIn({"event": "status-write-failed", "id": ID_A, "status": "delete-failed",
                       "reason": "FakeClientError: An error occurred (ProvisionedThroughputExceededException): "
                                 "write refused"}, lines)

    def test_every_step_passes_when_the_store_bucket_or_repository_is_already_gone(self):
        w = World()
        w.add_env(ID_A)
        w.kvs_gone = True
        w.artifacts_gone = True
        w.repo_gone_on_delete = True  # listed, then gone before the batch delete
        reaper, _ = make(w)
        self.assertEqual(reaper.run({"id": ID_A})["deleted"], [ID_A])
        self.assertEqual(w.item(ID_A)["status"], "deleted")
        self.assertEqual(len(w.ops("ecr", "batch_delete_image")), 1)
        self.assertEqual(w.ops("s3", "delete_objects")[-1]["Bucket"], f"cherry-preview-env-{ID_A}-web")
        self.assertNotIn(ID_A, w.access)

    def test_an_older_run_cannot_replace_a_newer_runs_deleted(self):
        w = World()
        w.add_env(ID_A)
        older, _ = make(w)
        newer, _ = make(w)

        def newer_run_finishes_first():
            self.assertEqual(newer.delete(ID_A), "deleted")
            raise FakeClientError("ThrottlingException", "slow down")  # the older run then fails here

        w.hooks[("ecr", "list_images")] = newer_run_finishes_first
        self.assertEqual(older.delete(ID_A), "superseded")
        self.assertEqual(w.item(ID_A)["status"], "deleted", "the older failure does not replace deleted")
        self.assertNotIn("reason", w.item(ID_A))
        self.assertIn({"event": "status-superseded", "id": ID_A, "status": "delete-failed"},
                      [json.loads(line) for line in w.logs])

    def test_an_older_run_cannot_write_deleted_over_a_newer_runs_deleting(self):
        w = World()
        w.add_env(ID_A)
        older, _ = make(w)
        newer, _ = make(w)
        # The newer run claims the item just before the older one records its outcome.
        w.hooks[("scheduler", "delete_schedule")] = lambda: newer.claim(ID_A, w.sandboxes[ID_A], "newer-run")
        self.assertEqual(older.delete(ID_A), "superseded")
        self.assertEqual(w.item(ID_A)["status"], "deleting")
        self.assertEqual(w.item(ID_A)["deleteRun"], "newer-run")

    def test_an_older_run_paused_while_revoking_stops_once_a_newer_run_has_deleted(self):
        w = World()
        w.add_env(ID_A)
        older, _ = make(w)
        newer, _ = make(w)

        def newer_run_finishes_while_older_is_paused():
            self.assertEqual(newer.delete(ID_A), "deleted")
            w.hooks[("ecr", "list_images")] = lambda: (_ for _ in ()).throw(
                FakeClientError("ThrottlingException", "slow down"))

        w.hooks[("kvs", "delete_key")] = newer_run_finishes_while_older_is_paused
        self.assertEqual(older.delete(ID_A), "superseded")
        item = w.item(ID_A)
        self.assertEqual(item["status"], "deleted", "the older run neither writes deleting nor delete-failed")
        self.assertNotIn("reason", item)
        self.assertEqual(len([kw for kw in w.ops("dynamodb", "update_item") if kw["values"].get(":status")]), 3,
                         "only the newer run's deleting and deleted, plus the older run's refused deleting")
        self.assertEqual(len(w.ops("ecr", "list_images")), 1, "the older run stopped before the ECR step")
        self.assertIn({"event": "delete-superseded", "id": ID_A, "step": "deleting"},
                      [json.loads(line) for line in w.logs])

    def test_an_older_request_that_loses_its_claim_to_a_finished_delete_stops_and_writes_nothing(self):
        w = World()
        w.add_env(ID_A)
        older, _ = make(w)
        newer, _ = make(w)

        def newer_request_deletes_first():
            self.assertEqual(newer.run({"id": ID_A})["deleted"], [ID_A])
            w.hooks[("ecr", "list_images")] = lambda: (_ for _ in ()).throw(
                FakeClientError("ThrottlingException", "slow down"))  # fails if the older request goes on

        # The older request has read the row; its claim reaches the table only after the newer request is done.
        w.hooks[("dynamodb", "update_item")] = newer_request_deletes_first
        result = older.run({"id": ID_A})
        self.assertEqual(result, {"deleted": [], "failed": [], "skipped": [ID_A]})
        item = w.item(ID_A)
        self.assertEqual(item["status"], "deleted", "the row stays deleted")
        self.assertNotIn("reason", item)
        self.assertNotIn("failedAt", item)
        writes = w.ops("dynamodb", "update_item")
        self.assertEqual(len(writes), 4, "the older claim (refused) and the newer claim, deleting and deleted")
        self.assertEqual(len(w.ops("kvs", "delete_key")), 1, "only the newer request revoked access")
        self.assertEqual(len(w.ops("ecr", "list_images")), 1, "only the newer request reached ECR")
        self.assertIn({"event": "delete-superseded", "id": ID_A, "step": "claim"},
                      [json.loads(line) for line in w.logs])

    def test_a_request_retries_its_claim_when_the_item_changes_under_it(self):
        w = World()
        w.add_env(ID_A)
        w.hooks[("dynamodb", "get_item")] = lambda: w.put(ID_A, status="ready", expiresAt=NOW + 2 * HOUR)
        reaper, _ = make(w)
        self.assertEqual(reaper.run({"id": ID_A})["deleted"], [ID_A], "the app asked for it: a fresh read is used")
        self.assertEqual(w.item(ID_A)["status"], "deleted")

    def test_reserved_or_malformed_ids_are_refused(self):
        for bad in ("edge", "ops", "sweep", "Bad_Id", "", "a" * 70, None, 7, "a" * 25, "a" * 27, "a" * 25 + "1"):
            w = World()
            reaper, _ = make(w)
            with self.assertRaises(ValueError, msg=repr(bad)):
                reaper.run({"id": bad})
            self.assertEqual(w.calls, [], repr(bad))

    def test_an_event_without_id_or_sweep_is_refused(self):
        reaper, _ = make(World())
        for event in ({}, {"sweep": False}, {"sweep": "yes"}, None, "sweep"):
            with self.assertRaises(ValueError, msg=repr(event)):
                reaper.run(event)


    def test_a_hash_or_email_given_as_id_is_refused_and_never_logged(self):
        for bad in (HASH[:40], HASH[:26], HASH, EMAIL):
            w = World()
            reaper, _ = make(w)
            with self.assertRaises(ValueError) as caught:
                reaper.run({"id": bad})
            self.assertNotIn(bad, str(caught.exception))
            self.assertEqual(w.calls, [], bad)
            self.assertEqual(w.logs, [], bad)
        w = World()
        w.add_env(HASH[:40], expires=NOW - 60)  # a hash-shaped row and stack are not environments
        reaper, _ = make(w)
        self.assertEqual(reaper.run({"sweep": True}), {"deleted": [], "failed": [], "skipped": []})
        self.assertFalse(any(HASH[:40] in line for line in w.logs), w.logs)
        self.assertEqual(w.ops("cfn", "delete_stack"), [])


class ScheduledEventTests(unittest.TestCase):
    """CF-631 F3: the per-link schedule sends {"id", "expiresAt"}; a schedule that fires for an expiry the link has
    since moved past (EventBridge may still run the old configuration right after an update) deletes nothing."""

    def test_a_stale_schedule_is_skipped_and_writes_nothing(self):
        w = World()
        w.add_env(ID_A, expires=NOW + HOUR)
        reaper, _ = make(w)
        result = reaper.run({"id": ID_A, "expiresAt": int(NOW - 60)})
        self.assertEqual(result, {"deleted": [], "failed": [], "skipped": [ID_A]})
        self.assertEqual(w.item(ID_A)["status"], "ready")
        self.assertNotIn("deleteRun", w.item(ID_A))
        self.assertIn(ID_A, w.kvs)
        self.assertEqual(w.ops("cfn", "delete_stack"), [])

    def test_a_schedule_for_the_current_expiry_deletes(self):
        w = World()
        w.add_env(ID_A, expires=NOW - 5)
        reaper, _ = make(w)
        self.assertEqual(reaper.run({"id": ID_A, "expiresAt": int(NOW - 5)})["deleted"], [ID_A])
        self.assertEqual(w.item(ID_A)["status"], "deleted")

    def test_a_manual_delete_without_expiresAt_still_deletes_a_live_link(self):
        w = World()
        w.add_env(ID_A, expires=NOW + 5 * HOUR)
        reaper, _ = make(w)
        self.assertEqual(reaper.run({"id": ID_A})["deleted"], [ID_A])

    def test_a_schedule_loses_to_a_live_extend_lease_and_deletes_nothing(self):
        # CF-631 F3: extend takes its lease first; the old schedule's claim is refused while it is live.
        w = World()
        w.add_env(ID_A, expires=NOW - 5, extendTo=NOW + HOUR, extendRequest="req-1", extendLeaseUntil=NOW + 600)
        reaper, _ = make(w)
        result = reaper.run({"id": ID_A, "expiresAt": int(NOW - 5)})
        self.assertEqual(result["deleted"], [])
        self.assertEqual(w.item(ID_A)["status"], "ready")
        self.assertNotIn("deleteRun", w.item(ID_A))
        self.assertIn(ID_A, w.kvs)
        self.assertEqual(w.ops("cfn", "delete_stack"), [])

    def test_a_lapsed_extend_lease_does_not_keep_an_expired_link(self):
        w = World()
        w.add_env(ID_A, expires=NOW - 5, extendTo=NOW + HOUR, extendRequest="req-1", extendLeaseUntil=NOW - 1)
        reaper, _ = make(w)
        self.assertEqual(reaper.run({"id": ID_A, "expiresAt": int(NOW - 5)})["deleted"], [ID_A])

    def test_the_sweep_also_waits_for_a_live_extend_lease(self):
        w = World()
        w.add_env(ID_A, expires=NOW - 5, extendTo=NOW + HOUR, extendRequest="req-1", extendLeaseUntil=NOW + 600)
        reaper, _ = make(w)
        self.assertNotIn(ID_A, reaper.run({"sweep": True})["deleted"])
        self.assertEqual(w.item(ID_A)["status"], "ready")
        self.assertIn(ID_A, w.kvs)

    def test_a_delete_asked_for_by_hand_does_not_wait_for_the_lease(self):
        w = World()
        w.add_env(ID_A, expires=NOW + HOUR, extendTo=NOW + 2 * HOUR, extendRequest="req-1", extendLeaseUntil=NOW + 600)
        reaper, _ = make(w)
        self.assertEqual(reaper.run({"id": ID_A})["deleted"], [ID_A])

    def test_a_late_72h_write_after_96h_deletes_nothing_early(self):
        # CF-631: an extend to 72 h stalled, another committed 96 h, then the stalled run's tag and schedule landed with
        # 72 h. Scheduler and CloudFormation have no conditional write, so that late write must be harmless.
        t72, t96 = NOW - HOUR, NOW + 23 * HOUR
        w = World()
        w.add_env(ID_A, expires=t72)  # stack tag and access as the late write left them
        w.put(ID_A, status="ready", expiresAt=t96)
        reaper, _ = make(w)
        self.assertEqual(reaper.run({"id": ID_A, "expiresAt": int(t72)})["deleted"], [])
        self.assertNotIn(ID_A, reaper.run({"sweep": True})["deleted"])
        self.assertEqual(w.item(ID_A)["status"], "ready")
        self.assertIn(ID_A, w.kvs)
        self.assertEqual(w.ops("cfn", "delete_stack"), [])
        # At 96 h the sweep deletes it.
        later, _ = make(w, now=t96 + 60)
        self.assertEqual(later.run({"sweep": True})["deleted"], [ID_A])

    def test_an_unreadable_expiresAt_is_refused(self):
        w = World()
        w.add_env(ID_A)
        reaper, _ = make(w)
        for bad in ("soon", True, None, -1):
            with self.assertRaises(ValueError):
                reaper.run({"id": ID_A, "expiresAt": bad})
        self.assertEqual(w.item(ID_A)["status"], "ready")


class RetryTests(unittest.TestCase):
    def failed_env(self, w, failed_ago, attempts=1, result="DELETE_COMPLETE"):
        w.add_env(ID_A, expires=NOW - 30 * HOUR, delete_result=result)
        w.put(ID_A, status="delete-failed", expiresAt=NOW - 30 * HOUR, failedAt=NOW - failed_ago,
              deleteAttempts=attempts, reason="The bucket you tried to delete is not empty")
        w.stacks[f"cherry-preview-{ID_A}"]["StackStatus"] = "DELETE_FAILED"

    def test_a_failure_under_24h_is_retried_by_the_sweep_and_success_writes_deleted(self):
        w = World()
        self.failed_env(w, failed_ago=23 * HOUR)
        reaper, _ = make(w)
        result = reaper.run({"sweep": True})
        self.assertEqual(result["deleted"], [ID_A])
        item = w.item(ID_A)
        self.assertEqual(item["status"], "deleted")
        self.assertNotIn("reason", item)
        self.assertEqual(w.stacks[f"cherry-preview-{ID_A}"]["StackStatus"], "DELETE_COMPLETE")

    def test_a_retry_that_fails_again_keeps_the_first_failure_time_and_counts_the_attempt(self):
        w = World()
        self.failed_env(w, failed_ago=2 * HOUR, attempts=2, result="DELETE_FAILED")
        reaper, _ = make(w)
        result = reaper.run({"sweep": True})
        self.assertEqual(result["failed"], [ID_A])
        item = w.item(ID_A)
        self.assertEqual(item["status"], "delete-failed")
        self.assertEqual(item["failedAt"], NOW - 2 * HOUR)
        self.assertEqual(item["deleteAttempts"], 3)

    def test_a_failure_24h_old_is_not_retried_and_stays_visible(self):
        w = World()
        self.failed_env(w, failed_ago=24 * HOUR)
        reaper, _ = make(w)
        result = reaper.run({"sweep": True})
        self.assertEqual(result, {"deleted": [], "failed": [], "skipped": [ID_A]})
        self.assertEqual(w.ops("cfn", "delete_stack"), [], "the stack of a skipped id is left alone")
        self.assertEqual([kw for s, o, kw in w.calls if o == "update_item"], [], "nothing is written")
        item = w.item(ID_A)
        self.assertEqual(item["status"], "delete-failed")
        self.assertEqual(item["deleteAttempts"], 1)
        skipped = [line for line in w.logs if ID_A in line]
        self.assertEqual(len(skipped), 1, w.logs)
        self.assertEqual(json.loads(skipped[0]),
                         {"event": "delete-failed-skipped", "id": ID_A,
                          "reason": "The bucket you tried to delete is not empty"})


class SweepTests(unittest.TestCase):
    def test_the_sweep_takes_the_expired_and_the_orphan_and_leaves_the_rest(self):
        w = World()
        w.add_env(ID_A, expires=NOW - 60)  # expired
        w.add_env(ID_B, expires=NOW + HOUR)  # live
        w.add_env(ID_C, item=False)  # stack with no item: orphan
        w.add_env(ID_D, expires=NOW + HOUR, tag=False)  # live, stack without the expiry tag
        w.add_env(ID_E, expires=NOW - 1)
        w.put(ID_E, status="ready")  # item without a readable expiry: the stack's expired tag decides
        w.add_env(ID_F, expires=NOW - 1)
        w.put(ID_F, status="ready", expiresAt=NOW + HOUR)  # item says later, the stack's tag is past: the item decides (CF-631)
        w.add_env(ID_G, expires=NOW + HOUR)
        w.put(ID_G, status="ready", expiresAt=NOW - 1)  # item past, tag says later: the item suffices
        w.put("counter#rulePriority", last=7)
        w.stacks["cherry-preview-edge"] = {"StackId": "arn:edge", "StackStatus": "UPDATE_COMPLETE", "Tags": [],
                                           "delete_result": "DELETE_COMPLETE", "resources": [], "events": []}
        w.stacks["cherry-preview-ops"] = dict(w.stacks["cherry-preview-edge"], StackId="arn:ops")
        w.stacks["other-app"] = dict(w.stacks["cherry-preview-edge"], StackId="arn:other")
        reaper, _ = make(w)
        result = reaper.run({"sweep": True})
        self.assertEqual(sorted(result["deleted"]), sorted([ID_A, ID_C, ID_E, ID_G]))
        self.assertEqual(result["failed"], [])
        deleted_stacks = sorted(kw["StackName"] for kw in w.ops("cfn", "delete_stack"))
        self.assertEqual(deleted_stacks, sorted(f"cherry-preview-{i}" for i in (ID_A, ID_C, ID_E, ID_G)))
        for live in (ID_B, ID_D, ID_F):
            self.assertIn(live, w.kvs)
            self.assertEqual(w.item(live)["status"], "ready")
        self.assertEqual(w.item("counter#rulePriority"), {"id": "counter#rulePriority", "last": 7.0})
        self.assertEqual(w.item(ID_C)["status"], "deleted", "the orphan's deletion is recorded")

    def test_the_sweep_skips_what_is_deleted_and_expiry_in_iso_form_is_read(self):
        w = World()
        w.put(ID_A, status="deleted", expiresAt=NOW - HOUR, deletedAt=NOW - HOUR)
        w.put(ID_B, status="ready", expiresAt="2027-01-15T08:00:00Z")  # NOW is 2027-01-15T08:00:00Z
        w.put(ID_C, status="ready", expiresAt="2027-01-15T09:00:00Z")
        reaper, _ = make(w)
        result = reaper.run({"sweep": True})
        self.assertEqual(result["deleted"], [ID_B])
        self.assertEqual(w.item(ID_A)["deletedAt"], NOW - HOUR)
        self.assertEqual(w.item(ID_C)["status"], "ready")

    def test_one_failing_id_does_not_stop_the_sweep(self):
        w = World()
        w.add_env(ID_A, expires=NOW - 60, delete_result="DELETE_FAILED")
        w.add_env(ID_B, expires=NOW - 60)
        reaper, _ = make(w)
        result = reaper.run({"sweep": True})
        self.assertEqual(result["failed"], [ID_A])
        self.assertEqual(result["deleted"], [ID_B])

    def test_a_failed_status_write_is_logged_and_the_sweep_goes_on(self):
        w = World()
        w.add_env(ID_A, expires=NOW - 60)
        w.add_env(ID_B, expires=NOW - 60)
        w.update_errors[(ID_A, "deleted")] = "InternalServerError"
        reaper, _ = make(w)
        result = reaper.run({"sweep": True})
        self.assertEqual(result["failed"], [ID_A])
        self.assertEqual(result["deleted"], [ID_B])
        self.assertEqual(w.item(ID_B)["status"], "deleted")
        item = w.item(ID_A)
        self.assertEqual(item["status"], "delete-failed", "visible, and retried by the next sweep")
        self.assertIn("could not be recorded", item["reason"])
        events = [json.loads(line) for line in w.logs]
        self.assertTrue(any(e["event"] == "status-write-failed" and e["id"] == ID_A and e["status"] == "deleted"
                            for e in events), events)

    def test_a_status_write_that_fails_twice_still_does_not_stop_the_sweep(self):
        w = World()
        w.add_env(ID_A, expires=NOW - 60)
        w.add_env(ID_B, expires=NOW - 60)
        w.update_errors[(ID_A, "deleting")] = "InternalServerError"
        w.update_errors[(ID_A, "delete-failed")] = "InternalServerError"
        reaper, _ = make(w)
        result = reaper.run({"sweep": True})
        self.assertEqual(result, {"deleted": [ID_B], "failed": [ID_A], "skipped": []})

    def test_a_target_whose_fresh_read_fails_is_logged_and_the_sweep_goes_on(self):
        w = World()
        w.add_env(ID_A, expires=NOW - 60)
        w.add_env(ID_B, expires=NOW - 60)
        w.get_errors.add(ID_A)
        reaper, _ = make(w)
        result = reaper.run({"sweep": True})
        self.assertEqual(result, {"deleted": [ID_B], "failed": [ID_A], "skipped": []})
        self.assertIn(ID_A, w.kvs, "nothing of A was touched")
        self.assertIn("sweep-target-failed", [json.loads(line)["event"] for line in w.logs])

    def test_a_link_created_while_the_sweep_runs_is_not_taken_as_an_orphan(self):
        w = World()
        w.add_env(ID_A, item=False)  # the stack is listed with no row: the row is written after the scan
        w.hooks[("cfn", "list_stacks")] = lambda: w.put(ID_A, status="ready", expiresAt=NOW + HOUR)
        reaper, _ = make(w)
        result = reaper.run({"sweep": True})
        self.assertEqual(result, {"deleted": [], "failed": [], "skipped": []})
        self.assertIn(ID_A, w.kvs, "its access stays")
        self.assertIn(ID_A, w.access)
        self.assertEqual(w.ops("cfn", "delete_stack"), [])
        self.assertEqual(w.stacks[f"cherry-preview-{ID_A}"]["StackStatus"], "CREATE_COMPLETE")
        self.assertEqual(w.item(ID_A)["status"], "ready")

    def test_a_link_created_right_after_the_sweeps_fresh_read_keeps_its_access(self):
        w = World()
        w.add_env(ID_A, item=False)
        # The row appears after the sweep's fresh read, just as the claim reaches the table.
        w.hooks[("dynamodb", "update_item")] = lambda: w.put(ID_A, status="ready", expiresAt=NOW + HOUR)
        reaper, _ = make(w)
        result = reaper.run({"sweep": True})
        self.assertEqual(result, {"deleted": [], "failed": [], "skipped": [ID_A]})
        self.assertIn(ID_A, w.kvs, "the claim on the stale read fails before any access is revoked")
        self.assertIn(ID_A, w.access)
        self.assertEqual(w.ops("kvs", "delete_key"), [])
        self.assertEqual(w.ops("cfn", "delete_stack"), [])
        self.assertEqual(w.stacks[f"cherry-preview-{ID_A}"]["StackStatus"], "CREATE_COMPLETE")
        self.assertEqual(w.item(ID_A)["status"], "ready")

    def test_a_link_extended_right_after_the_sweeps_fresh_read_keeps_its_access(self):
        w = World()
        w.add_env(ID_A, expires=NOW - 60, tag=False)
        w.hooks[("dynamodb", "update_item")] = lambda: w.put(ID_A, status="ready", expiresAt=NOW + HOUR)
        reaper, _ = make(w)
        self.assertEqual(reaper.run({"sweep": True}), {"deleted": [], "failed": [], "skipped": [ID_A]})
        self.assertIn(ID_A, w.kvs)
        self.assertIn(ID_A, w.access)
        self.assertEqual(w.ops("kvs", "delete_key"), [])
        self.assertEqual(w.ops("cfn", "delete_stack"), [])
        self.assertEqual(w.stacks[f"cherry-preview-{ID_A}"]["StackStatus"], "CREATE_COMPLETE")
        self.assertEqual(w.item(ID_A)["status"], "ready")

    def test_an_orphan_claimed_by_a_run_that_died_is_still_an_orphan(self):
        w = World()
        w.add_env(ID_A, item=False)
        w.sandboxes[ID_A] = {"id": {"S": ID_A}, "deleteRun": {"S": "dead-run"}, "claimedAt": {"N": str(NOW - HOUR)}}
        reaper, _ = make(w)
        self.assertEqual(reaper.run({"sweep": True})["deleted"], [ID_A])

    def test_a_link_extended_while_the_sweep_runs_is_left_alone(self):
        w = World()
        w.add_env(ID_A, expires=NOW - 60, tag=False)  # expired at the scan
        w.hooks[("cfn", "list_stacks")] = lambda: w.put(ID_A, status="ready", expiresAt=NOW + HOUR)
        reaper, _ = make(w)
        self.assertEqual(reaper.run({"sweep": True}), {"deleted": [], "failed": [], "skipped": []})
        self.assertIn(ID_A, w.kvs)
        self.assertIn(ID_A, w.access)
        self.assertEqual(w.ops("cfn", "delete_stack"), [])
        self.assertEqual(w.stacks[f"cherry-preview-{ID_A}"]["StackStatus"], "CREATE_COMPLETE")
        self.assertEqual(w.item(ID_A)["status"], "ready")

    def test_a_deleting_item_left_by_a_crashed_run_is_picked_up(self):
        w = World()
        w.add_env(ID_A, expires=NOW + HOUR, status="deleting", deletingAt=NOW - HOUR)
        w.add_env(ID_B, expires=NOW + HOUR, status="deleting", deletingAt=NOW - 60)
        reaper, _ = make(w)
        result = reaper.run({"sweep": True})
        self.assertEqual(result["deleted"], [ID_A], "a run in flight for B is left alone")


class LogTests(unittest.TestCase):
    def test_no_log_line_holds_an_email_or_a_hash(self):
        w = World()
        w.add_env(ID_A, expires=NOW - 60, delete_result="DELETE_FAILED", emails=[EMAIL], emailHashes=[HASH])
        w.add_env(ID_B, expires=NOW - 60, emails=[EMAIL])
        w.bucket_errors[f"cherry-preview-env-{ID_B}-web"] = f"denied for {EMAIL} key {HASH}"
        w.add_env(ID_C, item=False)
        w.put(ID_D, status="delete-failed", expiresAt=NOW - 50 * HOUR, failedAt=NOW - 30 * HOUR,
              deleteAttempts=4, reason=f"old failure mentioning {EMAIL} and {HASH}")
        reaper, _ = make(w)
        reaper.run({"sweep": True})
        reaper.run({"id": ID_A})
        self.assertTrue(w.logs)
        for line in w.logs:
            json.loads(line)
            self.assertIsNone(EMAIL_RE.search(line), line)
            self.assertIsNone(HASH_RE.search(line), line)
        for env_id in (ID_A, ID_B):
            reason = w.item(env_id)["reason"]
            self.assertIsNone(EMAIL_RE.search(reason), reason)
            self.assertIsNone(HASH_RE.search(reason), reason)


class BuildFencedRequestTests(unittest.TestCase):
    """CF-629: a failed build's {"id", "buildRun"} deletes only while the item still names that build."""

    def assert_untouched(self, w, result):
        self.assertEqual(result, {"deleted": [], "failed": [], "skipped": [ID_A]})
        self.assertIn(ID_A, w.kvs)
        self.assertIn(ID_A, w.access)
        self.assertEqual(w.stacks[f"cherry-preview-{ID_A}"]["StackStatus"], "CREATE_COMPLETE")
        self.assertEqual(w.ops("kvs", "delete_key"), [])
        self.assertEqual(w.ops("dynamodb", "delete_item"), [])
        self.assertEqual(w.ops("cloudformation", "delete_stack"), [])
        item = w.item(ID_A)
        self.assertNotIn("deleteRun", item)
        self.assertEqual(item["status"], "ready")
        self.assertIn({"event": "delete-skipped", "id": ID_A, "reason": "the item names another build"},
                      [json.loads(line) for line in w.logs])

    def test_a_newer_build_that_claimed_before_the_request_keeps_its_link(self):
        w = World()
        w.add_env(ID_A, status="ready", buildRun="newer-build")
        reaper, _ = make(w)
        self.assert_untouched(w, reaper.run({"id": ID_A, "buildRun": "older-build"}))
        self.assertEqual(w.ops("dynamodb", "update_item"), [])

    def test_a_newer_build_that_claims_between_the_read_and_the_claim_keeps_its_link(self):
        w = World()
        w.add_env(ID_A, status="failed", buildRun="older-build")

        def newer_build_claims():
            w.sandboxes[ID_A]["buildRun"] = {"S": "newer-build"}
            w.sandboxes[ID_A]["status"] = {"S": "ready"}

        w.hooks[("dynamodb", "update_item")] = newer_build_claims  # just before the reaper's claim lands
        reaper, _ = make(w)
        self.assert_untouched(w, reaper.run({"id": ID_A, "buildRun": "older-build"}))
        self.assertEqual(len(w.ops("dynamodb", "update_item")), 1, "only the refused claim")

    def test_the_same_build_still_deletes(self):
        w = World()
        w.add_env(ID_A, status="failed", buildRun="older-build")
        reaper, _ = make(w)
        self.assertEqual(reaper.run({"id": ID_A, "buildRun": "older-build"})["deleted"], [ID_A])
        self.assertEqual(w.item(ID_A)["status"], "deleted")
        self.assertNotIn(ID_A, w.kvs)
        self.assertEqual(w.stacks[f"cherry-preview-{ID_A}"]["StackStatus"], "DELETE_COMPLETE")

    def test_the_same_build_claim_retries_and_still_checks_the_build(self):
        w = World()
        w.add_env(ID_A, status="failed", buildRun="older-build")
        # Something else changes the item (not the build) before the claim: the retry rereads and still deletes.
        w.hooks[("dynamodb", "update_item")] = lambda: w.sandboxes[ID_A].update({"expiresAt": {"N": str(NOW + 2 * HOUR)}})
        reaper, _ = make(w)
        self.assertEqual(reaper.run({"id": ID_A, "buildRun": "older-build"})["deleted"], [ID_A])

    def test_a_newer_build_that_tries_to_claim_after_the_reaper_claimed_is_refused(self):
        w = World()
        w.add_env(ID_A, status="failed", buildRun="older-build")
        refused = []

        def newer_build_claims():
            # A newer build reads the item after the reaper's claim and claims as the builder does: only while the
            # status is not deleting/deleted/delete-failed and the deleteRun it saw is still there.
            seen = dict(w.sandboxes[ID_A])
            condition = "(attribute_not_exists(#status) OR (#status <> :g0 AND #status <> :g1 AND #status <> :g2))"
            values = {":run": {"S": "newer-build"}, ":g0": {"S": "deleting"}, ":g1": {"S": "deleted"},
                      ":g2": {"S": "delete-failed"}}
            if "deleteRun" in seen:
                values[":del"] = seen["deleteRun"]
                condition += " AND #del = :del"
            else:
                condition += " AND attribute_not_exists(#del)"
            try:
                FakeDynamo(w).update_item(
                    TableName="cherry-preview-sandboxes", Key={"id": {"S": ID_A}},
                    UpdateExpression="SET buildRun = :run",
                    ExpressionAttributeNames={"#status": "status", "#del": "deleteRun"},
                    ExpressionAttributeValues=values, ConditionExpression=condition)
            except FakeClientError:
                refused.append(True)

        w.hooks[("kvs", "describe_key_value_store")] = newer_build_claims  # after the claim, before access goes
        reaper, _ = make(w)
        self.assertEqual(reaper.run({"id": ID_A, "buildRun": "older-build"})["deleted"], [ID_A])
        self.assertEqual(refused, [True], "the newer build's claim must be refused once the reaper has claimed")
        item = w.item(ID_A)
        self.assertEqual(item["buildRun"], "older-build")
        self.assertEqual(item["status"], "deleted")
        claim = w.ops("dynamodb", "update_item")[0]
        self.assertEqual(claim["values"].get(":status"), "deleting", "claim and deleting are one write")
        self.assertIn("deletingAt", claim["expr"])

    def test_an_id_alone_claims_without_deleting_as_before(self):
        w = World()
        w.add_env(ID_A, status="failed", buildRun="older-build")
        reaper, _ = make(w)
        reaper.run({"id": ID_A})
        claim = w.ops("dynamodb", "update_item")[0]
        self.assertEqual(claim["expr"], "SET #run = :run, claimedAt = :now")

    def test_an_id_alone_still_deletes_whatever_build_the_item_names(self):
        w = World()
        w.add_env(ID_A, status="ready", buildRun="newer-build")
        reaper, _ = make(w)
        self.assertEqual(reaper.run({"id": ID_A})["deleted"], [ID_A])
        self.assertEqual(w.item(ID_A)["status"], "deleted")

    def test_a_missing_item_with_a_build_writes_and_deletes_nothing(self):
        w = World()
        w.add_env(ID_A, item=False)
        reaper, _ = make(w)
        result = reaper.run({"id": ID_A, "buildRun": "older-build"})
        self.assertEqual(result, {"deleted": [], "failed": [], "skipped": [ID_A]})
        self.assertIsNone(w.item(ID_A))
        self.assertEqual(w.ops("dynamodb", "update_item"), [])
        self.assertIn(ID_A, w.kvs)
        self.assertIn({"event": "delete-skipped", "id": ID_A, "reason": "no item"},
                      [json.loads(line) for line in w.logs])

    def test_a_build_token_that_is_not_text_is_refused(self):
        w = World()
        w.add_env(ID_A)
        reaper, _ = make(w)
        for bad in (None, 7, "", "has spaces", "x" * 65):
            with self.assertRaises(ValueError):
                reaper.run({"id": ID_A, "buildRun": bad})
        self.assertEqual(w.calls, [])


if __name__ == "__main__":
    unittest.main()
