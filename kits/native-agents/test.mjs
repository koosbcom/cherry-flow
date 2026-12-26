import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { cpSync, mkdtempSync, readFileSync, readdirSync, rmSync, statSync, writeFileSync } from "node:fs";
import { homedir, tmpdir } from "node:os";
import { join } from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";
import { test } from "node:test";

const patch = fileURLToPath(new URL("patch-dispatcher.mjs", import.meta.url));
const fixture = fileURLToPath(new URL("fixtures", import.meta.url));
const runPatch = (mode, dir) => execFileSync(process.execPath, [patch, mode, dir], { stdio: "pipe" });
function snapshot(dir) {
  return Object.fromEntries(readdirSync(dir, { withFileTypes: true }).flatMap((entry) => {
    const path = join(dir, entry.name);
    return entry.isDirectory() ? Object.entries(snapshot(path)) : [[path, readFileSync(path, "utf8")]];
  }));
}

function setup(t) {
  const dir = mkdtempSync(join(tmpdir(), "native-agents-"));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  cpSync(fixture, dir, { recursive: true });
  return dir;
}

test("check refuses a missing anchor without writing and apply is idempotent", (t) => {
  const dir = setup(t);
  const original = snapshot(dir);
  runPatch("check", dir);
  assert.deepEqual(snapshot(dir), original);
  runPatch("apply", dir);
  const applied = snapshot(dir);
  for (const file of ["dispatcher.mjs", "lib/overrides.mjs", "lib/providers.mjs", "lib/engine.mjs"]) {
    const path = join(dir, file);
    assert.notEqual(applied[path], original[path]);
    assert.equal(applied[path + ".before-native-agents"], original[path]);
  }
  runPatch("apply", dir);
  assert.deepEqual(snapshot(dir), applied);

  const broken = setup(t);
  writeFileSync(join(broken, "lib/engine.mjs"), "// changed locally\n");
  const before = snapshot(broken);
  for (const mode of ["check", "apply"]) {
    assert.throws(() => runPatch(mode, broken), { status: 1 });
    assert.deepEqual(snapshot(broken), before);
  }
});

test("apply upgrades the adapter an earlier kit installed and refuses any other", (t) => {
  const dir = setup(t);
  runPatch("apply", dir);
  const adapter = join(dir, "lib/agents.mjs");
  const current = readFileSync(adapter, "utf8");
  const earlier = current
    .replace("import { mkdir, mkdtemp,", "import { mkdtemp,")
    .replace(/      \/\/ A project without task clones[^\n]*\n      if \(clone == null\)[^\n]*\n/, "");
  writeFileSync(adapter, earlier);
  runPatch("check", dir);
  assert.equal(readFileSync(adapter, "utf8"), earlier);
  runPatch("apply", dir);
  assert.equal(readFileSync(adapter, "utf8"), current);
  writeFileSync(adapter, current + "// edited by hand\n");
  assert.throws(() => runPatch("apply", dir), /already exists with different contents/);
});

test("S2 a sole provider can review, and an available second provider keeps review independent", async (t) => {
  const dir = setup(t);
  runPatch("apply", dir);
  const { makeProviders } = await import(pathToFileURL(join(dir, "lib/providers.mjs")));
  const codex = { provider: "codex", model: "garden-codex" };
  const claude = { provider: "claudeAgent", model: "garden-claude" };
  const providers = makeProviders({ cfg: { fallback: {} }, state: {}, now: Date.now });
  const s = { authors: ["codex"] };
  assert.deepEqual(await providers.reviewer(s, { builder: codex, verifier: codex }), codex);
  assert.deepEqual(await providers.reviewer(s, { verifier: codex, fallbacks: { verifier: [codex] } }), codex);
  assert.deepEqual(await providers.reviewer(s, {
    builder: codex, verifier: codex, fallbacks: { verifier: [claude] },
  }), claude);
});

