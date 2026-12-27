"""E-mail gate for test links in e-mails mode: /_cherry/login on https://<id>.<preview domain>.

CloudFront sends /_cherry/* here (function URL, AWS_IAM, origin access control). The viewer function has already
checked the id and passes it in x-cherry-id, because a function URL only accepts its own Host.

GET  /_cherry/login               the form (noindex). With a valid cf_preview cookie it is instead a page that retries
                                  / after a few seconds: the viewer sent him back only because __hmac has not reached
                                  that edge yet (the KeyValueStore propagates in seconds), so he stays signed in.
POST /_cherry/login  email=...    always the same page and status, held to HOLD_SECONDS. The answer only hands a task
                                  to an async invoke of this same function, for every address, so the lookup and SES
                                  never change its timing. The task sends a 6-digit code by SES only when
                                  sha256(email) is in the entry's emailHashes and the id is under MAX_REQUESTS this
                                  hour, after making sure __hmac is in the KeyValueStore. Each POST gets a request id
                                  (reqIds) that the one update charging the quota and writing the code records, so an async event Lambda delivers twice
                                  neither counts twice nor sends a second code.
POST /_cherry/login  email, code  while __hmac is not in the KeyValueStore, a "try again" page that spends nothing.
                                  Then the right code, within CODE_SECONDS and MAX_TRIES: cookie cf_preview =
                                  HMAC-SHA256(key, "<id>|<exp>") until exp, and 302 to /. Each code carries a random
                                  issue id `n`; counting a try and spending the code both require it, so a code issued
                                  meanwhile is never touched and only one of two concurrent checks wins.

The access table entry ({id, mode, exp, emailHashes}) is written by others; the gate only touches gateWindow,
gateSends, reqIds, prevReqIds and gateCodes, with partial updates. Codes are kept as an HMAC, never in clear. Nothing logged names the
e-mail, the code or the id. Standard library and boto3 only; boto3 is imported on first use so tests need none.
The KeyValueStore API signs with SigV4A, which needs awscrt: the zip bundles boto3 and botocore[crt] from
requirements.txt, and the function refuses to start without them.
"""

import base64
import hashlib
import hmac
import html
import json
import logging
import os
import secrets
import time
import uuid
from datetime import datetime, timezone
from urllib.parse import parse_qs

HOLD_SECONDS = 1.5
CODE_SECONDS = 600
MAX_TRIES = 5
MAX_REQUESTS = 5
WINDOW_SECONDS = 3600
MAX_BODY = 4096
MAX_EMAIL = 320
# A task older than this is never acted on. It covers the stack's MaximumEventAgeInSeconds (120) and stays far below
# WINDOW_SECONDS, so a redelivery always lands in the window of its first delivery or the next one, and both windows'
# request ids are kept (reqIds, prevReqIds).
MAX_TASK_AGE = 300
COOKIE = "cf_preview"
KVS_KEY = "__hmac"

log = logging.getLogger("cherry-gate")
log.setLevel(logging.INFO)

HEADERS = {
    "content-type": "text/html; charset=utf-8",
    "cache-control": "no-store",
    "x-robots-tag": "noindex",
    "referrer-policy": "no-referrer",
}

# The function URL sits behind CloudFront origin access control, which signs a POST only when the viewer sends the
# body's SHA-256 in x-amz-content-sha256. A plain HTML form cannot, so the page posts with fetch.
SCRIPT = """<script>
async function cherrySend(form, step) {
  const body = new URLSearchParams(new FormData(form)).toString();
  const digest = await crypto.subtle.digest('SHA-256', new TextEncoder().encode(body));
  const hash = Array.from(new Uint8Array(digest)).map(b => b.toString(16).padStart(2, '0')).join('');
  if (step === 'email') sessionStorage.setItem('cherry-email', form.email.value);
  const response = await fetch('/_cherry/login', {
    method: 'POST', credentials: 'same-origin', body: body,
    headers: { 'content-type': 'application/x-www-form-urlencoded', 'x-amz-content-sha256': hash },
  });
  if (response.redirected) { location.replace(response.url); return false; }
  document.open(); document.write(await response.text()); document.close();
  return false;
}
document.addEventListener('DOMContentLoaded', () => {
  const kept = sessionStorage.getItem('cherry-email');
  const field = document.querySelector('form[data-step="code"] input[name="email"]');
  if (kept && field && !field.value) field.value = kept;
  for (const form of document.querySelectorAll('form[data-step]')) {
    form.addEventListener('submit', (e) => { e.preventDefault(); cherrySend(form, form.dataset.step); });
  }
});
</script>"""


