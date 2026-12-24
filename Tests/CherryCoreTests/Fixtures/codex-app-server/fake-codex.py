#!/usr/bin/env python3
import json
import os
from pathlib import Path
import signal
import sys

if sys.argv[-1] != "app-server":
    raise ValueError("Expected app-server over stdio")

fixture = json.loads(Path(__file__).with_name("wire-0.180.0.json").read_text())
scenario = os.environ["CODEX_TEST_SCENARIO"]
directory = Path.cwd()
(directory / "environment.json").write_text(json.dumps({
    name: name in os.environ for name in ("OPENAI_API_KEY", "CODEX_API_KEY")
}))


def log(message):
    with (directory / "calls.jsonl").open("a") as wire:
        wire.write(json.dumps(message) + "\n")


def emit(message):
    print(json.dumps(message), flush=True)


def reply(request, result):
    emit({"id": request["id"], "result": result})


def notify(method, params=None):
    emit({"method": method, "params": fixture[method] if params is None else params})


def finish(status="completed", error=None):
    completed = fixture["turn/completed"]
    notify("turn/completed", dict(completed, turn=dict(completed["turn"], status=status, error=error)))


def on_interrupt(_signal, _frame):
    log({"signal": "SIGINT"})
    finish("interrupted")


signal.signal(signal.SIGINT, on_interrupt)
turns = 0
for line in sys.stdin:
    call = json.loads(line)
    log(call)
    method = call.get("method")
    if method == "initialize":
        result = dict(fixture[method])
        if scenario in ("marker", "marker-middle", "marker-earlier-item"):
            result["userAgent"] = "cherry_flow/0.85.0 (Test OS) fixture"
        reply(call, result)
    elif method == "initialized":
        continue
    elif method == "account/read":
        result = fixture[method] if scenario != "api-key" else {
            "account": {"type": "apiKey"}, "requiresOpenaiAuth": True
        }
        reply(call, result)
    elif method in ("thread/start", "thread/resume"):
        permissions = fixture["item/permissions/requestApproval"]
        permissions["cwd"] = call["params"]["cwd"]
        permissions["permissions"]["fileSystem"]["write"] = [str(directory / "result.txt"), "/outside/result.txt"]
        permissions["permissions"]["network"] = {"enabled": True}
        reply(call, fixture[method])
    elif method == "turn/start":
        turns += 1
        reply(call, fixture[method])
        notify("turn/started")
        if scenario in ("native", "native-multiple"):
            params = dict(fixture["item/tool/requestUserInput"])
            if scenario == "native-multiple":
                params["questions"] = params["questions"] + [
                    {"id": "color", "question": "Which color?", "options": None}
                ]
            method = "tool/requestUserInput" if scenario == "native" else "item/tool/requestUserInput"
            emit({"id": "ask-1" if scenario == "native" else 701, "method": method, "params": params})
        elif scenario == "permission":
            emit({"id": 702, "method": "item/permissions/requestApproval",
                  "params": fixture["item/permissions/requestApproval"]})
        elif scenario.startswith("quota"):
            finish("failed", {"message": "Usage limit reached", "codexErrorInfo": "usageLimitExceeded"})
        elif scenario in ("interrupt", "signal"):
            notify("item/agentMessage/delta")
        elif scenario.startswith("marker") and turns == 1:
            delta = fixture["item/agentMessage/delta"]
            notify("item/agentMessage/delta", dict(delta, delta="Pick a shape.\nQUES"))
            notify("item/agentMessage/delta", dict(delta, delta="TION: Circle or square?\n\n"))
            if scenario == "marker-middle":
                notify("item/agentMessage/delta", dict(delta, delta="End of example."))
            if scenario == "marker-earlier-item":
                notify("item/agentMessage/delta", dict(delta, itemId="new-message", delta="End of example."))
            finish()
        else:
            notify("item/agentMessage/delta")
            finish()
    elif method == "turn/interrupt":
        if scenario != "signal":
            reply(call, fixture[method])
            finish("interrupted")
    elif method == "account/rateLimits/read":
        if scenario == "quota-no-reply":
            continue
        result = fixture[method]
        if scenario == "quota-no-date":
            result["rateLimits"]["primary"]["resetsAt"] = None
        reply(call, result)
    elif "result" in call:
        finish()
    else:
        raise ValueError("Unexpected fixture request")