test("S2 one connected provider keeps its Settings picks through dispatcher overrides", async (t) => {
  const dir = setup(t);
  runPatch("apply", dir);
  const { mergeOverrides, settingsFor, cardRc } = await import(pathToFileURL(join(dir, "lib/overrides.mjs")));
  const { makeProviders } = await import(pathToFileURL(join(dir, "lib/providers.mjs")));
  const repo = "example/garden";
  const codex = { provider: "codex", model: "garden-codex" };
  const claude = { provider: "claudeAgent", model: "garden-claude" };
  const base = { repos: { [repo]: { builder: claude, verifier: codex } }, fallback: {} };
  const overrides = { models: { builder: claude, verifier: claude } };

  const cfg = mergeOverrides(base, { ...overrides, connectedProviders: ["claudeAgent"] });
  cfg.configJson = { fallback: { verifier: [codex] } };
  const rc = cardRc(cfg, repo, settingsFor(cfg, repo));
  const providers = makeProviders({ cfg, state: {}, now: Date.now });
  assert.equal(rc.verifier.provider, "claudeAgent");
  assert.deepEqual(await providers.reviewer({ repo, authors: ["claudeAgent"] }, rc), claude);

  const multiple = mergeOverrides(base, { ...overrides, connectedProviders: ["claudeAgent", "codex"] });
  assert.equal(settingsFor(multiple, repo).verifier.provider, "codex");
});

test("S4 one quota comment across ticks, then launch as soon as a builder is available", async (t) => {
  const dir = setup(t);
  runPatch("apply", dir);
  const { makeEngine } = await import(pathToFileURL(join(dir, "lib/engine.mjs")));
  const resetAt = "2030-01-01T12:00:00.000Z";
  let now = Date.parse(resetAt) - 30_000;
  const comments = [], starts = [];
  const state = { cards: {} };
  const clone = { path: join(dir, "task clone") };
  const t3 = {
    limits: async () => [
      { provider: "antigravity", resetAt: "2030-01-01T11:59:55.000Z" },
      { provider: "codex", resetAt },
      { provider: "claudeAgent", resetAt: "2030-01-01T13:00:00.000Z" },
    ],
    start: async (args) => { starts.push(args); return "cf-example"; },
  };
  const trello = { ready: [{ id: "card", shortLink: "CF-1", clone }], comment: async (message) => comments.push(message) };
  const cfg = { repo: { t3Project: "legacy-garden-id", builder: { provider: "claudeAgent" },
    fallbacks: { builder: [{ provider: "codex" }] } } };
  const tick = () => makeEngine({ cfg, state, t3, trello, now: () => now }).tick();
  await tick();
  await tick();
  assert.deepEqual(comments, [`Waiting for quota until ${resetAt}`]);
  assert.deepEqual(starts, []);
  assert.deepEqual(state.cards, {});

  now = Date.parse(resetAt) + 1;
  await tick();
  assert.equal(starts.length, 1);
  assert.equal(starts[0].provider, "codex");
  assert.equal(starts[0].clone, clone);
  assert.equal(starts[0].workspaceProject, "Garden Office");
  assert.equal(state.cards.card.builder, "cf-example");
  assert.deepEqual(comments, [`Waiting for quota until ${resetAt}`, "Builder started: thread cf-example"]);
});

test("corrections pass the new task clone directory on to the agent", async (t) => {
  const dir = setup(t);
  runPatch("apply", dir);
  const { makeEngine } = await import(pathToFileURL(join(dir, "lib/engine.mjs")));
  const sent = [];
  const t3 = { send: async (...args) => sent.push(args) };
  const { sendTaskBuilder } = makeEngine({ cfg: {}, state: {}, t3 });
  const path = join(dir, "new clone");
  await sendTaskBuilder({ builder: "cf-example", cloneBuilder: true, clone: { path } }, "fix", "Add thyme");
  assert.deepEqual(sent, [["cf-example", "Add thyme", { cwd: path }]]);
});