def page(title, message, step):
    code_field = ('<label>Code <input name="code" inputmode="numeric" autocomplete="one-time-code" '
                  'pattern="[0-9]{6}" maxlength="6" required></label>' if step == "code" else "")
    return f"""<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="robots" content="noindex">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>{html.escape(title)}</title>
{SCRIPT}
</head>
<body>
<main>
<h1>{html.escape(title)}</h1>
<p>{html.escape(message)}</p>
<form method="post" action="/_cherry/login" data-step="{step}">
<label>E-mail <input name="email" type="email" autocomplete="email" required></label>
{code_field}
<button type="submit">Continue</button>
</form>
</main>
</body>
</html>
"""


LOGIN_PAGE = page("Sign in to this preview", "Enter your e-mail to get a sign-in code.", "email")
SENT_PAGE = page("Check your e-mail",
                 "If this address may open the preview, a 6-digit code is on its way. It works for 10 minutes.",
                 "code")
REFUSED_PAGE = page("Code not accepted",
                    "The code is wrong, expired or used too many times. Ask for a new one.", "email")
EDGE_WAIT_PAGE = """<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="robots" content="noindex">
<meta http-equiv="refresh" content="3;url=/">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Signing you in</title>
</head>
<body>
<main>
<h1>Signing you in</h1>
<p>You are signed in. The preview is still getting ready for you; this page tries again in a few seconds.</p>
<p><a href="/">Open the preview</a></p>
</main>
</body>
</html>
"""
WAIT_PAGE = page("Almost ready",
                 "This preview is still getting ready. Wait a few seconds and send the same code again.", "code")
TASK = "cherryGateTask"


def respond(status, body, extra=None):
    headers = dict(HEADERS)
    headers.update(extra or {})
    return {"statusCode": status, "headers": headers, "body": body, "isBase64Encoded": False}


def not_found():
    return {"statusCode": 404, "headers": {"content-type": "text/plain", "cache-control": "no-store",
                                           "x-robots-tag": "noindex"}, "body": "Not found", "isBase64Encoded": False}


def email_hash(address):
    """Same as CherryCore's emailHashes: SHA-256 hex of the trimmed, lowercased address."""
    return hashlib.sha256(address.strip().lower().encode("utf-8")).hexdigest()


def cookie_value(key, gate_id, exp):
    """HMAC-SHA256(key, "<id>|<exp>") in hex; viewer.js checks the same."""
    return hmac.new(key.encode("utf-8"), f"{gate_id}|{exp}".encode("utf-8"), hashlib.sha256).hexdigest()


def code_hash(key, gate_id, mail_hash, code):
    return hmac.new(key.encode("utf-8"), f"code|{gate_id}|{mail_hash}|{code}".encode("utf-8"),
                    hashlib.sha256).hexdigest()


def error_code(error):
    response = getattr(error, "response", None)
    if isinstance(response, dict):
        return response.get("Error", {}).get("Code")
    return None


# --- DynamoDB typed values -----------------------------------------------------------------------------------------

def _plain(value):
    (kind, raw), = value.items()
    if kind == "S":
        return raw
    if kind == "N":
        return int(raw) if raw.lstrip("-").isdigit() else float(raw)
    if kind in ("SS", "NS"):
        return set(raw)
    if kind == "L":
        return [_plain(v) for v in raw]
    if kind == "M":
        return {k: _plain(v) for k, v in raw.items()}
    if kind == "BOOL":
        return raw
    return None


