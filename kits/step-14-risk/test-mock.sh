#!/usr/bin/env bash
# Runs the whole step-14 kit against a copy of fixtures/dispatcher in a temporary folder:
# check, apply, one tick of the patched engine with fakes, undo, then cmp against the original.
# Needs only node and bash; the Cherry Flow app does not have to be installed.
set -euo pipefail

KIT="$(cd "$(dirname "$0")" && pwd)"
TMPDIR="${TMPDIR:-/tmp}"
WORK="$(mktemp -d "${TMPDIR%/}/step14-mock.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

cp -R "$KIT/fixtures/dispatcher/." "$WORK/"
cp -p "$WORK/lib/engine.mjs" "$WORK/engine.original.mjs"
export DISPATCHER_DIR="$WORK"
export CHERRY_RISK_BIN="$KIT/test/fake-cherry-risk.mjs"
echo "mock dispatcher: $WORK"

bash "$KIT/apply.sh" check
bash "$KIT/apply.sh" apply
bash "$KIT/apply.sh" status

# One tick: a level-A PR the gate says to merge. The hook must refresh, gate and merge at the rated head.
export FAKE_RISK_LOG="$WORK/risk-argv.jsonl"
export FAKE_RISK_ANSWERS="$WORK/risk-answers.json"
cat > "$FAKE_RISK_ANSWERS" <<'JSON'
{"gate": {"decision": "eligible", "eligible": true, "action": "merge", "head": "4444444ddddddddddddddddddddddddddddddddd",
          "reasons": [], "cardText": "Risk A, eligible: merged at the rated head.", "checks": 3, "comment": "edited"}}
JSON
ENGINE_FILE="$WORK/lib/engine.mjs" node --input-type=module <<'JS'
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { pathToFileURL } from "node:url";
const head = "4444444ddddddddddddddddddddddddddddddddd";
const { createEngine } = await import(pathToFileURL(process.env.ENGINE_FILE).href);
const merges = [], says = [];
const cards = { "card-1": { repo: "acme/web", pr: "https://github.com/acme/web/pull/1", base: "main",
                            phase: "verified", shortLink: "m1" } };
const engine = createEngine({
  cfg: { cherryRisk: process.env.CHERRY_RISK_BIN, repos: { "acme/web": { mergeOnGreen: true } } },
  gh: { merge: async (url, sha, method) => { merges.push({ url, sha, method }); return ""; },
        view: async () => ({ headRefOid: "5555555eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee", ciGreen: true, files: 1 }) },
  say: async (card, text) => { says.push(text); },
  moveTo: async () => {},
  state: { cards },
});
await engine.tick();
const verbs = readFileSync(process.env.FAKE_RISK_LOG, "utf8").trim().split("\n").map((l) => JSON.parse(l)[0]);
assert.deepEqual(verbs, ["refresh", "scan-reverts", "gate", "merged"]);
assert.deepEqual(merges.map((m) => m.sha), [head]);
assert.ok(says.includes("Risk A, eligible: merged at the rated head."));
assert.equal(cards["card-1"].phase, "done");
console.log("step14: tick ok (refresh, gate, merge at the rated head)");
JS

bash "$KIT/apply.sh" undo
[ ! -e "$WORK/lib/riskHook.mjs" ] || { echo "riskHook.mjs still present after undo" >&2; exit 1; }
cmp "$WORK/engine.original.mjs" "$WORK/lib/engine.mjs"
echo "step14: cmp ok, lib/engine.mjs identical to the original"
echo "step14: mock run passed"
