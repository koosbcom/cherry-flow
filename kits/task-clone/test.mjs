import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { mkdirSync, mkdtempSync, readFileSync, readdirSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import test from "node:test";
import { fileURLToPath, pathToFileURL } from "node:url";

const fixture = readFileSync(new URL("./fixtures/engine.mjs", import.meta.url), "utf8");
const patch = fileURLToPath(new URL("./patch-engine.mjs", import.meta.url));

function setup(t, source = fixture) {
  const root = mkdtempSync(join(tmpdir(), "task-clone-"));
  t.after(() => rmSync(root, { recursive: true, force: true }));
  const lib = join(root, "lib");
  mkdirSync(lib);
  const engine = join(lib, "engine.mjs");
  writeFileSync(engine, source);
  return { root, engine, run: (mode) => spawnSync(process.execPath, [patch, mode, engine], { encoding: "utf8" }) };
}

async function dispatcher(t, { stage = false, dryRun = false } = {}) {
  const kit = setup(t);
  const result = kit.run("apply");
  assert.equal(result.status, 0, result.stderr);
  const { makeEngine } = await import(pathToFileURL(kit.engine));
  const { root } = kit;
  const home = process.env.HOME;
  process.env.HOME = root;
  t.after(() => {
    if (home === undefined) delete process.env.HOME;
    else process.env.HOME = home;
  });

  const cli = join(root, "Library/Application Support/Cherry Flow/bin/cherry-flow");
  mkdirSync(dirname(cli), { recursive: true });
  writeFileSync(cli, `#!${process.execPath}
const fs = require("node:fs");
const args = process.argv.slice(2);
fs.appendFileSync(${JSON.stringify(join(root, "calls"))}, JSON.stringify(args) + "\\n");
const command = args[1];
const settings = JSON.parse(fs.readFileSync(${JSON.stringify(join(root, "settings"))}));
const failed = settings.fail && command === "create";
console.log(JSON.stringify(command === "create"
  ? { status: failed ? "failed" : "created", path: failed ? null : "/clones/task with spaces", issues: failed ? ["No access", "Clone failed"] : [], read: {} }
  : { results: [], note: settings.note ?? null }));
process.exitCode = failed ? 1 : 0;
`, { mode: 0o755 });
  const settings = (value) => writeFileSync(join(root, "settings"), JSON.stringify(value));
  settings({});
  const rawCalls = () => (readFileSync(join(root, "calls"), "utf8").match(/[^\n]+/g) || []).map((line) => JSON.parse(line))
    // sweep.test.mjs covers the sweep.
    .filter((args) => args[1] !== "sweep");
  const calls = () => rawCalls().map((args) => {
    if (args[1] !== "create") return args;
    assert.equal(args[6], "--run");
    assert.match(args[7], /^[0-9a-f-]{36}$/);
    return [...args.slice(0, 6), ...args.slice(8)];
  });
  writeFileSync(join(root, "calls"), "");
  const starts = [], sends = [], comments = [];
  const card = { id: "card", shortLink: "CF-99999", name: "[Example] Build", desc: `Repo: example/widget · Path: src/${stage ? "\nStage: local" : ""}` };
  const state = { cards: {} };
  const repo = { t3Project: "empty-workspace-project", baseBranch: "main", localPath: "/legacy" };
  let reply = "", ci = "pass", rejectComment;
  const engine = makeEngine({
    cfg: { dryRun, repos: { "example/widget": repo }, lists: { building: "Building", verifying: "Verifying" }, maxCiFixes: 3, maxSendBacks: 3 },
    state, log: () => {},
    prompts: { builder: "{{clone_path}}|{{read_paths}}", stage: "{{clone_path}}|{{read_paths}}",
      verifier: "{{clone_path}}|{{read_paths}}", findings: "Review: {{findings}}", ciFix: "Fix CI" },
    trello: { comment: async (_, note) => {
      if (rejectComment?.test(note)) throw new Error("Comment failed");
      comments.push(note);
    } },
    t3: {
      start: async (args) => { starts.push({ args, calls: calls() }); return `thread-${starts.length}`; },
      send: async (thread, prompt) => { sends.push({ thread, prompt, calls: calls() }); },
      status: async () => ({ state: "idle" }),
      read: async () => reply,
      settle: async () => {},
    },
    gh: { pr: async () => ({ headRefOid: "abc123" }), checks: async () => ci },
  });
  return { card, state, settings, calls, starts, sends, comments, reply: (value) => { reply = value; },
    ci: (value) => { ci = value; }, rejectComment: (value) => { rejectComment = value; }, tick: () => engine.tick(card) };
}

const create = ["clone", "create", "--card", "CF-99999", "--repo", "example/widget"];
const remove = ["clone", "remove", "--card", "CF-99999"];
const pr = "RESULT: PR https://github.com/example/widget/pull/5";

test("builder creates before T3 starts and removes while the PR is open", async (t) => {
  const run = await dispatcher(t);
  await run.tick();
  assert.deepEqual(run.starts[0].calls, [create]);
  assert.equal(run.starts[0].args.prompt, "/clones/task with spaces|");
  assert.equal(run.starts[0].args.worktree, null);
  assert.equal(run.starts[0].args.project, "empty-workspace-project");
  assert.equal(run.state.cards.card.clone.path, "/clones/task with spaces");
  run.reply(pr);
  await run.tick();
  assert.deepEqual(run.calls(), [create, remove]);
  assert.equal(run.state.cards.card.phase, "ci");
});

test("verifier and correction each create a clone, and each result removes it", async (t) => {
  const run = await dispatcher(t);
  await run.tick();
  run.reply(pr);
  await run.tick();
  await run.tick();
  assert.deepEqual(run.starts[1].calls, [create, remove, create]);
  assert.equal(run.starts[1].args.prompt, "/clones/task with spaces|");
  assert.equal(run.starts[1].args.worktree, null);
  run.reply("VERDICT: FAIL");
  await run.tick();
  assert.deepEqual(run.sends[0].calls, [create, remove, create, remove, create]);
  assert.match(run.sends[0].prompt, /Fix the test/);
  run.reply(pr);
  await run.tick();
  assert.deepEqual(run.calls(), [create, remove, create, remove, create, remove]);
});

test("stage removes before approval and posts a retention note once", async (t) => {
  const run = await dispatcher(t, { stage: true });
  run.settings({ note: "Kept because work was unsent." });
  await run.tick();
  assert.deepEqual(run.starts[0].calls, [create]);
  assert.equal(run.starts[0].args.prompt, "/clones/task with spaces|");
  assert.equal(run.starts[0].args.worktree, null);
  run.reply("RESULT: STAGE READY");
  run.rejectComment(/Sergio ask/);
  await assert.rejects(run.tick(), /Comment failed/);
  assert.equal(run.state.cards.card.phase, "building");
  run.rejectComment(null);
  await run.tick();
  assert.equal(run.state.cards.card.phase, "asking");
  assert.deepEqual(run.calls(), [create, remove]);
  assert.equal(run.comments.filter((note) => note.includes("work was unsent")).length, 1);
});

test("failed create reports CLI issues and retries on the next tick", async (t) => {
  const run = await dispatcher(t);
  run.settings({ fail: true });
  await run.tick();
  assert.deepEqual(run.calls(), [create]);
  assert.equal(run.starts.length, 0);
  assert.match(run.comments.join("\n"), /No access[\s\S]*Clone failed/);
  run.settings({});
  await run.tick();
  assert.deepEqual(run.starts[0].calls, [create, create]);
});

test("failed correction create retries before the existing builder receives work", async (t) => {
  const run = await dispatcher(t);
  await run.tick();
  run.reply(pr);
  await run.tick();
  run.ci("fail");
  run.settings({ fail: true });
  await run.tick();
  assert.equal(run.sends.length, 0);
  run.settings({});
  await run.tick();
  assert.deepEqual(run.sends[0].calls, [create, remove, create, create]);
  assert.equal(run.sends[0].thread, "thread-1");
});

test("verifier waits on failed create, then removes its clone after PASS", async (t) => {
  const run = await dispatcher(t);
  await run.tick();
  run.reply(pr);
  await run.tick();
  run.settings({ fail: true });
  await run.tick();
  assert.equal(run.starts.length, 1);
  assert.equal(run.state.cards.card.phase, "ci");
  run.settings({});
  await run.tick();
  assert.deepEqual(run.starts[1].calls, [create, remove, create, create]);
  run.reply("VERDICT: PASS");
  await run.tick();
  assert.deepEqual(run.calls(), [create, remove, create, create, remove]);
  assert.equal(run.state.cards.card.phase, "approval");
});

test("dry run does not call the clone CLI or start a thread", async (t) => {
  const run = await dispatcher(t, { dryRun: true });
  await run.tick();
  assert.deepEqual(run.calls(), []);
  assert.deepEqual(run.starts, []);
  assert.deepEqual(run.state.cards, {});
});

test("check and apply both reject changed anchors without writing", (t) => {
  const source = fixture.replace("const r = parseResult(reply);", "const r = parseResult(reply.trim());");
  const kit = setup(t, source);
  for (const mode of ["check", "apply"]) {
    const result = kit.run(mode);
    assert.equal(result.status, 1);
    assert.match(result.stderr, /anchor/i);
    assert.equal(readFileSync(kit.engine, "utf8"), source);
    assert.deepEqual(readdirSync(dirname(kit.engine)), ["engine.mjs"]);
  }
});

test("check is read-only and apply is idempotent with a copy of the original", (t) => {
  const kit = setup(t);
  const check = kit.run("check");
  assert.equal(check.status, 0, check.stderr);
  assert.deepEqual(readdirSync(dirname(kit.engine)), ["engine.mjs"]);
  const first = kit.run("apply");
  assert.equal(first.status, 0, first.stderr);
  const patched = readFileSync(kit.engine, "utf8");
  assert.notEqual(patched, fixture);
  assert.equal(readFileSync(kit.engine + ".before-task-clone", "utf8"), fixture);
  const second = kit.run("apply");
  assert.equal(second.status, 0, second.stderr);
  assert.equal(readFileSync(kit.engine, "utf8"), patched);
  assert.equal(readFileSync(kit.engine + ".before-task-clone", "utf8"), fixture);
});