test("S5 existing IDs use fake t3ctl and all starts use fake cherry-flow", async (t) => {
  const dir = setup(t);
  const { agentCli, routedAgents } = await import("./agents.mjs");
  const home = process.env.HOME;
  t.after(() => { process.env.HOME = home; });
  process.env.HOME = dir; // the adapter makes the project's workspace under the home folder
  const fake = (name, source) => {
    const path = join(dir, name);
    writeFileSync(path, `#!${process.execPath}\n${source}`, { mode: 0o700 });
    return path;
  };
  const bin = fake("cherry-flow", `
const [, , verb, cmd, ...args] = process.argv;
if (verb !== "agent") process.exit(1);
if (cmd === "new") {
  require("node:assert/strict").equal(args[args.indexOf("--cwd") + 1], args.find((arg) => arg.startsWith("--title=")).slice("--title=".length));
  require("node:assert/strict").equal(require("node:fs").readFileSync(args[args.indexOf("--prompt-file") + 1], "utf8"), "Plant thyme");
  // CherryAgent refuses a folder that is not there.
  if (!args.find((arg) => arg.startsWith("--title=")).endsWith("task clone")) require("node:assert/strict").ok(require("node:fs").statSync(args[args.indexOf("--cwd") + 1]).isDirectory());
}
console.log(JSON.stringify(({ new: {thread: "cf-new"}, status: {state: "idle"}, read: {text: "native reply"}, limits: [{id: "cf-new"}] })[cmd] ?? {args}));
`);
  const t3ctl = fake("t3ctl", `
const cmd = process.argv[2];
require("node:fs").appendFileSync(${JSON.stringify(join(dir, "legacy.log"))}, cmd + "\\n");
if (cmd === "limits") process.exit(1);
console.log(cmd === "read" ? "legacy reply" : JSON.stringify({state: "running"}));
`);
  const exec = (cmd, thread) => execFileSync(t3ctl, [cmd, thread], { encoding: "utf8", stdio: "pipe" }).trim();
  const legacy = {
    start: () => exec("new"), status: (id) => JSON.parse(exec("status", id)),
    read: (id) => exec("read", id), limits: () => exec("limits"),
  };
  const native = agentCli({ bin });
  const routed = routedAgents({ native, legacy });
  const s = { builder: "legacy-thread" };
  assert.deepEqual(await routed.status(s.builder), { state: "running" });
  assert.equal(await routed.read(s.builder), "legacy reply");
  const clone = { path: join(dir, "task clone") };
  const fallback = join(homedir(), "Library/Application Support/Cherry Flow/workspaces/Garden Office");
  for (const [title, checkout] of [[clone.path, clone], [fallback, undefined]]) {
    assert.equal(await routed.start({
      workspaceProject: "Garden Office", clone: checkout, title, prompt: "Plant thyme", provider: "codex",
    }), "cf-new");
  }
  assert.ok(statSync(fallback).isDirectory());
  assert.throws(() => statSync(clone.path), { code: "ENOENT" }, "a missing task clone is never replaced by an empty folder");
  assert.equal(await routed.read("cf-new"), "native reply");
  assert.deepEqual(await routed.status("cf-new"), { state: "idle" });
  assert.deepEqual(await routed.limits(), [{ id: "cf-new" }]);
  const withLegacyLimits = routedAgents({ native, legacy: { ...legacy, limits: () => [{ id: "legacy-thread" }] } });
  assert.deepEqual(await withLegacyLimits.limits(), [{ id: "cf-new" }, { id: "legacy-thread" }]);
  assert.deepEqual(await routed.switchTo("cf-new", { provider: "codex", effort: "high" }), {
    args: ["--thread", "cf-new", "--provider", "codex", "--effort=high"],
  });
  const sent = await routed.send("cf-new", "Plant thyme", { cwd: clone.path });
  assert.deepEqual(sent.args.slice(4), [`--cwd=${clone.path}`]);
  assert.equal(readFileSync(join(dir, "legacy.log"), "utf8"), "status\nread\nlimits\n");
});

