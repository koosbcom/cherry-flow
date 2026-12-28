"""cherry-preview-reaper: deletes a test link's environment, by request or on its expiry, and sweeps what is left.

Input {"id": "<env id>"} (the app) runs the delete sequence at once. The per-link schedule cherry-preview-<id> sends
{"id": "<env id>", "expiresAt": <epoch seconds it was set for>}: when the item's expiresAt is later (the link was
extended, and EventBridge ran the schedule's old configuration), nothing is claimed or written (CF-631). A scheduled or
sweep claim is also refused while an extend holds a live lease on the item (extendTo with extendLeaseUntil not yet
past), and the app's extend refuses an item that carries a claim, so an extend and an expiry delete never both go
ahead; a delete asked for by hand does not wait. Otherwise:
  0. claim the item for this run: a write of the run's token that only succeeds while the item is exactly as this
     run last read it (no item, or the same status, expiresAt and token), so nothing is revoked on a stale read;
  1. remove the access entry from the KeyValueStore and the access table, so the link answers 404 at once;
  2. write status=deleting in cherry-preview-sandboxes;
  3. empty every bucket tagged with the id, or in its stack (all versions and delete markers), and its artifacts;
  4. delete the stack cherry-preview-<id> with the deploy role and wait for it;
  5. delete the id's images in ECR and the schedule cherry-preview-<id>;
  6. write status=deleted, or status=delete-failed with reason, failedAt (first failure) and deleteAttempts.
Every step passes when its resource is already gone, so the sequence can run again from the top.

Input {"id": "<env id>", "buildRun": "<token>"} (a failed build, CF-629) runs the same sequence only while the item
still names that build: buildRun is checked on every read and is part of the claim's condition, so a newer build
that claimed first keeps its link, also when the claim is retried. Its claim also writes status=deleting (step 2)
in the same conditional write, before access is removed, so a newer build's claim is refused from then on. When
buildRun differs or there is no item, the request is skipped and logged, and nothing is written or deleted.

Input {"sweep": true} (every 15 min) runs that sequence for: items whose expiresAt is past; items left in deleting
by a run that died; cherry-preview-* stacks with no item, or whose cherry-preview-expires tag is past while their item
has no readable expiresAt (a readable one decides alone); and
delete-failed items whose first failure is under 24 h old. Older failures are skipped, stay delete-failed and get
one log line with the id and reason. Each target is checked again against a fresh read of its item, and the claim
is conditioned on that read, so a link created or extended at any point before the claim is left alone. One target's
failure, even a failed status write, is logged and the sweep moves on to the next.

deleting, deleted and delete-failed are each written only while this run's token is still on the item. A newer run
that claims the item replaces the token, so an older run that resumes later stops at its next status write and can
never replace the newer run's outcome; it is reported as skipped.

Log lines are JSON with ids, statuses and reasons only; reasons are scrubbed of e-mails and hashes before they are
logged or stored. AWS clients, the clock and sleep are injected (see Reaper); handler() builds the real ones.
"""
import json
import os
import re
import time
import uuid
from datetime import datetime, timezone

STACK_PREFIX = "cherry-preview-"
ID_TAG = "cherry-preview-id"
EXPIRES_TAG = "cherry-preview-expires"
# Names under the prefix that are not environments: the shared stacks and the sweep schedule.
RESERVED_IDS = {"edge", "ops", "sweep"}
# The app's sandbox id: 26 lowercase base32 characters (Sources/CherryCore/TestLink.swift). Nothing else is an id,
# so a hash or an e-mail given as an id is refused before it can reach a log line.
ID_PATTERN = re.compile(r"^[a-z2-7]{26}$")
# A build's token on the item (the builder's buildRun).
BUILD_RUN_PATTERN = re.compile(r"^[A-Za-z0-9_-]{1,64}$")
RETRY_WINDOW = 24 * 3600
# A deleting item older than this was left by a run that died (Lambda stops at 15 min).
STUCK_DELETING = 20 * 60
POLL_SECONDS = 10
# Seconds kept back from the Lambda's remaining time to record the outcome.
MARGIN_SECONDS = 60
DEFAULT_BUDGET = 780
REASON_LIMIT = 500
LIVE_STACK_STATUSES = [
    "CREATE_IN_PROGRESS", "CREATE_FAILED", "CREATE_COMPLETE", "ROLLBACK_IN_PROGRESS", "ROLLBACK_FAILED",
    "ROLLBACK_COMPLETE", "DELETE_IN_PROGRESS", "DELETE_FAILED", "UPDATE_IN_PROGRESS",
    "UPDATE_COMPLETE_CLEANUP_IN_PROGRESS", "UPDATE_COMPLETE", "UPDATE_FAILED", "UPDATE_ROLLBACK_IN_PROGRESS",
    "UPDATE_ROLLBACK_FAILED", "UPDATE_ROLLBACK_COMPLETE_CLEANUP_IN_PROGRESS", "UPDATE_ROLLBACK_COMPLETE",
    "REVIEW_IN_PROGRESS", "IMPORT_IN_PROGRESS", "IMPORT_COMPLETE", "IMPORT_ROLLBACK_IN_PROGRESS",
    "IMPORT_ROLLBACK_FAILED", "IMPORT_ROLLBACK_COMPLETE",
]