def _n(value):
    return {"N": str(int(value))}


def _s(value):
    return {"S": value}


class Gate:
    def __init__(self, *, dynamodb, ses, kvs, secrets, table_name, kvs_arn, secret_id, sender, enqueue,
                 clock=time.time, wait=time.sleep):
        self.dynamodb = dynamodb
        self.ses = ses
        self.kvs = kvs
        self.secrets = secrets
        self.table_name = table_name
        self.kvs_arn = kvs_arn
        self.secret_id = secret_id
        self.sender = sender
        self.clock = clock
        self.wait = wait
        self.enqueue = enqueue
        self._key = None

    # entry ----------------------------------------------------------------------------------------------------------
    def handle(self, event):
        # A function URL event never has this top-level key; only this function's own async invoke does.
        if TASK in event:
            return self._task(event)
        http = (event.get("requestContext") or {}).get("http") or {}
        method = http.get("method", "")
        path = event.get("rawPath") or http.get("path") or ""
        headers = {str(k).lower(): v for k, v in (event.get("headers") or {}).items()}
        gate_id = headers.get("x-cherry-id", "")
        if path != "/_cherry/login" or method not in ("GET", "POST") or not gate_id:
            log.info("gate: not found")
            return not_found()
        if method == "GET":
            if self._signed_in(gate_id, event, headers):
                log.info("gate: signed in, waiting for the edge")
                return respond(200, EDGE_WAIT_PAGE)
            log.info("gate: login page")
            return respond(200, LOGIN_PAGE)
        form = self._form(event)
        email = (form.get("email") or [""])[0]
        if "code" in form:
            return self._verify(gate_id, email, (form.get("code") or [""])[0])
        return self._request(gate_id, email)

    def _signed_in(self, gate_id, event, headers):
        """True when the request carries the cf_preview cookie the viewer would accept once it has __hmac."""
        values = [c for c in (event.get("cookies") or []) if isinstance(c, str)]
        values += (headers.get("cookie") or "").split(";")
        found = [v.strip().split("=", 1)[1] for v in values if v.strip().startswith(COOKIE + "=")]
        if not found:
            return False
        try:
            now = int(self.clock())
            entry = self._entry(gate_id, now)
            if entry is None:
                return False
            expected = cookie_value(self.key(), gate_id, entry["exp"])
            return any(hmac.compare_digest(v.encode("utf-8"), expected.encode("utf-8")) for v in found)
        except Exception as error:  # noqa: BLE001
            log.warning("gate: cookie check failed (%s)", type(error).__name__)
            return False

    @staticmethod
    def _form(event):
        body = event.get("body") or ""
        try:
            if event.get("isBase64Encoded"):
                body = base64.b64decode(body).decode("utf-8")
        except (ValueError, UnicodeDecodeError):
            return {}
        if len(body) > MAX_BODY:
            return {}
        return parse_qs(body, keep_blank_values=True)

    # helpers --------------------------------------------------------------------------------------------------------
    def key(self):
        if self._key is None:
            self._key = self.secrets.get_secret_value(SecretId=self.secret_id)["SecretString"]
        return self._key

    def _entry(self, gate_id, now):
        """The entry when it is in e-mails mode and not expired, else None."""
        found = self.dynamodb.get_item(TableName=self.table_name, Key={"id": _s(gate_id)}, ConsistentRead=True)
        if "Item" not in found:
            return None
        entry = {k: _plain(v) for k, v in found["Item"].items()}
        exp = entry.get("exp")
        if entry.get("mode") != "emails" or not isinstance(exp, int) or now >= exp:
            return None
        hashes = entry.get("emailHashes") or []
        entry["emailHashes"] = set(h for h in hashes if isinstance(h, str))
        return entry

    def _update(self, gate_id, expression, values=None, names=None, condition="attribute_exists(id)"):
        """A partial update; False when its condition fails. It never creates an item."""
        kwargs = {"TableName": self.table_name, "Key": {"id": _s(gate_id)}, "UpdateExpression": expression,
                  "ConditionExpression": condition}
        if values:
            kwargs["ExpressionAttributeValues"] = values
        if names:
            kwargs["ExpressionAttributeNames"] = names
        try:
            self.dynamodb.update_item(**kwargs)
            return True
        except Exception as error:  # noqa: BLE001 - botocore's ClientError, without importing botocore here
            if error_code(error) == "ConditionalCheckFailedException":
                return False
            raise

    def _charge(self, gate_id, now, rid, mail_hash, stored):
        """One conditional partial update: charges the hourly quota, records rid in reqIds (refusing a rid already
        there, which is Lambda delivering the same async event again) and, for an address on the list, writes the code.
        It also requires the entry to still let the address in. A new hour starts the count and reqIds over, keeping the
        last hour's ids in prevReqIds: a task is acted on only within MAX_TASK_AGE of its POST, so a redelivery always
        finds its rid in one of the two. False when any condition fails; nothing was written then. Never touches mode,
        exp or emailHashes."""
        names = {"#m": "mode", "#e": "exp"}
        values = {":now": _n(now), ":one": _n(1), ":max": _n(MAX_REQUESTS), ":start": _n(now - WINDOW_SECONDS),
                  ":emails": _s("emails"), ":rid": _s(rid), ":rids": {"SS": [rid]}}
        eligible = ("attribute_exists(id) AND #m = :emails AND #e > :now AND NOT contains(reqIds, :rid) "
                    "AND NOT contains(prevReqIds, :rid)")
        code_set = ""
        if stored is not None:
            names["#h"] = mail_hash
            values.update({":code": stored, ":mh": _s(mail_hash)})
            eligible += " AND contains(emailHashes, :mh)"
            code_set = ", gateCodes.#h = :code"
        # DynamoDB refuses a value the expressions do not use, so the new-hour branch leaves :max out.
        new_hour = {k: v for k, v in values.items() if k != ":max"}
        # A string set cannot be empty, so a first hour keeps a placeholder "-" as the previous hour's ids.
        new_hour[":nil"] = {"SS": ["-"]}
        if self._update(
                gate_id, ("SET gateWindow = :now, gateSends = :one, prevReqIds = if_not_exists(reqIds, :nil), "
                          "reqIds = :rids" + code_set),
                new_hour, names,
                condition=eligible + " AND (attribute_not_exists(gateWindow) OR gateWindow <= :start)"):
            return True
        return self._update(
            gate_id, ("SET " + code_set[2:] + " " if code_set else "") + "ADD gateSends :one, reqIds :rids",
            values, names,
            condition=eligible + " AND gateWindow > :start AND gateSends < :max")

    # POST e-mail ----------------------------------------------------------------------------------------------------
    def _request(self, gate_id, email):
        """Same steps for every address, and never SES: normalise, hash, make a nonce, hand one task over, hold."""
        start = self.clock()
        try:
            email = email.strip().lower()[:MAX_EMAIL + 1]
            self.enqueue({TASK: "send", "id": gate_id, "email": email, "emailHash": email_hash(email),
                          "rid": uuid.uuid4().hex, "at": int(start)})
        except Exception as error:  # noqa: BLE001 - the answer must not change; only the error's class is logged
            log.warning("gate: code request hand-off failed (%s)", type(error).__name__)
        left = HOLD_SECONDS - (self.clock() - start)
        self.wait(max(0.0, left))
        return respond(200, SENT_PAGE)

    def _task(self, event):
        """The async half of a code request. Never raises, so Lambda never retries it into a second e-mail."""
        try:
            gate_id, email, rid, at = event.get("id"), event.get("email"), event.get("rid"), event.get("at")
            fresh = isinstance(at, int) and not isinstance(at, bool) and 0 <= int(self.clock()) - at <= MAX_TASK_AGE
            if (fresh and isinstance(gate_id, str) and gate_id and isinstance(email, str)
                    and isinstance(rid, str) and 0 < len(rid) <= 64
                    and event.get("emailHash") == email_hash(email)):
                self._send_code(gate_id, email, int(self.clock()), rid)
        except Exception as error:  # noqa: BLE001
            log.warning("gate: code request failed (%s)", type(error).__name__)
        return {"done": True}

    def _send_code(self, gate_id, email, now, rid):
        email = email.strip().lower()
        if not email or len(email) > MAX_EMAIL:
            log.info("gate: code request refused")
            return
        entry = self._entry(gate_id, now)
        if entry is None:
            log.info("gate: code request refused")
            return
        mail_hash = email_hash(email)
        listed = mail_hash in entry["emailHashes"]
        stored = code = None
        if listed:
            # The key goes to the edge before the code goes out, so it has propagated by the time the code is typed.
            if self._kvs_state() == "error":
                log.warning("gate: no code sent, the signing key is not in the key value store")
                return
            # gateCodes must exist before one update can set a code inside it; this touches nothing else.
            self._update(gate_id, "SET gateCodes = if_not_exists(gateCodes, :empty)", {":empty": {"M": {}}})
            code = f"{secrets.randbelow(10 ** 6):06d}"
            stored = {"M": {"hash": _s(code_hash(self.key(), gate_id, mail_hash, code)),
                            "exp": _n(now + CODE_SECONDS), "tries": _n(0), "n": _s(secrets.token_hex(16))}}
        if not self._charge(gate_id, now, rid, mail_hash, stored):
            # Over the hour's limit, a repeated delivery, or the entry changed: nothing written, nothing sent.
            log.info("gate: code request not charged")
            return
        if not listed:
            log.info("gate: code request refused")
            return
        self.ses.send_email(
            Source=self.sender,
            Destination={"ToAddresses": [email]},
            Message={
                "Subject": {"Data": "Your preview sign-in code", "Charset": "UTF-8"},
                "Body": {"Text": {"Data": (
                    f"Your sign-in code is {code}.\n\nIt works for 10 minutes. "
                    "If you did not ask for it, ignore this e-mail.\n"), "Charset": "UTF-8"}},
            },
        )
        log.info("gate: code sent")

    # POST code ------------------------------------------------------------------------------------------------------
    def _verify(self, gate_id, email, code):
        # The cookie only works once __hmac is at the edge, so nothing is spent until the KeyValueStore has it. This
        # comes before the code is looked at, so the wait page says nothing about the list.
        try:
            ready = self._kvs_state() == "present"
        except Exception as error:  # noqa: BLE001
            log.warning("gate: key value store check failed (%s)", type(error).__name__)
            ready = False
        if not ready:
            log.info("gate: code check waits for the signing key")
            return respond(200, WAIT_PAGE)
        try:
            granted = self._check_code(gate_id, email, code)
        except Exception as error:  # noqa: BLE001
            log.warning("gate: code check failed (%s)", type(error).__name__)
            granted = None
        if granted is None:
            log.info("gate: code refused")
            return respond(200, REFUSED_PAGE)
        exp, now = granted
        expires = datetime.fromtimestamp(exp, tz=timezone.utc).strftime("%a, %d %b %Y %H:%M:%S GMT")
        cookie = (f"{COOKIE}={cookie_value(self.key(), gate_id, exp)}; Path=/; Max-Age={exp - now}; "
                  f"Expires={expires}; HttpOnly; Secure; SameSite=Lax")
        log.info("gate: access granted")
        response = respond(302, "", {"location": "/"})
        response["cookies"] = [cookie]
        return response

    def _check_code(self, gate_id, email, code):
        """(exp, now) when the code is right and this check spent it, else None. Every try counts, right or wrong."""
        email = email.strip().lower()
        if not email or len(email) > MAX_EMAIL or not (len(code) == 6 and code.isascii() and code.isdigit()):
            return None
        now = int(self.clock())
        entry = self._entry(gate_id, now)
        mail_hash = email_hash(email)
        if entry is None or mail_hash not in entry["emailHashes"]:
            return None
        stored = (entry.get("gateCodes") or {}).get(mail_hash)
        if not isinstance(stored, dict) or not isinstance(stored.get("n"), str):
            return None
        issue = {":n": _s(stored["n"])}
        names = {"#h": mail_hash}
        # Count the try on this issue only: a code issued since the read fails the condition and is left alone.
        if not self._update(
                gate_id, "SET gateCodes.#h.tries = gateCodes.#h.tries + :one",
                {":one": _n(1), ":max": _n(MAX_TRIES), ":now": _n(now), **issue}, names,
                condition=("attribute_exists(id) AND gateCodes.#h.n = :n AND gateCodes.#h.tries < :max "
                           "AND gateCodes.#h.exp > :now")):
            return None
        expected = stored.get("hash", "")
        if not isinstance(expected, str) or not hmac.compare_digest(
                expected, code_hash(self.key(), gate_id, mail_hash, code)):
            return None
        # Single use: only the check whose conditional removal wins gets the cookie.
        if not self._update(gate_id, "REMOVE gateCodes.#h", issue, names,
                            condition="attribute_exists(id) AND gateCodes.#h.n = :n"):
            return None
        return entry["exp"], now

    def _kvs_state(self):
        """"present" when __hmac is in the KeyValueStore; "written" when this call had to write it from the secret
        (it reaches the edge seconds later); "error" when it could not be checked or written."""
        try:
            try:
                self.kvs.get_key(KvsARN=self.kvs_arn, Key=KVS_KEY)
                return "present"
            except Exception as error:  # noqa: BLE001
                if error_code(error) != "ResourceNotFoundException":
                    raise
            etag = self.kvs.describe_key_value_store(KvsARN=self.kvs_arn)["ETag"]
            self.kvs.put_key(KvsARN=self.kvs_arn, Key=KVS_KEY, Value=self.key(), IfMatch=etag)
            log.info("gate: signing key written to the key value store")
            return "written"
        except Exception as error:  # noqa: BLE001
            log.warning("gate: could not check the signing key in the key value store (%s)", type(error).__name__)
            return "error"


