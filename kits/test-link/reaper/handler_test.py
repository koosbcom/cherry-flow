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

    def call(self, service, op, **kw):
        self.calls.append((service, op, kw))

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
                    ExpressionAttributeValues=None):
        env_id = Key["id"]["S"]
        names = ExpressionAttributeNames or {}
        values = ExpressionAttributeValues or {}
        self.w.call("dynamodb", "update_item", TableName=TableName, id=env_id, expr=UpdateExpression,
                    values={k: plain(v) for k, v in values.items()})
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
        reaper, _ = make(w)
        broken = reaper.dynamodb.update_item

        def update(**kw):
            if kw["ExpressionAttributeValues"].get(":status", {}).get("S") == "delete-failed":
                raise FakeClientError("ProvisionedThroughputExceededException", "slow down")
            return broken(**kw)

        reaper.dynamodb.update_item = update
        with self.assertRaises(Exception):
            reaper.run({"id": ID_A})
        self.assertTrue(any("WebBucket" in line for line in w.logs), w.logs)

    def test_reserved_or_malformed_ids_are_refused(self):
        for bad in ("edge", "ops", "sweep", "Bad_Id", "", "a" * 70, None, 7):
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
        w.put(ID_F, status="ready", expiresAt=NOW + HOUR)  # extended: the item's expiry wins over a stale tag
        w.put("counter#rulePriority", last=7)
        w.stacks["cherry-preview-edge"] = {"StackId": "arn:edge", "StackStatus": "UPDATE_COMPLETE", "Tags": [],
                                           "delete_result": "DELETE_COMPLETE", "resources": [], "events": []}
        w.stacks["cherry-preview-ops"] = dict(w.stacks["cherry-preview-edge"], StackId="arn:ops")
        w.stacks["other-app"] = dict(w.stacks["cherry-preview-edge"], StackId="arn:other")
        reaper, _ = make(w)
        result = reaper.run({"sweep": True})
        self.assertEqual(sorted(result["deleted"]), sorted([ID_A, ID_C, ID_E]))
        self.assertEqual(result["failed"], [])
        deleted_stacks = sorted(kw["StackName"] for kw in w.ops("cfn", "delete_stack"))
        self.assertEqual(deleted_stacks, sorted(f"cherry-preview-{i}" for i in (ID_A, ID_C, ID_E)))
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


if __name__ == "__main__":
    unittest.main()