_EMAIL = re.compile(r"[^\s@\"'<>()\[\],;:]+@[^\s@\"'<>()\[\],;:]+")
_HASH = re.compile(r"\b[0-9a-fA-F]{32,}\b|[A-Za-z0-9+/]{40,}={0,2}")


class DeleteError(Exception):
    """A step failed; the message is the reason recorded on the item."""


def scrub(text):
    """Removes e-mails and anything shaped like a hash, then caps the length."""
    text = _EMAIL.sub("[e-mail]", str(text))
    text = _HASH.sub("[hash]", text)
    return text[:REASON_LIMIT]


def error_code(exc):
    response = getattr(exc, "response", None)
    if isinstance(response, dict):
        return response.get("Error", {}).get("Code", "")
    return ""


def parse_time(value):
    """Epoch seconds (milliseconds when huge) or ISO 8601 text to epoch seconds; None when unreadable."""
    if isinstance(value, bool) or value is None:
        return None
    if isinstance(value, (int, float)):
        return float(value) / 1000 if value > 1e11 else float(value)
    if isinstance(value, str):
        text = value.strip()
        try:
            return parse_time(float(text))
        except ValueError:
            pass
        try:
            parsed = datetime.fromisoformat(text.replace("Z", "+00:00"))
        except ValueError:
            return None
        if parsed.tzinfo is None:
            parsed = parsed.replace(tzinfo=timezone.utc)
        return parsed.timestamp()
    return None


def _plain(attr):
    (kind, value), = attr.items()
    if kind == "N":
        return float(value)
    if kind in ("L",):
        return [_plain(v) for v in value]
    if kind == "M":
        return {k: _plain(v) for k, v in value.items()}
    if kind == "NULL":
        return None
    return value


def _typed(value):
    if isinstance(value, (int, float)) and not isinstance(value, bool):
        return {"N": repr(float(value)) if isinstance(value, float) else str(value)}
    return {"S": str(value)}


def _reason(exc):
    return scrub(exc if isinstance(exc, DeleteError) else f"{type(exc).__name__}: {exc}")


def valid_id(env_id):
    return isinstance(env_id, str) and bool(ID_PATTERN.match(env_id)) and env_id not in RESERVED_IDS


