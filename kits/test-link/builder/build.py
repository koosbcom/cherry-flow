"""cherry-preview-builder: turns the pinned commits of one test link into its stack cherry-preview-<id>.

Runs in the CodeBuild project cherry-preview-builder (kits/test-link/shared-ops.json), started with ENV_ID and PINS:
  1. reads the sandbox item (cherry-preview-sandboxes): mode, expiresAt and, on a redeploy, its rulePriority;
  2. downloads s3://<ARTIFACTS_BUCKET>/<id>/<owner>-<repo>.zip for each pin and reads the one cherry-preview.json
     (version 1: template, images, functions, seed, health; paths relative to the manifest);
  3. builds each image and pushes it to ECR tagged <id>-<name>; its parameter gets <repository>@<digest>;
  4. zips each function folder to s3://<ARTIFACTS_BUCKET>/<id>/code-<digest>/<name>.zip; its parameter gets the prefix;
  5. runs `aws cloudformation deploy` of cherry-preview-<id> with the deploy role, the tags cherry-preview-id and
     cherry-preview-expires, the manifest's parameters, EnvId, PreviewDomain, RulePriority (and ArtifactsBucket when
     the template takes it), with --no-execute-changeset; runs the change set with execute-change-set and this
     build's token as --client-request-token, then waits for the stack (no changes is a success). On a failure the
     reason is the first resource failure among the stack events carrying that token, read over every page; with
     none, the CLI's own message;
  6. puts the seed file's items in the stack's DynamoDB table;
  7. checks https://<id>.<PreviewDomain><health path> every HEALTH_POLL_SECONDS for up to HEALTH_TIMEOUT_SECONDS,
     sending x-cherry-probe: right after claiming the item, the build put this id's KVS entry with a random probe
     (keeping an existing mode and exp, else mode "building"), and the viewer passes only that probe to a building
     link. The probe is never logged;
  8. only then writes the access entry: in the access table a partial UpdateItem SET mode, exp (never PutItem, so
     the emailHashes the app wrote stay), in the KeyValueStore {mode, exp} without the probe; then status=ready
     with readyAt. Every KVS put reads the ETag, checks the item is still this build's, puts with IfMatch and
     checks again; a build that loses the item to the reaper takes back what it wrote.
Any failure writes status=failed with a readable failure and invokes the reaper with {"id": <id>, "buildRun": <this
build's token>}, so nothing is
left behind. A link the reaper is already deleting is left alone: nothing is written and the reaper is not called.

Log lines are JSON with the id, steps and scrubbed reasons only: no e-mail, no hash, no commit sha.
AWS clients, the shell, HTTP, the clock and sleep are injected (see Builder); main() builds the real ones.
"""
import hashlib
import io
import json
import os
import re
import secrets
import shutil
import subprocess
import sys
import tempfile
import threading
import time
import urllib.error
import uuid
import urllib.request
import zipfile
from datetime import datetime, timezone
from pathlib import Path

HEALTH_TIMEOUT_SECONDS = 25 * 60
HEALTH_POLL_SECONDS = 10
HEALTH_REQUEST_SECONDS = 10
STACK_PREFIX = "cherry-preview-"
ID_TAG = "cherry-preview-id"
EXPIRES_TAG = "cherry-preview-expires"
MANIFEST = "cherry-preview.json"
COUNTER_ID = "counter#rulePriority"
MAX_RULE_PRIORITY = 4999
# Templates bigger than this must go through S3 (CloudFormation's TemplateBody limit).
TEMPLATE_BODY_LIMIT = 51200
RESERVED_IDS = {"edge", "ops", "sweep"}
ID_PATTERN = re.compile(r"^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$")
PIN_PATTERN = re.compile(r"^([A-Za-z0-9_.-]+)/([A-Za-z0-9_.-]+)@([0-9a-f]{7,64})$")
NAME_PATTERN = re.compile(r"^[A-Za-z0-9][A-Za-z0-9_.-]*$")
GOING = ("deleting", "deleted", "delete-failed")
REASON_LIMIT = 500
# The KVS ETag is shared by every link, so a put may lose to another link's write a few times.
KVS_ATTEMPTS = 8
REMOVE_ATTEMPTS = 6
TRANSIENT = {"Throttling", "ThrottlingException", "TooManyRequestsException", "RequestLimitExceeded",
             "ProvisionedThroughputExceededException", "InternalServerError", "InternalServerException",
             "InternalFailure", "ServiceUnavailable", "ServiceUnavailableException", "ConflictException",
             "PreconditionFailed"}
PROBE_HEADER = "x-cherry-probe"
# What `aws cloudformation deploy --no-execute-changeset` prints: the change set it made, or that nothing changed.
CHANGE_SET_PATTERN = re.compile(r"arn:aws[a-z-]*:cloudformation:[a-z0-9-]+:\d{12}:changeSet/[A-Za-z0-9-]+/[A-Za-z0-9-]+")
NO_CHANGES = "No changes to deploy"

_EMAIL = re.compile(r"[^\s@\"'<>()\[\],;:]+@[^\s@\"'<>()\[\],;:]+")
_HASH = re.compile(r"\b[0-9a-fA-F]{32,}\b|[A-Za-z0-9+/]{40,}={0,2}")