def settings_from(env):
    """Reads the Lambda's environment. SENDER must not be on inbox.<domain>, which only receives."""
    sender = env["SENDER"]
    if sender.lower().split("@")[-1].startswith("inbox."):
        raise ValueError("SENDER must not be an inbox address")
    return {"sender": sender, "table_name": env["ACCESS_TABLE"], "kvs_arn": env["KVS_ARN"],
            "secret_id": env["SECRET_ARN"]}


def require_crt(has_crt):
    """The KeyValueStore API signs with SigV4A, which botocore does only with awscrt. Without it the gate could never
    write __hmac and every cookie would bounce, so it fails loudly at start instead."""
    if not has_crt:
        raise RuntimeError("awscrt is missing: build the gate zip with requirements.txt (botocore[crt])")


def self_invoke(lambda_client, function_name):
    """The hand-off for code requests: an async (Event) invoke of this same function."""
    def enqueue(task):
        lambda_client.invoke(FunctionName=function_name, InvocationType="Event",
                             Payload=json.dumps(task).encode("utf-8"))
    return enqueue


_GATE = None


def _default_gate():
    # The zip bundles boto3 and botocore[crt] (requirements.txt); tests never reach these lines.
    import boto3
    from botocore.compat import HAS_CRT

    require_crt(HAS_CRT)
    settings = settings_from(os.environ)
    return Gate(
        dynamodb=boto3.client("dynamodb"),
        ses=boto3.client("ses"),
        # KeyValueStore keys are global; its API signs with SigV4A.
        kvs=boto3.client("cloudfront-keyvaluestore", region_name="us-east-1"),
        secrets=boto3.client("secretsmanager"),
        enqueue=self_invoke(boto3.client("lambda"), os.environ["AWS_LAMBDA_FUNCTION_NAME"]),
        **settings,
    )


def handler(event, context):
    global _GATE
    if _GATE is None:
        _GATE = _default_gate()
    return _GATE.handle(event)
