// Tests for the step-14 kit: patch-engine.mjs and apply.sh, run against a copy of fixtures/dispatcher
// in a temporary folder. cherry-risk is test/fake-cherry-risk.mjs; nothing outside the temp folder changes.
import { test } from "node:test";
import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { cpSync, existsSync, mkdtempSync, readdirSync, readFileSync, statSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, dirname, relative } from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";

const KIT = dirname(dirname(fileURLToPath(import.meta.url)));
const FIXTURE = join(KIT, "fixtures", "dispatcher");
const FAKE = join(KIT, "test", "fake-cherry-risk.mjs");
const PATCH = join(KIT, "patch-engine.mjs");
const APPLY = join(KIT, "apply.sh");
const HEAD = "3333333ccccccccccccccccccccccccccccccccc";
const FEATURE_IF = `if (s.base && s.base.startsWith("feature/"))`;

function copyFixture() {
  const dir = mkdtempSync(join(tmpdir(), "step14-kit-"));
  cpSync(FIXTURE, dir, { recursive: true });
  return dir;
}

const engineOf = (dir) => join(dir, "lib", "engine.mjs");

function sh(args, env = {}) {
  return spawnSync("bash", [APPLY, ...args], { encoding: "utf8",
    env: { ...process.env, CHERRY_RISK_BIN: FAKE, ...env } });
}

function patch(verb, file) {
  return spawnSync(process.execPath, [PATCH, verb, file], { encoding: "utf8" });
}

// Every file under dir with its bytes and mtime, so a test can prove nothing was written.
function snapshot(dir) {
  const out = {};
  const walk = (d) => {
    for (const name of readdirSync(d)) {
      const p = join(d, name);
      const st = statSync(p);
      if (st.isDirectory()) walk(p);
      else out[relative(dir, p)] = { bytes: readFileSync(p).toString("base64"), mtime: st.mtimeMs };
    }
  };
  walk(dir);
  return out;
}

// The lines of the feature/* merge block: from its `if` line to the brace that closes it.
function featureBlock(text) {
  const lines = text.split("\n");
  const start = lines.findIndex((l) => l.includes(FEATURE_IF));
  assert.ok(start >= 0, "feature/* block not found");
  const indent = lines[start].match(/^ */)[0];
  const end = lines.findIndex((l, i) => i > start && l === `${indent}}`);
  assert.ok(end > start, "end of the feature/* block not found");
  return lines.slice(start, end + 1).join("\n");
}

function applied() {
  const dir = copyFixture();
  const original = readFileSync(engineOf(dir));
  const r = sh(["apply"], { DISPATCHER_DIR: dir });
  assert.equal(r.status, 0, r.stdout + r.stderr);
  return { dir, original, patched: readFileSync(engineOf(dir), "utf8") };
}

// Loads the patched engine with fakes and runs one tick over the given cards.
async function runTick(dir, cards, gate) {
  const logFile = join(dir, "risk-argv.jsonl");
  const answers = join(dir, "risk-answers.json");
  writeFileSync(answers, JSON.stringify({ gate }));
  process.env.FAKE_RISK_LOG = logFile;
  process.env.FAKE_RISK_ANSWERS = answers;
  const merges = [], says = [], moves = [];
  const { createEngine } = await import(pathToFileURL(engineOf(dir)).href);
  const engine = createEngine({
    cfg: { cherryRisk: FAKE, repos: { "acme/web": { mergeOnGreen: true }, "ACME/locked": { mergeOnGreen: true } } },
    gh: { merge: async (url, sha, method) => { merges.push({ url, sha, method }); return ""; },
          view: async () => ({ headRefOid: HEAD, ciGreen: true, files: 1 }) },
    say: async (card, text) => { says.push({ card: card.id, text }); },
    log: () => {},
    moveTo: async (card, list) => { moves.push({ card: card.id, list }); },
    state: { cards },
  });
  await engine.tick();
  const calls = existsSync(logFile)
    ? readFileSync(logFile, "utf8").trim().split("\n").filter(Boolean).map((l) => JSON.parse(l)) : [];
  return { merges, says, moves, calls };
}

test("patch applies and undoes byte for byte", () => {
  const { dir, original, patched } = applied();
  assert.notEqual(patched, original.toString("utf8"));
  assert.ok(patched.includes("createRiskHook"));
  assert.ok(existsSync(join(dir, "lib", "riskHook.mjs")), "riskHook.mjs copied");
  assert.ok(readdirSync(dir).some((n) => /^backup-step14-\d{8}-\d{6}/.test(n)), "backup folder made");

  const st = sh(["status"], { DISPATCHER_DIR: dir });
  assert.equal(st.status, 0, st.stderr);
  assert.match(st.stdout, /patched/);

  const u = sh(["undo"], { DISPATCHER_DIR: dir });
  assert.equal(u.status, 0, u.stdout + u.stderr);
  assert.ok(readFileSync(engineOf(dir)).equals(original), "engine.mjs back to the original bytes");
  assert.ok(!existsSync(join(dir, "lib", "riskHook.mjs")), "riskHook.mjs removed");
});

test("feature branch merge is untouched", () => {
  const { original, patched } = applied();
  const before = featureBlock(original.toString("utf8"));
  assert.equal(featureBlock(patched), before);
  assert.equal(patched.split(FEATURE_IF).length - 1, 1);
});