class BuildError(Exception):
    """A step failed; the message is the failure recorded on the sandbox item."""


class Superseded(Exception):
    """The reaper started deleting this link: the build stops and writes nothing."""


def scrub(text):
    """Removes e-mails and anything shaped like a hash or a commit sha, then caps the length."""
    text = _EMAIL.sub("[e-mail]", str(text))
    text = _HASH.sub("[hash]", text)
    return text[:REASON_LIMIT]


def error_code(exc):
    response = getattr(exc, "response", None)
    if isinstance(response, dict):
        return response.get("Error", {}).get("Code", "")
    return ""


def parse_time(value):
    """Epoch seconds (milliseconds when huge) or ISO 8601 text to whole epoch seconds; None when unreadable."""
    if isinstance(value, bool) or value is None:
        return None
    if isinstance(value, (int, float)):
        return int(value / 1000) if value > 1e11 else int(value)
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
        return int(parsed.timestamp())
    return None


def iso(epoch):
    return datetime.fromtimestamp(epoch, tz=timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def parse_pins(text):
    """PINS as a JSON list or as text separated by commas or spaces; each `owner/repo@sha`. Returns
    [(owner, repo, sha)]. The sha is never put in a message."""
    text = (text or "").strip()
    if not text:
        raise BuildError("PINS is empty: no commit to build")
    if text.startswith("["):
        try:
            raw = json.loads(text)
        except ValueError as exc:
            raise BuildError("PINS is not a readable JSON list") from exc
        if not isinstance(raw, list) or not all(isinstance(p, str) for p in raw):
            raise BuildError("PINS is not a list of owner/repo@sha")
    else:
        raw = [p for p in re.split(r"[\s,]+", text) if p]
    pins = []
    for n, pin in enumerate(raw, 1):
        match = PIN_PATTERN.match(pin.strip())
        if not match or match.group(1) in (".", "..") or match.group(2) in (".", ".."):
            raise BuildError(f"pin {n} of PINS is not owner/repo@sha")
        pins.append(match.groups())
    if not pins:
        raise BuildError("PINS is empty: no commit to build")
    return pins


def _plain(attr):
    (kind, value), = attr.items()
    if kind == "N":
        number = float(value)
        return int(number) if number.is_integer() else number
    if kind == "L":
        return [_plain(v) for v in value]
    if kind == "M":
        return {k: _plain(v) for k, v in value.items()}
    if kind == "NULL":
        return None
    return value


def _typed(value):
    """Plain JSON to a DynamoDB attribute."""
    if value is None:
        return {"NULL": True}
    if isinstance(value, bool):
        return {"BOOL": value}
    if isinstance(value, (int, float)):
        return {"N": str(value)}
    if isinstance(value, list):
        return {"L": [_typed(v) for v in value]}
    if isinstance(value, dict):
        return {"M": {k: _typed(v) for k, v in value.items()}}
    return {"S": str(value)}


def _inside(root, relative, what):
    """root/relative, refusing a path that leaves root."""
    if not isinstance(relative, str) or not relative:
        raise BuildError(f"{MANIFEST}: {what} is missing")
    path = (root / relative).resolve()
    if path != root and root not in path.parents:
        raise BuildError(f"{MANIFEST}: {what} points outside the repo")
    return path


class _NoRedirect(urllib.request.HTTPRedirectHandler):
    """A redirect is the endpoint's own answer: a login page elsewhere answering 200 is not health."""

    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


def health_opener(*handlers):
    return urllib.request.build_opener(_NoRedirect, *handlers)


def http_get(url, timeout, opener=None, headers=None):
    """(status, body) of a GET to url itself; a redirect or an HTTP error status is an answer, not an exception.
    timeout bounds the whole request, not each socket read: an answer still arriving then raises TimeoutError.
    The request runs in a daemon thread, which is left to finish on its own."""
    outcome = {}

    def fetch():
        try:
            outcome["answer"] = _http_get(url, timeout, opener, headers)
        except BaseException as exc:  # handed to the caller below
            outcome["error"] = exc

    worker = threading.Thread(target=fetch, daemon=True)
    worker.start()
    worker.join(timeout)
    if worker.is_alive():
        raise TimeoutError(f"no full answer within {timeout} s")
    if "error" in outcome:
        raise outcome["error"]
    return outcome["answer"]


def _http_get(url, timeout, opener, headers):
    request = urllib.request.Request(url, method="GET",
                                     headers={"User-Agent": "cherry-preview-builder", **(headers or {})})
    try:
        with (opener or health_opener()).open(request, timeout=timeout) as reply:
            return reply.status, reply.read(65536)
    except urllib.error.HTTPError as error:
        return error.code, error.read(65536)


def run_command(argv, cwd=None, stdin=None):
    """(exit code, stdout and stderr). Output is returned, never printed: it may hold anything."""
    done = subprocess.run(argv, cwd=cwd, input=stdin, capture_output=True, text=True, check=False)
    return done.returncode, (done.stdout or "") + (done.stderr or "")


class Builder:
    """clients: dynamodb, kvs (cloudfront-keyvaluestore), s3, cloudformation, ecr and lambda. env: the build's
    environment variables. run(argv, cwd, stdin) -> (code, output); http_get(url, timeout) -> (status, body);
    clock() returns epoch seconds; sleep(seconds) waits on that clock."""

    def __init__(self, clients, env, run=run_command, http_get=http_get, clock=time.time, sleep=time.sleep,
                 log=print, workdir=None, health_timeout=HEALTH_TIMEOUT_SECONDS):
        self.clients = clients
        self.dynamodb = clients["dynamodb"]
        self.kvs = clients["kvs"]
        self.s3 = clients["s3"]
        self.cfn = clients["cloudformation"]
        self.ecr = clients["ecr"]
        self.lam = clients["lambda"]
        self.env = env
        self.run_command = run
        self.http_get = http_get
        self.clock = clock
        self.sleep = sleep
        self._log = log
        self.workdir = workdir
        self.health_timeout = health_timeout
        self.env_id = None
        self.build_run = None
        self.seen_delete_run = None
        # Random per build; it lets health through the viewer before publication. Never logged.
        self.probe = None
        self.reaper_seen = False

    def log(self, event, **fields):
        """One JSON line; every text field passes through scrub(). Manifest names are never logged."""
        fields = {k: scrub(v) if isinstance(v, str) else v for k, v in fields.items()}
        self._log(json.dumps({"event": event, **fields}))

    # The run

    def run(self):
        """True when the link is ready. False on a failure (recorded and handed to the reaper), on a refused id
        and when the reaper took the link over."""
        env_id = self.env.get("ENV_ID", "")
        if not isinstance(env_id, str) or not ID_PATTERN.match(env_id) or env_id in RESERVED_IDS:
            self.log("refused", reason="ENV_ID is not an environment id")
            return False
        self.env_id = env_id
        work = Path(self.workdir) if self.workdir else Path(tempfile.mkdtemp(prefix="cherry-preview-"))
        try:
            self.build(work)
            return True
        except Superseded as exc:
            self.log("superseded", id=env_id, step=str(exc))
            self.take_back()
            return False
        except Exception as exc:  # every failure is recorded, then the reaper removes what was made
            reason = scrub(exc if isinstance(exc, BuildError) else f"{type(exc).__name__}: {exc}")
            self.log("failed", id=env_id, reason=reason)
            self.fail(reason)
            return False
        finally:
            if not self.workdir:
                shutil.rmtree(work, ignore_errors=True)

    def build(self, work):
        env_id = self.env_id
        self.log("start", id=env_id)
        item = self.sandbox_item()
        self.stop_if_going(item, "start")
        self.claim(item)
        pins = parse_pins(self.env.get("PINS", ""))
        mode, expires = self.access_of(item)
        domain = self.preview_domain(item)
        self.put_probe(expires)
        root, manifest = self.fetch(pins, work)
        self.log("fetched", id=env_id, pins=len(pins))
        params = {}
        for image in manifest["images"]:
            params[image["param"]] = self.push_image(root, image)
        prefix = self.upload_functions(root, manifest["functions"], work)
        for function in manifest["functions"]:
            params[function["param"]] = prefix
        params.update({"EnvId": env_id, "PreviewDomain": domain, "RulePriority": str(self.rule_priority(item))})
        # Always given: `aws cloudformation deploy` reads the template (JSON or YAML) and passes only the
        # overrides it declares, so a template without ArtifactsBucket is not affected.
        params["ArtifactsBucket"] = self.env["ARTIFACTS_BUCKET"]
        template = _inside(root, manifest["template"], "template")
        self.deploy(template, params, expires)
        self.load_seed(root, manifest.get("seed"))
        self.wait_healthy(f"https://{env_id}.{domain}{manifest['health']['path']}", manifest["health"])
        # Reread: the reaper may have started, a newer build taken over, or the link been extended, while it built.
        item = self.sandbox_item()
        self.stop_if_not_mine(item, "access")
        mode, expires = self.access_of(item)
        self.write_access(mode, expires)
        self.mark_ready()

    # The sandbox item

    def sandbox_item(self):
        raw = self.dynamodb.get_item(TableName=self.env["SANDBOXES_TABLE"], Key={"id": {"S": self.env_id}},
                                     ConsistentRead=True).get("Item") or {}
        return {k: _plain(v) for k, v in raw.items()}

    @staticmethod
    def stop_if_going(item, step):
        if item.get("status") in GOING:
            raise Superseded(step)

    def reaper_started(self, item):
        """Deleting began, or the reaper put a claim on the item since this build read it."""
        return item.get("status") in GOING or item.get("deleteRun") != self.seen_delete_run

    def stop_if_not_mine(self, item, step):
        if self.reaper_started(item):
            self.reaper_seen = True  # evidence for take_back, even if the item cannot be read again
            raise Superseded(step)
        if item.get("buildRun") != self.build_run:
            raise Superseded(step)

    def claim(self, item):
        """Puts this build's token on the item: a newer build replaces it, and from then on this build writes no
        status. The reaper's claim (deleteRun) seen here is the one every later write expects."""
        self.seen_delete_run = item.get("deleteRun")
        self.build_run = uuid.uuid4().hex[:12]
        self.update_sandbox("SET buildRun = :run", {":run": {"S": self.build_run}}, own=False)

    def access_of(self, item):
        mode = item.get("mode") or self.env.get("MODE")
        if mode not in ("link", "emails"):
            raise BuildError("the sandbox item has no mode (link or emails)")
        expires = parse_time(item.get("expiresAt"))
        if expires is None:
            expires = parse_time(self.env.get("EXPIRES_AT"))
        if expires is None:
            raise BuildError("the sandbox item has no readable expiresAt")
        return mode, expires

    def preview_domain(self, item):
        domain = (self.env.get("PREVIEW_DOMAIN") or item.get("previewDomain") or "").strip().strip(".").lower()
        if not re.match(r"^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$", domain):
            raise BuildError("no preview domain: set PREVIEW_DOMAIN or previewDomain on the sandbox item")
        return domain

    def rule_priority(self, item):
        """The item's own number on a redeploy, else the counter's next one, kept on the item."""
        existing = item.get("rulePriority")
        if isinstance(existing, int) and 1 <= existing <= MAX_RULE_PRIORITY:
            return existing
        reply = self.dynamodb.update_item(
            TableName=self.env["SANDBOXES_TABLE"], Key={"id": {"S": COUNTER_ID}},
            UpdateExpression="ADD #p :one", ExpressionAttributeNames={"#p": "rulePriority"},
            ExpressionAttributeValues={":one": {"N": "1"}}, ReturnValues="UPDATED_NEW")
        priority = _plain(reply["Attributes"]["rulePriority"])
        if not isinstance(priority, int) or not 1 <= priority <= MAX_RULE_PRIORITY:
            raise BuildError(f"no ALB rule priority left (counter at {priority})")
        self.update_sandbox("SET #p = :p", {":p": {"N": str(priority)}}, {"#p": "rulePriority"})
        return priority

    def update_sandbox(self, expression, values, names=None, own=True):
        """Only while the reaper has neither claimed the item since this build read it nor started deleting, and
        (own) while this build's token is still on it: a newer deploy's status is never replaced."""
        names, values, condition = self.ownership(names, values, own)
        try:
            self.dynamodb.update_item(TableName=self.env["SANDBOXES_TABLE"], Key={"id": {"S": self.env_id}},
                                      UpdateExpression=expression, ExpressionAttributeNames=names,
                                      ExpressionAttributeValues=values, ConditionExpression=condition)
        except Exception as exc:
            if error_code(exc) == "ConditionalCheckFailedException":
                raise Superseded("status") from exc
            raise

    def ownership(self, names, values, own=True):
        """(names, values, condition) that hold while the item is still this build's to write."""
        names = {"#status": "status", "#del": "deleteRun", **(names or {})}
        values = dict(values)
        for n, status in enumerate(GOING):
            values[f":going{n}"] = {"S": status}
        condition = "(attribute_not_exists(#status) OR NOT (#status IN (:going0, :going1, :going2)))"
        if self.seen_delete_run is None:
            condition += " AND attribute_not_exists(#del)"
        else:
            values[":del"] = {"S": self.seen_delete_run}
            condition += " AND #del = :del"
        if own and self.build_run is not None:
            names["#build"] = "buildRun"
            values[":build"] = {"S": self.build_run}
            condition += " AND #build = :build"
        return names, values, condition

    # Sources

    def fetch(self, pins, work):
        """Unzips every pin under work/<owner>-<repo>; returns the folder holding the one manifest, and the manifest."""
        found = []
        for owner, repo, _sha in pins:
            name = f"{owner}-{repo}"
            key = f"{self.env_id}/{name}.zip"
            try:
                body = self.s3.get_object(Bucket=self.env["ARTIFACTS_BUCKET"], Key=key)["Body"].read()
            except Exception as exc:
                raise BuildError(f"no artifact for {owner}/{repo} ({error_code(exc) or type(exc).__name__})") from exc
            folder = work / name
            self.unzip(body, folder, f"{owner}/{repo}")
            if (folder / MANIFEST).is_file():
                found.append(folder)
        if len(found) != 1:
            raise BuildError(f"expected one {MANIFEST} at the top of a pinned repo, found {len(found)}")
        root = found[0].resolve()
        return root, self.read_manifest(root)

    @staticmethod
    def unzip(body, folder, label):
        try:
            archive = zipfile.ZipFile(io.BytesIO(body))
        except zipfile.BadZipFile as exc:
            raise BuildError(f"the artifact for {label} is not a zip") from exc
        folder.mkdir(parents=True, exist_ok=True)
        base = folder.resolve()
        with archive:
            for member in archive.infolist():
                target = (base / member.filename).resolve()
                if target != base and base not in target.parents:
                    raise BuildError(f"the artifact for {label} has a file outside its folder")
                # A symlink in the zip is refused: its target could lie outside the repo.
                if (member.external_attr >> 16) & 0o170000 == 0o120000:
                    raise BuildError(f"the artifact for {label} holds a symlink")
            archive.extractall(base)

    @staticmethod
    def read_manifest(root):
        try:
            manifest = json.loads((root / MANIFEST).read_text(encoding="utf-8"))
        except (OSError, ValueError) as exc:
            raise BuildError(f"{MANIFEST} is not readable JSON") from exc
        if not isinstance(manifest, dict) or manifest.get("version") != 1:
            raise BuildError(f"{MANIFEST} is not version 1")
        for field in ("images", "functions"):
            manifest.setdefault(field, [])
            if not isinstance(manifest[field], list):
                raise BuildError(f"{MANIFEST}: {field} is not a list")
            for entry in manifest[field]:
                if not isinstance(entry, dict) or not NAME_PATTERN.match(str(entry.get("name", ""))) \
                        or not NAME_PATTERN.match(str(entry.get("param", ""))):
                    raise BuildError(f"{MANIFEST}: each of {field} needs a name and a param")
        health = manifest.get("health")
        if not isinstance(health, dict) or not str(health.get("path", "")).startswith("/"):
            raise BuildError(f"{MANIFEST}: health needs a path starting with /")
        _inside(root, manifest.get("template"), "template")
        return manifest

    # Images and functions

    def push_image(self, root, image):
        name = image["name"]
        repository = self.env["ECR_REPOSITORY_URI"]
        tag = f"{self.env_id}-{name}"
        dockerfile = _inside(root, image.get("dockerfile", f"{image.get('context', '.')}/Dockerfile"),
                             f"image {name} dockerfile")
        context = _inside(root, image.get("context", "."), f"image {name} context")
        if not getattr(self, "_logged_in", False):
            self.ecr_login(repository)
        code, output = self.run_command(["docker", "build", "-f", str(dockerfile), "-t", f"{repository}:{tag}",
                                         str(context)])
        if code != 0:
            raise BuildError(f"image {name} did not build: {_last_line(output)}")
        code, output = self.run_command(["docker", "push", f"{repository}:{tag}"])
        if code != 0:
            raise BuildError(f"image {name} was not pushed: {_last_line(output)}")
        details = self.ecr.describe_images(repositoryName=repository.split("/", 1)[1],
                                           imageIds=[{"imageTag": tag}])["imageDetails"]
        if not details:
            raise BuildError(f"image {name} is not in ECR after the push")
        self.log("image", id=self.env_id)
        # The digest, not the tag, so a redeploy with new code rolls the service.
        return f"{repository}@{details[0]['imageDigest']}"

    def ecr_login(self, repository):
        registry = repository.split("/", 1)[0]
        region = registry.split(".")[3] if registry.count(".") >= 5 else None
        argv = ["aws", "ecr", "get-login-password"] + (["--region", region] if region else [])
        code, password = self.run_command(argv)
        if code != 0:
            raise BuildError("could not get an ECR login")
        code, output = self.run_command(["docker", "login", "--username", "AWS", "--password-stdin", registry],
                                        stdin=password.strip())
        if code != 0:
            raise BuildError("docker could not log in to ECR")
        self._logged_in = True

    def upload_functions(self, root, functions, work):
        """Zips each function folder; returns the prefix they share, named after their content so new code rolls."""
        zips = []
        for function in functions:
            folder = _inside(root, function.get("dir"), f"function {function['name']} dir")
            if not folder.is_dir():
                raise BuildError(f"function {function['name']}: its folder is missing")
            zips.append((function["name"], zip_folder(folder)))
        digest = hashlib.sha256(b"".join(name.encode() + body for name, body in zips)).hexdigest()[:12]
        prefix = f"{self.env_id}/code-{digest}"
        for name, body in zips:
            self.s3.put_object(Bucket=self.env["ARTIFACTS_BUCKET"], Key=f"{prefix}/{name}.zip", Body=body)
        self.log("functions", id=self.env_id, count=len(zips))
        return prefix

    # The stack

    def deploy(self, template, params, expires):
        """Makes the change set (the CLI's deploy with --no-execute-changeset), runs it with this build's token as
        its client request token and waits for the stack. Nothing to change is a success. A failure is told by the
        stack events carrying that token, or, with none, by the CLI's own message."""
        stack = STACK_PREFIX + self.env_id
        argv = ["aws", "cloudformation", "deploy", "--stack-name", stack, "--template-file", str(template),
                "--role-arn", self.env["DEPLOY_ROLE_ARN"], "--capabilities", "CAPABILITY_IAM",
                "CAPABILITY_NAMED_IAM", "--no-execute-changeset", "--no-fail-on-empty-changeset"]
        if template.stat().st_size > TEMPLATE_BODY_LIMIT:
            argv += ["--s3-bucket", self.env["ARTIFACTS_BUCKET"], "--s3-prefix", f"{self.env_id}/template"]
        argv += ["--parameter-overrides"] + [f"{k}={v}" for k, v in sorted(params.items())]
        argv += ["--tags", f"{ID_TAG}={self.env_id}", f"{EXPIRES_TAG}={iso(expires)}"]
        self.log("deploy", id=self.env_id)
        code, output = self.run_command(argv)
        if code != 0:
            # No change set ran, so no stack event can be this deploy's: the CLI tells why.
            raise BuildError(f"deploy of {stack} failed: {_last_line(output)}")
        found = CHANGE_SET_PATTERN.search(output)
        if found is None:
            if NO_CHANGES in output:
                self.log("deployed", id=self.env_id)
                return
            raise BuildError(f"deploy of {stack} failed: the CLI named no change set ({_last_line(output)})")
        change_set = found.group(0)
        try:
            status = self._retrying(lambda: self.cfn.describe_stacks(StackName=stack))["Stacks"][0]["StackStatus"]
        except Exception as exc:
            raise BuildError(f"deploy of {stack} failed: the stack could not be read ({error_code(exc) or exc})")
        waiter = "stack-create-complete" if status == "REVIEW_IN_PROGRESS" else "stack-update-complete"
        steps = (["aws", "cloudformation", "execute-change-set", "--change-set-name", change_set,
                  "--stack-name", stack, "--client-request-token", self.build_run],
                 ["aws", "cloudformation", "wait", waiter, "--stack-name", stack])
        for step in steps:
            code, output = self.run_command(step)
            if code != 0:
                reason = self.stack_failure(stack) or _last_line(output)
                raise BuildError(f"deploy of {stack} failed: {reason}")
        self.log("deployed", id=self.env_id)

    def stack_failure(self, stack):
        """The first resource failure among the stack events whose ClientRequestToken is this build's token, read
        over every page; "" when there is none or the events cannot be read, so the CLI's own message is kept."""
        mine, token = [], None
        try:
            while True:
                kwargs = {"StackName": stack}
                if token:
                    kwargs["NextToken"] = token
                page = self._retrying(lambda: self.cfn.describe_stack_events(**kwargs))
                mine += [e for e in page.get("StackEvents", []) if e.get("ClientRequestToken") == self.build_run]
                following = page.get("NextToken")
                if not following or following == token:
                    break
                token = following
        except Exception:
            return ""
        failed = [e for e in reversed(mine) if str(e.get("ResourceStatus", "")).endswith("_FAILED")
                  and e.get("ResourceStatusReason")
                  and "cancelled" not in e["ResourceStatusReason"]
                  and e.get("ResourceType") != "AWS::CloudFormation::Stack"]
        if not failed:
            return ""
        return f"{failed[0].get('LogicalResourceId', '')}: {failed[0]['ResourceStatusReason']}"

    def load_seed(self, root, seed):
        """Puts the seed file's items in the stack's DynamoDB table: {"items": [...]} for a stack with one table,
        or {"tables": {"<LogicalId>": [...]}}. Whole puts, so a second run changes nothing."""
        if not seed:
            return
        path = _inside(root, seed, "seed")
        try:
            data = json.loads(path.read_text(encoding="utf-8"))
        except (OSError, ValueError) as exc:
            raise BuildError(f"the seed file {seed} is not readable JSON") from exc
        resources = self.cfn.describe_stack_resources(StackName=STACK_PREFIX + self.env_id)["StackResources"]
        tables = {r["LogicalResourceId"]: r["PhysicalResourceId"] for r in resources
                  if r.get("ResourceType") == "AWS::DynamoDB::Table" and r.get("PhysicalResourceId")}
        if isinstance(data, dict) and isinstance(data.get("tables"), dict):
            targets = data["tables"]
        elif isinstance(data, dict) and isinstance(data.get("items"), list):
            if len(tables) != 1:
                raise BuildError(f"the seed has items but the stack has {len(tables)} DynamoDB tables")
            targets = {next(iter(tables)): data["items"]}
        else:
            raise BuildError(f"the seed file {seed} has neither items nor tables")
        count = 0
        for logical, items in sorted(targets.items()):
            if logical not in tables:
                raise BuildError(f"the seed names table {logical}, which the stack does not have")
            if not isinstance(items, list) or not all(isinstance(i, dict) for i in items):
                raise BuildError(f"the seed for {logical} is not a list of items")
            self.put_items(tables[logical], items)
            count += len(items)
        self.log("seeded", id=self.env_id, items=count)

    def put_items(self, table, items):
        for start in range(0, len(items), 25):
            requests = {table: [{"PutRequest": {"Item": {k: _typed(v) for k, v in item.items()}}}
                                for item in items[start:start + 25]]}
            for _attempt in range(8):
                requests = self.dynamodb.batch_write_item(RequestItems=requests).get("UnprocessedItems") or {}
                if not requests:
                    break
                self.sleep(1)
            if requests:
                raise BuildError("the seed could not be written: DynamoDB kept items unprocessed")

    # Health

    def wait_healthy(self, url, spec):
        """Checks url every HEALTH_POLL_SECONDS on the injected clock from now until health_timeout has passed."""
        started = self.clock()
        limit = self.health_timeout
        last = "no answer"
        while True:
            left = limit - (self.clock() - started)
            if left <= 0:
                within = f"{int(limit // 60)} min" if limit % 60 == 0 else f"{int(limit)} s"
                raise BuildError(f"health check {spec['path']} did not answer within {within} (last: {last})")
            try:
                # No probe outlives the limit, and an answer that arrives after it does not count.
                status, body = self.http_get(url, min(HEALTH_REQUEST_SECONDS, left),
                                             headers={PROBE_HEADER: self.probe})
                if self.clock() - started > limit:
                    last = "an answer after the limit"
                    continue
                if healthy(status, body, spec):
                    self.log("healthy", id=self.env_id, seconds=int(self.clock() - started))
                    return
                last = f"HTTP {status}"
            except Exception as exc:
                last = type(exc).__name__
            left = limit - (self.clock() - started)
            if left > 0:
                self.sleep(min(HEALTH_POLL_SECONDS, left))

    # Access and status

    def write_access(self, mode, expires):
        """The access table gets SET mode, exp only (emailHashes and the gate's fields stay), in one transaction with
        a check that the sandbox item is still this build's. Then the KVS entry: the store's ETag is read first, then
        ownership checked again, then the key put only if the store is unchanged. A newer build that publishes
        after that read changes the ETag, so this put fails and the retry sees the item is no longer this build's;
        one that claims before the check stops this build. Either way the newer build's entry is the one kept."""
        names, values, condition = self.ownership({}, {":now": {"N": str(int(self.clock()))}})
        try:
            self.dynamodb.transact_write_items(TransactItems=[
                {"Update": {"TableName": self.env["SANDBOXES_TABLE"], "Key": {"id": {"S": self.env_id}},
                            "UpdateExpression": "SET accessAt = :now", "ConditionExpression": condition,
                            "ExpressionAttributeNames": names, "ExpressionAttributeValues": values}},
                {"Update": {"TableName": self.env["ACCESS_TABLE"], "Key": {"id": {"S": self.env_id}},
                            "UpdateExpression": "SET #mode = :mode, #exp = :exp",
                            "ExpressionAttributeNames": {"#mode": "mode", "#exp": "exp"},
                            "ExpressionAttributeValues": {":mode": {"S": mode}, ":exp": {"N": str(int(expires))}}}},
            ])
        except Exception as exc:
            reasons = getattr(exc, "response", {}).get("CancellationReasons") or []
            if error_code(exc) == "TransactionCanceledException" and reasons \
                    and reasons[0].get("Code") == "ConditionalCheckFailed":
                raise Superseded("access") from exc
            raise
        # The last put: mode and exp only, so the probe stops working.
        self.fenced_put({"mode": mode, "exp": int(expires)}, "access")
        self.log("access", id=self.env_id, mode=mode)

    def put_probe(self, expires):
        """Puts this id's KVS entry with a fresh probe: an existing entry keeps its mode and exp (a redeployed link
        stays as it was), else mode "building", which the viewer answers 404 to all but the probe. From here the key
        exists, so a reaper delete changes the store's ETag and fails every later put of this build."""
        self.probe = secrets.token_urlsafe(24)

        def entry():
            # Read after the ETag the put is conditioned on, so a write in between fails the put and is reread.
            current = None
            try:
                current = json.loads(self.kvs.get_key(KvsARN=self.env["ACCESS_KVS_ARN"], Key=self.env_id)["Value"])
            except Exception as exc:
                if error_code(exc) != "ResourceNotFoundException" and not isinstance(exc, ValueError):
                    raise
            current = current if isinstance(current, dict) else {}
            mode = current.get("mode") if current.get("mode") in ("link", "emails") else "building"
            exp = current.get("exp") if isinstance(current.get("exp"), int) and mode != "building" else int(expires)
            return {"mode": mode, "exp": exp, "probe": self.probe}

        self.fenced_put(entry, "probe")
        self.log("probe-ready", id=self.env_id)

    def fenced_put(self, entry, step):
        """Reads the store's ETag, builds the entry (entry may be a function, called after that read), checks the
        item is still this build's, puts with IfMatch, then checks again. A write between the ETag read and the
        put fails the put, and the retry reads and rechecks everything; the check after the put catches a reaper
        that finished while the key was still absent, whose delete left the ETag unchanged."""
        arn = self.env["ACCESS_KVS_ARN"]
        for attempt in range(KVS_ATTEMPTS):
            etag = self.kvs.describe_key_value_store(KvsARN=arn)["ETag"]
            value = json.dumps(entry() if callable(entry) else entry)
            self.stop_if_not_mine(self.sandbox_item(), step)
            try:
                self.kvs.put_key(KvsARN=arn, Key=self.env_id, Value=value, IfMatch=etag)
                self.wrote_kvs = True
                break
            except Exception as exc:
                if error_code(exc) in ("ConflictException", "PreconditionFailed") and attempt < KVS_ATTEMPTS - 1:
                    continue
                raise
        self.stop_if_not_mine(self.sandbox_item(), step)

    wrote_kvs = False

    def take_back(self):
        """After this build lost the item: if the reaper took it, remove what this build may have written, since
        the reaper may already have passed. A newer build owns the entry otherwise, and it stays."""
        if not self.wrote_kvs:
            return
        if self.reaper_seen:
            self.remove_access()
            return
        try:
            item = self._retrying(self.sandbox_item)
        except Exception as exc:
            # No evidence of the reaper: a newer build may own the entry, so it stays. If the reaper did take the
            # link, its own delete sequence removes the entry, and the sweep retries a failed one.
            self.log("take-back-unknown", id=self.env_id, reason=f"{type(exc).__name__}: {exc}")
            return
        if self.reaper_started(item):
            self.remove_access()

    def _retrying(self, call):
        """call(), again after a short wait on a throttle, a 5xx-like error or a stale ETag."""
        for attempt in range(REMOVE_ATTEMPTS):
            try:
                return call()
            except Exception as exc:
                if error_code(exc) not in TRANSIENT or attempt == REMOVE_ATTEMPTS - 1:
                    raise
                self.sleep(min(2 ** attempt, 8))

    def remove_access(self):
        """Takes back the access entry: the KVS key, then the table item, as the reaper does. Transient errors
        are retried, so one throttle does not leave the entry in place."""
        arn = self.env["ACCESS_KVS_ARN"]

        def delete_key():
            etag = self.kvs.describe_key_value_store(KvsARN=arn)["ETag"]
            try:
                self.kvs.delete_key(KvsARN=arn, Key=self.env_id, IfMatch=etag)
            except Exception as exc:
                if error_code(exc) != "ResourceNotFoundException":
                    raise

        try:
            self._retrying(delete_key)
            self._retrying(lambda: self.dynamodb.delete_item(TableName=self.env["ACCESS_TABLE"],
                                                             Key={"id": {"S": self.env_id}}))
            self.log("access-removed", id=self.env_id)
        except Exception as exc:  # the reaper removes it too; this only closes the gap sooner
            self.log("access-remove-failed", id=self.env_id, reason=f"{type(exc).__name__}: {exc}")

    def mark_ready(self):
        now = self.clock()
        self.update_sandbox("SET #status = :ready, readyAt = :now REMOVE failure",
                            {":ready": {"S": "ready"}, ":now": {"N": str(int(now))}})
        self.log("ready", id=self.env_id)

    def fail(self, reason):
        """status=failed with the reason (retried on transient errors), then the reaper with {"id", "buildRun"}: it
        deletes only while the item still names this build, so a newer build that claims first keeps its link
        even when this request waits in the reaper's queue. The reaper is called only
        once failed is written on this build's item: that write proves the link is still this build's, so a newer
        build's link is never deleted. Without it, nothing more is done; the sweep removes the link at its expiry.
        Before the claim nothing is this build's, so nothing is written."""
        if self.build_run is None:
            self.log("failed-before-claim", id=self.env_id)
            return
        try:
            self._retrying(lambda: self.update_sandbox(
                "SET #status = :failed, failure = :reason, failedAt = :now",
                {":failed": {"S": "failed"}, ":reason": {"S": reason}, ":now": {"N": str(int(self.clock()))}}))
        except Superseded:
            self.log("superseded", id=self.env_id, step="failed")
            return
        except Exception as exc:
            self.log("status-write-failed", id=self.env_id, reason=f"{type(exc).__name__}: {exc}")
            return
        try:
            self.lam.invoke(FunctionName=self.env["REAPER_ARN"], InvocationType="Event",
                            Payload=json.dumps({"id": self.env_id, "buildRun": self.build_run}))
            self.log("reaper", id=self.env_id)
        except Exception as exc:
            self.log("reaper-failed", id=self.env_id, reason=f"{type(exc).__name__}: {exc}")


def healthy(status, body, spec):
    """The manifest's status (a number or a list), else any 2xx; and its `contains` text when it names one."""
    wanted = spec.get("status")
    if isinstance(wanted, int):
        ok = status == wanted
    elif isinstance(wanted, list):
        ok = status in wanted
    else:
        ok = 200 <= status < 300
    contains = spec.get("contains")
    if ok and isinstance(contains, str):
        text = body.decode("utf-8", "replace") if isinstance(body, bytes) else str(body)
        ok = contains in text
    return ok


def zip_folder(folder):
    """The folder's files at the zip's root, in a fixed order with a fixed date, so the same code gives the same zip."""
    buffer = io.BytesIO()
    with zipfile.ZipFile(buffer, "w", zipfile.ZIP_DEFLATED) as archive:
        for path in sorted(folder.rglob("*")):
            parts = path.relative_to(folder).parts
            if "__pycache__" in parts or not path.is_file() or path.is_symlink():
                continue
            info = zipfile.ZipInfo("/".join(parts), date_time=(2020, 1, 1, 0, 0, 0))
            info.external_attr = 0o644 << 16
            info.compress_type = zipfile.ZIP_DEFLATED
            archive.writestr(info, path.read_bytes())
    return buffer.getvalue()


def _last_line(output):
    lines = [line.strip() for line in str(output).splitlines() if line.strip()]
    return lines[-1] if lines else "no output"


def main():
    try:
        import boto3  # only in CodeBuild; tests inject fakes
    except ImportError:
        # The CodeBuild image's python3 may lack boto3 (the aws CLI bundles its own).
        subprocess.run([sys.executable, "-m", "pip", "install", "--quiet", "boto3"], check=True)
        import boto3

    clients = {
        "dynamodb": boto3.client("dynamodb"),
        "kvs": boto3.client("cloudfront-keyvaluestore", region_name="us-east-1"),
        "s3": boto3.client("s3"),
        "cloudformation": boto3.client("cloudformation"),
        "ecr": boto3.client("ecr"),
        "lambda": boto3.client("lambda"),
    }
    ok = Builder(clients, dict(os.environ)).run()
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
