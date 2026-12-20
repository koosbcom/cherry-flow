// patch-dispatcher.mjs on a copy of the invented fixture: anchors, idempotence and what each file becomes.
import test from "node:test";
import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { cpSync, mkdtempSync, readFileSync, readdirSync, rmSync, statSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, relative } from "node:path";
import { fileURLToPath } from "node:url";

const KIT = fileURLToPath(new URL("..", import.meta.url));
const PATCH = join(KIT, "patch-dispatcher.mjs");
const FIXTURE = join(KIT, "fixtures", "dispatcher");
const PROMPTS = ["prompts/builder.md", "prompts/verifier.md", "prompts/verifierRecheck.md"];
const SLOT_RUN = `"$HOME/Library/Application Support/Cherry Flow/dispatcher/bin/slot-run.sh"`;

function copy(t) {
  const dir = mkdtempSync(join(tmpdir(), "remove-openbot-"));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  cpSync(FIXTURE, dir, { recursive: true });
  return dir;
}
const run = (verb, dir) => spawnSync(process.execPath, [PATCH, verb, dir], { encoding: "utf8" });
const read = (dir, f) => readFileSync(join(dir, f), "utf8");
const edit = (dir, f, from, to) => { const s = read(dir, f); assert.ok(s.includes(from), `${f} holds ${from}`); writeFileSync(join(dir, f), s.replace(from, to)); };
function snapshot(dir) {
  const out = {};
  const walk = (d) => readdirSync(d).forEach((n) => { const p = join(d, n); if (statSync(p).isDirectory()) walk(p); else out[relative(dir, p)] = readFileSync(p, "utf8"); });
  walk(dir);
  return out;
}

test("check names each missing anchor and writes nothing", (t) => {
  const dir = copy(t);
  edit(dir, "lib/engine.mjs", "run \\`${cfg.graphify.script} ${worktree}\\`, then use", "run \\`${cfg.graphify.other} ${worktree}\\`, then use");
  edit(dir, "prompts/verifier.md", "~/OpenBot/scripts/slot-run.sh", "slot-run");
  const before = snapshot(dir);
  const c = run("check", dir);
  assert.equal(c.status, 1);
  assert.match(c.stderr, /^lib\/engine\.mjs: anchor 3 missing$/m);
  assert.match(c.stderr, /^prompts\/verifier\.md: anchor 1 missing$/m);
  assert.equal(c.stderr.trim().split("\n").length, 2, c.stderr);
  const a = run("apply", dir);
  assert.notEqual(a.status, 0);
  assert.deepEqual(snapshot(dir), before);
});

test("an anchor found twice is named with its count", (t) => {
  const dir = copy(t);
  const line = read(dir, "lib/engine.mjs").split("\n").find((l) => l.startsWith("  const graphifyBuild = "));
  edit(dir, "lib/engine.mjs", line, `${line}\n${line}`);
  const c = run("check", dir);
  assert.equal(c.status, 1);
  assert.match(c.stderr, /^lib\/engine\.mjs: anchor 2 found 2 times$/m);
});

test("apply then check says already patched", (t) => {
  const dir = copy(t);
  const c = run("check", dir);
  assert.equal(c.status, 0, c.stderr);
  const a = run("apply", dir);
  assert.equal(a.status, 0, a.stderr);
  const again = run("check", dir);
  assert.equal(again.status, 1);
  assert.equal(again.stderr.trim(), "already patched");
  assert.equal(run("apply", dir).status, 1);
  const engine = read(dir, "lib/engine.mjs");
  assert.ok(engine.includes("const shq = (s) => `'${String(s).replace(/'/g, `'\\\\''`)}'`;"));
  assert.ok(engine.includes("const graphifyCmd = () => shq(expandHome(cfg.graphify.script));"));
  assert.equal(engine.split("${graphifyCmd()} ${worktree}").length - 1, 2);
  assert.equal(engine.split("${cfg.graphify.script} ${worktree}").length - 1, 0);
  // The nudge keeps the configured path as it is (decided on the card).
  assert.ok(engine.includes("fill(prompts.nudgeGraphify || \"\", { script: cfg.graphify.script, worktree: s.worktree })"));
  assert.ok(read(dir, "test/stages.test.mjs").includes("assert.match(p, /'\\/[^']*graphify-card\\.sh' /);"));
});

test("prompts carry the double-quoted slot-run path", (t) => {
  const dir = copy(t);
  assert.equal(run("apply", dir).status, 0);
  for (const f of PROMPTS) {
    const s = read(dir, f);
    assert.ok(s.includes(`${SLOT_RUN} <command>`), `${f} carries ${SLOT_RUN} <command>`);
    assert.ok(!s.includes("~/OpenBot/scripts/slot-run.sh"), `${f} still names the old path`);
  }
});

test("config.json changes only graphify.script", (t) => {
  const dir = copy(t);
  const before = read(dir, "config.json");
  assert.equal(run("apply", dir).status, 0);
  const after = read(dir, "config.json");
  const want = JSON.parse(before);
  want.graphify.script = "~/Library/Application Support/Cherry Flow/dispatcher/bin/graphify-card.sh";
  assert.equal(JSON.stringify(JSON.parse(after)), JSON.stringify(want)); // same keys in the same order
  const a = before.split("\n"), b = after.split("\n");
  assert.equal(a.length, b.length);
  assert.deepEqual(a.map((l, i) => (l === b[i] ? null : i)).filter((i) => i !== null).map((i) => b[i]),
    [`    "script": "~/Library/Application Support/Cherry Flow/dispatcher/bin/graphify-card.sh"`]);
});

test("a missing file is named and nothing is written", (t) => {
  const dir = copy(t);
  rmSync(join(dir, "prompts/verifierRecheck.md"));
  const before = snapshot(dir);
  const a = run("apply", dir);
  assert.equal(a.status, 1);
  assert.match(a.stderr, /^prompts\/verifierRecheck\.md: missing file$/m);
  assert.deepEqual(snapshot(dir), before);
});