test("gate is called at both merge points", async () => {
  const { dir, patched } = applied();
  assert.equal(patched.split("const g = await riskHook.gateAndMerge(card, s, pr);").length - 1, 2);
  assert.ok(!patched.includes("      if (rc.mergeOnGreen) {"), "A3 block replaced");
  assert.ok(!patched.includes("await mergeIfGreen(card, s, pr);"), "A5 line replaced");
  assert.ok(patched.includes("If the head changes first, I re-verify.${g.askSuffix || \"\"}`);"), "A4 suffix added");

  const gate = { decision: "eligible", eligible: true, action: "merge", head: HEAD, reasons: [],
                 cardText: "Risk A, eligible: merged at the rated head.", checks: 3, comment: "edited" };
  const cards = {
    "card-pass": { repo: "acme/web", pr: "https://github.com/acme/web/pull/1", base: "main", phase: "verified", shortLink: "p1" },
    "card-ci": { repo: "acme/web", pr: "https://github.com/acme/web/pull/2", base: "main", phase: "awaiting-ci", shortLink: "c1" },
  };
  const t = await runTick(dir, cards, gate);
  const gates = t.calls.filter((c) => c[0] === "gate");
  assert.deepEqual(gates.map((c) => c[c.indexOf("--pr") + 1]).sort(), [cards["card-pass"].pr, cards["card-ci"].pr].sort());
  assert.ok(t.calls.some((c) => c[0] === "refresh"), "tick refreshes the risk comment");
  assert.equal(t.merges.length, 2);
  for (const m of t.merges) assert.equal(m.sha, HEAD);
  assert.deepEqual(t.says.filter((s) => s.text === gate.cardText).map((s) => s.card).sort(), ["card-ci", "card-pass"]);
});

test("hook gets the real autoMergeAllowed", async () => {
  const { dir, patched } = applied();
  assert.ok(patched.includes(`import * as riskCore from "./core.mjs";`));
  assert.ok(patched.includes("autoMergeAllowed: riskCore.autoMergeAllowed"));
  await runTick(dir, {}, {});
  // The hook writes the locks file from the owner rule it was given: the fixture's core refuses ACME/locked.
  const locks = JSON.parse(readFileSync(join(dir, "auto-merge-locks.json"), "utf8"));
  assert.deepEqual(Object.keys(locks), ["ACME/locked"]);
});

test("check refuses a missing or repeated anchor", () => {
  const ask = "      await say(card, `Sergio ask: approve to ship. Verifier PASS on";
  const a3Start = "      if (rc.mergeOnGreen) {\n";

  const noA4 = copyFixture();
  const text = readFileSync(engineOf(noA4), "utf8");
  const askLine = text.split("\n").find((l) => l.startsWith(ask));
  writeFileSync(engineOf(noA4), text.replace(askLine + "\n", ""));
  const before4 = snapshot(noA4);
  const r4 = patch("check", engineOf(noA4));
  assert.notEqual(r4.status, 0);
  assert.match(r4.stderr, /^A4 missing: /m);
  const a4 = patch("apply", engineOf(noA4));
  assert.notEqual(a4.status, 0);
  assert.deepEqual(snapshot(noA4), before4, "nothing written");

  const twoA3 = copyFixture();
  const t2 = readFileSync(engineOf(twoA3), "utf8");
  const i = t2.indexOf(a3Start);
  const j = t2.indexOf("\n      }\n", i) + "\n      }\n".length;
  writeFileSync(engineOf(twoA3), t2.slice(0, j) + t2.slice(i, j) + t2.slice(j));
  const before3 = snapshot(twoA3);
  const r3 = patch("check", engineOf(twoA3));
  assert.notEqual(r3.status, 0);
  assert.match(r3.stderr, /^A3 found 2 times, expected 1$/m);
  const ap = sh(["apply"], { DISPATCHER_DIR: twoA3 });
  assert.notEqual(ap.status, 0);
  assert.match(ap.stderr, /A3 found 2 times/);
  assert.deepEqual(snapshot(twoA3), before3, "apply.sh stopped before the backup and the copy");

  const { dir } = applied();
  const again = patch("check", engineOf(dir));
  assert.notEqual(again.status, 0);
  assert.match(again.stderr, /^already patched \(createRiskHook present\)$/m);
});

test("check writes nothing", () => {
  const dir = copyFixture();
  const before = snapshot(dir);
  const r = sh(["check"], { DISPATCHER_DIR: dir });
  assert.equal(r.status, 0, r.stdout + r.stderr);
  assert.deepEqual(snapshot(dir), before);
});

test("check names a missing cherry-risk", () => {
  const dir = copyFixture();
  const before = snapshot(dir);
  const missing = join(dir, "no-such", "cherry-risk");
  const r = sh(["check"], { DISPATCHER_DIR: dir, CHERRY_RISK_BIN: missing });
  assert.notEqual(r.status, 0);
  assert.ok(r.stderr.includes(`cherry-risk not executable: ${missing}`), r.stderr);
  assert.deepEqual(snapshot(dir), before);

  const noCore = copyFixture();
  writeFileSync(join(noCore, "lib", "core.mjs"), "export const nothing = 1;\n");
  const c = sh(["check"], { DISPATCHER_DIR: noCore });
  assert.notEqual(c.status, 0);
  assert.match(c.stderr, /core\.mjs: autoMergeAllowed not exported/);
});