// CF-597: CherryAgent lost a session (a power cut before its record was written).
const lost = () => new Error("agent session not found");
async function lostSessionEngine(t, { failure = lost } = {}) {
  const dir = setup(t);
  runPatch("apply", dir);
  const { makeEngine } = await import(pathToFileURL(join(dir, "lib/engine.mjs")));
  const gone = new Set(), starts = [], comments = [], events = [];
  let next = 0;
  const t3 = {
    start: async (args) => { starts.push(args); return `cf-session-${++next}`; },
    status: async (id) => { if (gone.has(id)) throw failure(); return { state: "running" }; },
    read: async () => "VERDICT: PASS",
  };
  const codex = { provider: "codex", model: "garden-codex" };
  const claude = { provider: "claudeAgent", model: "garden-claude" };
  const cfg = { repo: { builder: claude, verifier: codex, decider: claude }, configJson: {} };
  const state = { cards: {} };
  const engine = makeEngine({ cfg, state, t3, trello: { comment: async (text) => comments.push(text) }, log: (o) => events.push(o) });
  const card = { id: "card", shortLink: "CF-9" };
  const s = state.cards.card = { shortLink: "CF-9", repo: "example/garden", head: "abc1234", reviews: 2, decisions: 0 };
  return { dir, engine, card, s, gone, starts, comments, events, t3 };
}

test("CF-597 AC1 a lost verifier session is replaced on the same commit without a new round or Needs you", async (t) => {
  const f = await lostSessionEngine(t);
  await f.engine.review(f.card, f.s, { verifier: { provider: "codex", model: "garden-codex" } }, "Review abc1234.");
  assert.equal(f.s.verifier, "cf-session-1");
  f.gone.add("cf-session-1");
  await f.engine.steps.verifying(f.card, f.s);
  assert.equal(f.starts.length, 2);
  assert.deepEqual(f.starts[1], f.starts[0], "same prompt, commit and reviewer");
  assert.equal(f.s.verifier, "cf-session-2");
  assert.equal(f.s.phase, "verifying");
  assert.equal(f.s.reviews, 2, "the review round does not move");
  assert.equal(f.s.verifiedHead, "abc1234");
  assert.ok(!f.comments.some((text) => text.startsWith("Sergio ask")));
  assert.deepEqual(f.events.filter((e) => e.lost), [{
    card: "CF-9", note: "verifier session not found; started a new one", role: "verifier", lost: "cf-session-1", thread: "cf-session-2",
  }]);
  await f.engine.steps.verifying(f.card, f.s); // the new session works as any other
  assert.equal(f.starts.length, 2);
});

test("CF-597 AC2 a lost decider session is replaced with the same question", async (t) => {
  const f = await lostSessionEngine(t);
  const resume = { to: "building" };
  await f.engine.decide(f.card, f.s, "Builder asks: thyme or basil?", resume, "question", "F1 open");
  assert.equal(f.s.decision.thread, "cf-session-1");
  assert.equal(f.s.decisions, 1);
  f.gone.add("cf-session-1");
  await f.engine.steps.deciding(f.card, f.s);
  assert.equal(f.starts.length, 2);
  assert.deepEqual(f.starts[1], f.starts[0]);
  assert.deepEqual(f.s.decision, { thread: "cf-session-2", ask: "Builder asks: thyme or basil?", resume, kind: "question", findings: "F1 open" });
  assert.equal(f.s.decisions, 1, "the same question does not use up another decision");
  assert.equal(f.s.phase, "deciding");
  assert.ok(!f.comments.some((text) => text.startsWith("Sergio ask")));
  assert.deepEqual(f.events.filter((e) => e.lost), [{
    card: "CF-9", note: "decider session not found; started a new one", role: "decider", lost: "cf-session-1", thread: "cf-session-2",
  }]);
});