class Reaper:
    """clients: dynamodb, kvs (cloudfront-keyvaluestore), s3, tagging (resourcegroupstaggingapi), cloudformation,
    ecr and scheduler. env: the Lambda's environment variables. clock() returns epoch seconds; budget is the
    seconds one run may spend waiting on stack deletes."""

    def __init__(self, clients, env, clock=time.time, sleep=time.sleep, log=print, budget=DEFAULT_BUDGET):
        self.dynamodb = clients["dynamodb"]
        self.kvs = clients["kvs"]
        self.s3 = clients["s3"]
        self.tagging = clients["tagging"]
        self.cfn = clients["cloudformation"]
        self.ecr = clients["ecr"]
        self.scheduler = clients["scheduler"]
        self.env = env
        self.clock = clock
        self.sleep = sleep
        self._log = log
        self.deadline = clock() + budget

    def log(self, event, **fields):
        """One JSON line; reasons pass through scrub(), ids are checked ids."""
        if "reason" in fields:
            fields["reason"] = scrub(fields["reason"])
        self._log(json.dumps({"event": event, **fields}, sort_keys=False))

    def run(self, event):
        """Never puts the given id in an error or a log line unless it is a valid id."""
        if not isinstance(event, dict):
            raise ValueError("event must be {\"id\": ...} or {\"sweep\": true}")
        if "id" in event:
            if not valid_id(event["id"]):
                raise ValueError("id is not an environment id")
            build_run = event.get("buildRun")
            if "buildRun" in event and not (isinstance(build_run, str) and BUILD_RUN_PATTERN.match(build_run)):
                raise ValueError("buildRun is not a build token")
            scheduled_for = event.get("expiresAt")
            if "expiresAt" in event and (isinstance(scheduled_for, bool) or not isinstance(scheduled_for, int)
                                         or scheduled_for < 0):
                raise ValueError("expiresAt is not epoch seconds")
            result = {"deleted": [], "failed": [], "skipped": []}
            self._record(result, event["id"], self.delete(event["id"], build_run=build_run, scheduled_for=scheduled_for,
                                                             wait_for_extend=scheduled_for is not None))
            return result
        if event.get("sweep") is True:
            return self.sweep()
        raise ValueError("event must be {\"id\": ...} or {\"sweep\": true}")

    @staticmethod
    def _record(result, env_id, outcome):
        result[{"deleted": "deleted", "superseded": "skipped", "skipped": "skipped"}.get(outcome, "failed")] \
            .append(env_id)

    # The delete sequence

    def delete(self, env_id, observed=None, retries=2, build_run=None, scheduled_for=None, wait_for_extend=False):
        """Runs the whole sequence. observed is the raw item this decision was made on ({} for no item); without it
        the item is read here and a claim lost to a concurrent change is retried with a fresh read, as the app or
        the schedule asked for this delete, unless that read shows deleted: then nothing is claimed or written. Returns "deleted", "failed" or "superseded" (another run, or a change
        to the item, took over) or "skipped" (build_run given and the item, on any read, names another build or is
        missing). Never raises: a failed status write is logged, and an item left in deleting is picked up again by
        the sweep after STUCK_DELETING."""
        run = uuid.uuid4().hex[:12]
        for attempt in range(retries + 1):
            try:
                seen = self.read(env_id) if observed is None else observed
                if build_run is not None and _plain(seen.get("buildRun", {"NULL": True})) != build_run:
                    # A newer build owns the link (or there is none): its link stays, nothing is written.
                    self.log("delete-skipped", id=env_id,
                             reason="no item" if not seen else "the item names another build")
                    return "skipped"
                # A schedule set for an expiry the link has moved past: checked on every read, and the claim is
                # conditioned on that read's expiresAt, so an extend that lands later makes the claim fail and retry.
                current = parse_time(_plain(seen.get("expiresAt", {"NULL": True})))
                if scheduled_for is not None and current is not None and current > scheduled_for:
                    self.log("schedule-stale", id=env_id)
                    return "skipped"
                if attempt > 0 and _plain(seen.get("status", {"NULL": True})) == "deleted":
                    # Lost the claim to a run that has finished: its deleted stands, so claim and write nothing.
                    self.log("delete-superseded", id=env_id, step="claim")
                    return "superseded"
                self.claim(env_id, seen, run, build_run, wait_for_extend=wait_for_extend)
                break
            except Exception as exc:
                if error_code(exc) != "ConditionalCheckFailedException":
                    self.log("status-write-failed", id=env_id, status="claim", reason=_reason(exc))
                    return "failed"
                if observed is not None or attempt == retries:
                    self.log("delete-superseded", id=env_id, step="claim")
                    return "superseded"
        try:
            self.remove_access(env_id)
            self.mark_deleting(env_id, run)
            self.empty_buckets(env_id)
            self.delete_stack(env_id)
            self.delete_images(env_id)
            self.delete_schedule(env_id)
        except Exception as exc:  # every failure is recorded, then the sweep moves on
            if error_code(exc) == "ConditionalCheckFailedException":
                self.log("delete-superseded", id=env_id, step="deleting")
                return "superseded"
            reason = _reason(exc)
            self.log("delete-failed", id=env_id, reason=reason)
            return self._write_status(env_id, "delete-failed", lambda: self.mark_failed(env_id, reason, run)) \
                or "failed"
        written = self._write_status(env_id, "deleted", lambda: self.mark_deleted(env_id, run))
        if written == "superseded":
            return written
        if written == "failed":
            reason = "the environment is gone but deleted could not be recorded"
            self._write_status(env_id, "delete-failed", lambda: self.mark_failed(env_id, reason, run))
            return "failed"
        self.log("deleted", id=env_id)
        return "deleted"

    def _write_status(self, env_id, status, write):
        """None when written; "superseded" when another run owns the item (its outcome stands); "failed", logged,
        when the write itself failed."""
        try:
            write()
            return None
        except Exception as exc:
            if error_code(exc) == "ConditionalCheckFailedException":
                self.log("status-superseded", id=env_id, status=status)
                return "superseded"
            self.log("status-write-failed", id=env_id, status=status, reason=_reason(exc))
            return "failed"

    def remove_access(self, env_id):
        arn = self.env["ACCESS_KVS_ARN"]
        for attempt in range(5):
            try:
                etag = self.kvs.describe_key_value_store(KvsARN=arn)["ETag"]
            except Exception as exc:
                if error_code(exc) == "ResourceNotFoundException":
                    break  # the store is gone, and with it every entry
                raise
            try:
                self.kvs.delete_key(KvsARN=arn, Key=env_id, IfMatch=etag)
                break
            except Exception as exc:
                code = error_code(exc)
                if code == "ResourceNotFoundException":
                    break
                if code in ("ConflictException", "PreconditionFailed") and attempt < 4:
                    continue
                raise
        try:
            self.dynamodb.delete_item(TableName=self.env["ACCESS_TABLE"], Key={"id": {"S": env_id}})
        except Exception as exc:
            if error_code(exc) != "ResourceNotFoundException":  # the table is gone
                raise

    def empty_buckets(self, env_id):
        for bucket in sorted(self.buckets_of(env_id)):
            self.empty_bucket(bucket)
        self.delete_artifacts(env_id)

    def buckets_of(self, env_id):
        names = set()
        token = ""
        while True:
            page = self.tagging.get_resources(TagFilters=[{"Key": ID_TAG, "Values": [env_id]}],
                                              ResourceTypeFilters=["s3"], PaginationToken=token)
            for mapping in page.get("ResourceTagMappingList", []):
                arn = mapping["ResourceARN"]
                if arn.startswith("arn:") and ":s3:::" in arn:
                    names.add(arn.split(":::", 1)[1].split("/", 1)[0])
            token = page.get("PaginationToken") or ""
            if not token:
                break
        # The tagging index lags; the stack's own list catches a bucket it has not seen yet.
        try:
            resources = self.cfn.describe_stack_resources(StackName=STACK_PREFIX + env_id)["StackResources"]
        except Exception as exc:
            if not self._stack_missing(exc):
                raise
            resources = []
        for resource in resources:
            if resource.get("ResourceType") == "AWS::S3::Bucket" and resource.get("PhysicalResourceId"):
                names.add(resource["PhysicalResourceId"])
        return names

    def empty_bucket(self, bucket):
        key_marker = version_marker = None
        while True:
            kwargs = {"Bucket": bucket}
            if key_marker is not None:
                kwargs["KeyMarker"] = key_marker
                if version_marker:
                    kwargs["VersionIdMarker"] = version_marker
            try:
                page = self.s3.list_object_versions(**kwargs)
            except Exception as exc:
                if error_code(exc) == "NoSuchBucket":
                    return
                raise DeleteError(f"could not list bucket {bucket}: {error_code(exc) or exc}") from exc
            objects = [{"Key": v["Key"], "VersionId": v["VersionId"]}
                       for v in page.get("Versions", []) + page.get("DeleteMarkers", [])]
            self._delete_objects(bucket, objects)
            if not page.get("IsTruncated"):
                return
            key_marker = page.get("NextKeyMarker")
            version_marker = page.get("NextVersionIdMarker")

    def delete_artifacts(self, env_id):
        bucket = self.env["ARTIFACTS_BUCKET"]
        token = None
        while True:
            kwargs = {"Bucket": bucket, "Prefix": f"{env_id}/"}
            if token:
                kwargs["ContinuationToken"] = token
            try:
                page = self.s3.list_objects_v2(**kwargs)
            except Exception as exc:
                if error_code(exc) == "NoSuchBucket":
                    return
                raise
            self._delete_objects(bucket, [{"Key": o["Key"]} for o in page.get("Contents", [])])
            if not page.get("IsTruncated"):
                return
            token = page.get("NextContinuationToken")

    def _delete_objects(self, bucket, objects):
        for start in range(0, len(objects), 1000):
            try:
                response = self.s3.delete_objects(Bucket=bucket,
                                                  Delete={"Objects": objects[start:start + 1000], "Quiet": True})
            except Exception as exc:
                if error_code(exc) == "NoSuchBucket":
                    return
                raise DeleteError(f"could not empty bucket {bucket}: {error_code(exc) or exc}") from exc
            errors = [e for e in response.get("Errors", []) if e.get("Code") != "NoSuchKey"]
            if errors:
                first = errors[0]
                raise DeleteError(f"could not empty bucket {bucket}: {len(errors)} object(s) left, "
                                  f"{first.get('Code', '')} {first.get('Message', '')}".strip())

    @staticmethod
    def _stack_missing(exc):
        return error_code(exc) == "ValidationError" and "does not exist" in str(exc)

    def delete_stack(self, env_id):
        name = STACK_PREFIX + env_id
        try:
            stack = self.cfn.describe_stacks(StackName=name)["Stacks"][0]
        except Exception as exc:
            if self._stack_missing(exc):
                return
            raise
        if stack["StackStatus"] == "DELETE_COMPLETE":
            return
        stack_id = stack["StackId"]
        if stack["StackStatus"] != "DELETE_IN_PROGRESS":
            self.cfn.delete_stack(StackName=name, RoleARN=self.env["DEPLOY_ROLE_ARN"])
        while True:
            status = self.cfn.describe_stacks(StackName=stack_id)["Stacks"][0]["StackStatus"]
            if status == "DELETE_COMPLETE":
                return
            if status == "DELETE_FAILED":
                raise DeleteError(f"stack {name} DELETE_FAILED: {self._failure_reason(stack_id)}")
            if self.clock() + POLL_SECONDS > self.deadline:
                raise DeleteError(f"stack {name} still deleting ({status}) when this run ran out of time")
            self.sleep(POLL_SECONDS)

    def _failure_reason(self, stack_id):
        try:
            events = self.cfn.describe_stack_events(StackName=stack_id).get("StackEvents", [])
        except Exception:
            return "no stack events readable"
        failed = [e for e in events if e.get("ResourceStatus") == "DELETE_FAILED" and e.get("LogicalResourceId")]
        resources = [e for e in failed if e.get("ResourceStatusReason")]
        if not resources:
            return "no resource reason in the stack events"
        event = resources[0]
        return f"{event['LogicalResourceId']}: {event['ResourceStatusReason']}"

    def delete_images(self, env_id):
        repository = self.env["ECR_REPOSITORY"]
        ids = []
        token = None
        while True:
            kwargs = {"repositoryName": repository, "filter": {"tagStatus": "TAGGED"}}
            if token:
                kwargs["nextToken"] = token
            try:
                page = self.ecr.list_images(**kwargs)
            except Exception as exc:
                if error_code(exc) == "RepositoryNotFoundException":
                    return
                raise
            for image in page.get("imageIds", []):
                tag = image.get("imageTag") or ""
                if tag == env_id or tag.startswith(env_id + "-"):
                    ids.append({"imageTag": tag})
            token = page.get("nextToken")
            if not token:
                break
        for start in range(0, len(ids), 100):
            try:
                response = self.ecr.batch_delete_image(repositoryName=repository, imageIds=ids[start:start + 100])
            except Exception as exc:
                if error_code(exc) == "RepositoryNotFoundException":
                    return  # the repository went between the listing and the delete, with its images
                raise
            failures = [f for f in response.get("failures", []) if f.get("failureCode") != "ImageNotFound"]
            if failures:
                raise DeleteError(f"could not delete {len(failures)} image(s): {failures[0].get('failureCode', '')}")

    def delete_schedule(self, env_id):
        try:
            self.scheduler.delete_schedule(Name=STACK_PREFIX + env_id, GroupName=self.env["SCHEDULE_GROUP"])
        except Exception as exc:
            if error_code(exc) != "ResourceNotFoundException":
                raise

    # The sandboxes list

    def _update(self, env_id, expression, values, names=None, condition=None):
        kwargs = {"TableName": self.env["SANDBOXES_TABLE"], "Key": {"id": {"S": env_id}},
                  "UpdateExpression": expression,
                  "ExpressionAttributeValues": {k: _typed(v) for k, v in values.items()}}
        kwargs["ExpressionAttributeNames"] = {"#status": "status", "#run": "deleteRun", **(names or {})}
        if condition:
            kwargs["ConditionExpression"] = condition
        self.dynamodb.update_item(**kwargs)

    def claim(self, env_id, seen, run, build_run=None, wait_for_extend=False):
        """Puts this run's token on the item, only if the item is still as seen (raw attributes, {} for none) and,
        with build_run, still names that build. With build_run the same write sets status deleting (and
        deletingAt), before any access is removed, so from then on a newer build's claim is refused."""
        names = {"#id": "id", "#run": "deleteRun"}
        values = {":run": {"S": run}, ":now": _typed(self.clock())}
        expression = "SET #run = :run, claimedAt = :now"
        if not seen:
            condition = "attribute_not_exists(#id)"
        else:
            parts = []
            for n, field in enumerate(("status", "expiresAt", "deleteRun")):
                names[f"#c{n}"] = field
                if field in seen:
                    values[f":c{n}"] = seen[field]
                    parts.append(f"#c{n} = :c{n}")
                else:
                    parts.append(f"attribute_not_exists(#c{n})")
            condition = "attribute_exists(#id) AND " + " AND ".join(parts)
        if wait_for_extend:
            # An expiry delete loses to an extend that holds a live lease (CF-631); a lapsed lease does not keep it.
            names["#ext"] = "extendTo"
            names["#lease"] = "extendLeaseUntil"
            condition += " AND (attribute_not_exists(#ext) OR #lease < :now)"
        if build_run is not None:
            names["#build"] = "buildRun"
            values[":build"] = {"S": build_run}
            condition += " AND #build = :build"
            names["#status"] = "status"
            values[":status"] = {"S": "deleting"}
            expression += ", #status = :status, deletingAt = :now"
        self.dynamodb.update_item(TableName=self.env["SANDBOXES_TABLE"], Key={"id": {"S": env_id}},
                                  UpdateExpression=expression,
                                  ExpressionAttributeNames=names, ExpressionAttributeValues=values,
                                  ConditionExpression=condition)

    def mark_deleting(self, env_id, run):
        self._update(env_id, "SET #status = :status, deletingAt = :now",
                     {":status": "deleting", ":now": self.clock(), ":run": run}, condition="#run = :run")

    def mark_deleted(self, env_id, run):
        """Only while this run's token is on the item: a newer run's outcome is not replaced."""
        self._update(env_id, "SET #status = :status, deletedAt = :now REMOVE #reason",
                     {":status": "deleted", ":now": self.clock(), ":run": run}, {"#reason": "reason"},
                     condition="#run = :run")

    def mark_failed(self, env_id, reason, run):
        """Only while this run's token is on the item."""
        self._update(env_id, "SET #status = :status, #reason = :reason, failedAt = if_not_exists(failedAt, :now), "
                     "deleteAttempts = if_not_exists(deleteAttempts, :zero) + :one",
                     {":status": "delete-failed", ":reason": reason, ":now": self.clock(), ":zero": 0, ":one": 1,
                      ":run": run},
                     {"#reason": "reason"}, condition="#run = :run")

    def read(self, env_id):
        """The item's raw attributes as they are now (consistent read); {} when there is no item."""
        return self.dynamodb.get_item(TableName=self.env["SANDBOXES_TABLE"], Key={"id": {"S": env_id}},
                                      ConsistentRead=True).get("Item") or {}

    def items(self):
        found = {}
        start = None
        while True:
            kwargs = {"TableName": self.env["SANDBOXES_TABLE"], "ConsistentRead": True}
            if start:
                kwargs["ExclusiveStartKey"] = start
            page = self.dynamodb.scan(**kwargs)
            for raw in page.get("Items", []):
                item = {k: _plain(v) for k, v in raw.items()}
                if valid_id(item.get("id")):
                    found[item["id"]] = item
            start = page.get("LastEvaluatedKey")
            if not start:
                return found

    # The sweep

    def due(self, item, tags, now):
        """Why this environment is due for delete now, or None. item is None when the list has no entry; tags is
        None when there is no live stack."""
        if item is not None:
            status = item.get("status")
            if status == "delete-failed":
                failed_at = parse_time(item.get("failedAt"))
                return None if failed_at is not None and now - failed_at >= RETRY_WINDOW else "retry"
            if status == "deleting":
                started = parse_time(item.get("deletingAt"))
                return "stuck" if started is None or now - started >= STUCK_DELETING else None
            if status != "deleted":
                expires = parse_time(item.get("expiresAt"))
                if expires is not None and expires <= now:
                    return "expired"
                if expires is not None:
                    # A readable expiresAt decides alone: the stack tag has no conditional write, so a late write by an
                    # extend that lost its lease may leave it earlier than the item (CF-631). The tag only speaks for a
                    # stack with no item, or an item with no readable expiry.
                    return None
        if tags is None:
            return None
        if item is None or not {"status", "expiresAt"} & set(item):
            return "orphan"  # no item, or only what a claim by a run that died left
        if item.get("status") == "deleted":
            return "stack-left"  # deleted, yet its stack is back or never went
        tag_expires = parse_time(tags.get(EXPIRES_TAG))
        if tag_expires is not None and tag_expires <= now:
            return "tag-expired"
        return None

    def sweep(self):
        now = self.clock()
        items = self.items()
        stacks = dict(self.environment_stacks())
        result = {"deleted": [], "failed": [], "skipped": []}
        for env_id in sorted(set(items) | set(stacks)):
            item, tags = items.get(env_id), stacks.get(env_id)
            if item is not None and item.get("status") == "delete-failed" and self.due(item, None, now) is None:
                result["skipped"].append(env_id)
                self.log("delete-failed-skipped", id=env_id, reason=item.get("reason", ""))
                continue
            if self.due(item, tags, now) is None:
                continue
            try:
                # The scan is old by now: the link may have been created or extended since. The claim is made on
                # this read, so a change after it is caught too.
                seen = self.read(env_id)
                current = {k: _plain(v) for k, v in seen.items()} if seen else None
                if self.due(current, tags, self.clock()) is None:
                    self.log("sweep-kept", id=env_id)
                    continue
                outcome = self.delete(env_id, observed=seen, wait_for_extend=True)
            except Exception as exc:
                self.log("sweep-target-failed", id=env_id, reason=_reason(exc))
                outcome = "failed"
            self._record(result, env_id, outcome)
        self.log("sweep", deleted=len(result["deleted"]), failed=len(result["failed"]),
                 skipped=len(result["skipped"]))
        return result

    def environment_stacks(self):
        """(id, tags) for every live cherry-preview-<id> stack."""
        found = []
        token = None
        while True:
            kwargs = {"StackStatusFilter": LIVE_STACK_STATUSES}
            if token:
                kwargs["NextToken"] = token
            page = self.cfn.list_stacks(**kwargs)
            for summary in page.get("StackSummaries", []):
                name = summary.get("StackName", "")
                env_id = name[len(STACK_PREFIX):] if name.startswith(STACK_PREFIX) else None
                if not valid_id(env_id):
                    continue
                try:
                    stack = self.cfn.describe_stacks(StackName=summary.get("StackId") or name)["Stacks"][0]
                except Exception as exc:
                    if self._stack_missing(exc):
                        continue
                    raise
                if stack.get("StackStatus") == "DELETE_COMPLETE":
                    continue
                found.append((env_id, {t["Key"]: t["Value"] for t in stack.get("Tags", [])}))
            token = page.get("NextToken")
            if not token:
                return sorted(found)


def handler(event, context=None):
    import boto3  # only in Lambda; tests inject fakes

    budget = DEFAULT_BUDGET
    if context is not None and hasattr(context, "get_remaining_time_in_millis"):
        budget = max(0, context.get_remaining_time_in_millis() / 1000 - MARGIN_SECONDS)
    clients = {
        "dynamodb": boto3.client("dynamodb"),
        "kvs": boto3.client("cloudfront-keyvaluestore", region_name="us-east-1"),
        "s3": boto3.client("s3"),
        "tagging": boto3.client("resourcegroupstaggingapi"),
        "cloudformation": boto3.client("cloudformation"),
        "ecr": boto3.client("ecr"),
        "scheduler": boto3.client("scheduler"),
    }
    return Reaper(clients, dict(os.environ), budget=budget).run(event)