test("CF-597 AC3 a replacement that is lost too fails as before, without a second replacement", async (t) => {
  const f = await lostSessionEngine(t);
  await f.engine.review(f.card, f.s, { verifier: { provider: "codex", model: "garden-codex" } }, "Review abc1234.");
  f.gone.add("cf-session-1");
  await f.engine.steps.verifying(f.card, f.s);
  f.gone.add("cf-session-2");
  // The error reaches the tick, which counts it and stops the card in Needs you after cfg.maxErrors, as today.
  await assert.rejects(f.engine.steps.verifying(f.card, f.s), /agent session not found/);
  await assert.rejects(f.engine.steps.verifying(f.card, f.s), /agent session not found/);
  assert.equal(f.starts.length, 2);

  await f.engine.decide(f.card, f.s, "Builder asks: water daily?", { to: "building" });
  f.gone.add("cf-session-3");
  await f.engine.steps.deciding(f.card, f.s);
  f.gone.add("cf-session-4");
  await assert.rejects(f.engine.steps.deciding(f.card, f.s), /agent session not found/);
  assert.equal(f.starts.length, 4);
  assert.equal(f.s.decisions, 1);
});

test("CF-597 AC4 other agent errors keep failing as before, without a new session", async (t) => {
  for (const message of ["agent unavailable", "not logged in", "usage limit reached", "connection refused"]) {
    const f = await lostSessionEngine(t, { failure: () => new Error(message) });
    await f.engine.review(f.card, f.s, { verifier: { provider: "codex", model: "garden-codex" } }, "Review abc1234.");
    await f.engine.decide(f.card, f.s, "Builder asks: thyme?", { to: "building" });
    f.gone.add("cf-session-1").add("cf-session-2");
    f.s.phase = "verifying";
    await assert.rejects(f.engine.steps.verifying(f.card, f.s), new RegExp(message));
    await assert.rejects(f.engine.steps.deciding(f.card, f.s), new RegExp(message));
    assert.equal(f.starts.length, 2);
    assert.deepEqual(f.events.filter((e) => e.lost), []);
  }
});

test("CF-597 AC5 a lost builder session keeps failing as before", async (t) => {
  const f = await lostSessionEngine(t);
  const { makeEngine } = await import(pathToFileURL(join(f.dir, "lib/engine.mjs")));
  const card = { id: "card", shortLink: "CF-9" };
  const state = { cards: { card: { shortLink: "CF-9", builder: "cf-builder" } } };
  f.gone.add("cf-builder");
  const t3 = { ...f.t3, limits: async () => [] };
  const engine = makeEngine({ cfg: { repo: {} }, state, t3, trello: { ready: [], building: [card] } });
  await assert.rejects(engine.tick(), /agent session not found/);
  assert.equal(state.cards.card.builder, "cf-builder");
  assert.deepEqual(f.starts, []);
});

test("CF-597 AC6 apply upgrades a dispatcher with today's kit, and applying again changes nothing", async (t) => {
  const { run, patches, lostSessionEngine: added } = await import("./patch-dispatcher.mjs");
  const dir = setup(t);
  const original = snapshot(dir);
  run(["apply", dir], patches.map(([file, edits]) => [file, edits.filter((edit) => !added.includes(edit))]));
  const today = snapshot(dir);
  assert.ok(!today[join(dir, "lib/engine.mjs")].includes("liveSession"));
  runPatch("check", dir);
  assert.deepEqual(snapshot(dir), today);
  runPatch("apply", dir);
  const upgraded = snapshot(dir);
  const engine = join(dir, "lib/engine.mjs");
  assert.ok(upgraded[engine].includes("async function liveSession(card, s, role, thread)"));
  assert.equal(upgraded[engine + ".before-native-agents"], original[engine], "the backup keeps the file from before any kit");
  for (const file of ["dispatcher.mjs", "lib/overrides.mjs", "lib/providers.mjs"]) {
    assert.equal(upgraded[join(dir, file)], today[join(dir, file)]);
  }
  runPatch("apply", dir);
  assert.deepEqual(snapshot(dir), upgraded);
  // A file someone changed by hand, with no part of the kit in it, still refuses a backup that differs.
  const other = setup(t);
  writeFileSync(join(other, "lib/engine.mjs.before-native-agents"), "// another backup\n");
  assert.throws(() => runPatch("apply", other), /existing backup differs/);
});
