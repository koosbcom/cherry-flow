import assert from "node:assert/strict";
import { createHash } from "node:crypto";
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
  // The adapter before CF-638 made a workspace a Git root for full access, and the one before it made no workspace.
  const previous = current
    .replace("import { mkdir, mkdtemp, realpath, rm,", "import { mkdir, mkdtemp, rm,")
    .replace(/async function gitRoot\(dir\) \{\n(?:.*\n)*?\}\n\n/, "")
    .replace(/      if \(clone == null\) \{\n        (await mkdir\(cwd, \{ recursive: true \}\);)\n(?:        .*\n)*      \}\n/, "      if (clone == null) $1\n");
  assert.equal(createHash("sha256").update(previous).digest("hex"), "3b1863ebe2bfc7a9b88b1bbf07e0fd8d8a2ac669455b4eeeb7d3aae51e470608");
  const earliest = previous
    .replace("import { mkdir, mkdtemp,", "import { mkdtemp,")
    .replace(/      \/\/ A project without task clones[^\n]*\n      if \(clone == null\)[^\n]*\n/, "");
  for (const earlier of [previous, earliest]) {
    writeFileSync(adapter, earlier);
    runPatch("check", dir);
    assert.equal(readFileSync(adapter, "utf8"), earlier);
    runPatch("apply", dir);
    assert.equal(readFileSync(adapter, "utf8"), current);
  }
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

test("a project added in the app runs as many cards at once as Settings says, up to 20", async (t) => {
  const dir = setup(t);
  const base = { wip: { orchard: 7 }, repos: {} };
  const wip = async (value) => {
    const { mergeOverrides } = await import(pathToFileURL(join(dir, "lib/overrides.mjs")) + "?" + Math.random());
    return mergeOverrides(base, { added: { businesses: { garden: 2 } }, wip: { garden: value } }).wip;
  };
  assert.deepEqual(await wip(7), { orchard: 7, garden: 2 });
  runPatch("apply", dir);
  assert.deepEqual(await wip(7), { orchard: 7, garden: 7 });
  assert.deepEqual(await wip(20), { orchard: 7, garden: 20 });
  for (const refused of [0, 21]) assert.deepEqual(await wip(refused), { orchard: 7, garden: 2 });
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
const codexPick = { provider: "codex", model: "garden-codex" };
const claudePick = { provider: "claudeAgent", model: "garden-claude" };
async function lostSessionEngine(t, { failure = lost, dir = undefined, state = undefined, repo = {} } = {}) {
  if (!dir) { dir = setup(t); runPatch("apply", dir); }
  const { makeEngine } = await import(pathToFileURL(join(dir, "lib/engine.mjs")));
  const f = { dir, gone: new Set(), starts: [], comments: [], events: [], saved: [], sent: [], settled: [], failStart: null, failComment: null };
  let next = 0;
  f.t3 = {
    start: async (args) => {
      if (f.failStart) throw f.failStart;
      f.starts.push(args); return `cf-session-${++next}`;
    },
    status: async (id) => { if (f.gone.has(id)) throw failure(); return { state: f.idle?.has(id) ? "idle" : "running" }; },
    read: async (id) => f.replies?.[id] ?? "VERDICT: PASS",
    send: async (id, text) => { f.sent.push({ id, text }); },
    settle: async (id) => { f.settled.push(id); },
    limits: async () => [],
  };
  f.cfg = { repo: { builder: claudePick, verifier: codexPick, decider: claudePick, ...repo }, configJson: {}, maxDecisions: 2 };
  f.state = state ?? { cards: { card: { shortLink: "CF-9", repo: "example/garden", head: "abc1234", reviews: 2, decisions: 0 } } };
  // say() passes the text alone; the decider's decision comment passes the card id first, as the real engine does.
  const trello = { comment: async (...args) => { const text = args.at(-1); if (f.failComment?.test(text)) throw new Error("Trello is down"); f.comments.push(text); } };
  f.make = () => makeEngine({ cfg: f.cfg, state: f.state, t3: f.t3, trello, log: (o) => f.events.push(o),
    save: () => f.saved.push(JSON.parse(JSON.stringify(f.state))) });
  f.engine = f.make();
  f.card = { id: "card", shortLink: "CF-9" };
  f.s = f.state.cards.card;
  f.swaps = () => f.events.filter((e) => e.lost);
  return f;
}

test("CF-597 AC1 a lost verifier session is replaced on the same commit without a new round or Needs you", async (t) => {
  const f = await lostSessionEngine(t);
  await f.engine.review(f.card, f.s, { verifier: codexPick }, "Review abc1234.");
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
  assert.deepEqual(f.swaps(), [
    { card: "CF-9", note: "verifier session not found; replacing it", role: "verifier", lost: "cf-session-1", commit: "abc1234", round: 2 },
    { card: "CF-9", note: "verifier session not found; started a new one", role: "verifier", lost: "cf-session-1", thread: "cf-session-2" },
  ]);
  await f.engine.steps.verifying(f.card, f.s); // the new session works as any other
  assert.equal(f.starts.length, 2);
});

test("CF-597 AC1 a verifier started before the kit update restarts from CI in the same round and scope", async (t) => {
  const f = await lostSessionEngine(t, { repo: { converge: true } });
  // Round 2 rechecked abc1234 against 9f00000 and is still running; the old kit saved no launch.
  Object.assign(f.s, { phase: "verifying", verifier: "cf-legacy", verifiedHead: "abc1234", confirmRun: false,
    clone: { path: "/clones/old" }, ledger: [{ id: "F1", status: "open" }] });
  f.gone.add("cf-legacy");
  await f.engine.steps.verifying(f.card, f.s);
  assert.equal(f.s.phase, "ci");
  assert.equal(f.s.verifier, undefined);
  assert.deepEqual(f.s.removedClones, [{ path: "/clones/old" }]);
  assert.deepEqual(f.saved.at(-1).cards.card.sessionSwaps, {
    verifier: { step: "verifier", commit: "abc1234", round: 2, oldSessionId: "cf-legacy", newSessionId: null },
  });
  await f.engine.steps.ci(f.card, f.s);
  assert.equal(f.starts.length, 1);
  assert.match(f.starts[0].prompt, /Review abc1234/);
  assert.doesNotMatch(f.starts[0].prompt, /no new findings are allowed/, "a recheck is not turned into a confirm run");
  assert.match(f.starts[0].prompt, /since the previous review/);
  assert.equal(f.s.verifier, "cf-session-1");
  assert.equal(f.s.reviews, 2);
  assert.equal(f.s.confirmRun, false);
  assert.deepEqual(f.s.sessionSwaps.verifier, { step: "verifier", commit: "abc1234", round: 2, oldSessionId: "cf-legacy", newSessionId: "cf-session-1" });
  f.gone.add("cf-session-1");
  await assert.rejects(f.engine.steps.verifying(f.card, f.s), /agent session not found/);
  assert.equal(f.starts.length, 1);
});

test("CF-597 AC1 a lost scoped verifier is replaced with the same launch", async (t) => {
  const f = await lostSessionEngine(t);
  f.s.pi34 = true;
  await f.engine.scopedReview(f.card, f.s, {}, "claudeAgent", "Review abc1234 for both cards.");
  f.gone.add("cf-session-1");
  assert.equal(await f.engine.pi34Gate(f.card, f.s), true);
  assert.deepEqual(f.starts[1], f.starts[0]);
  assert.equal(f.s.verifier, "cf-session-2");
  assert.equal(f.s.verifiedHead, "abc1234");
  assert.equal(f.s.phase, "verifying");
  f.gone.add("cf-session-2");
  await assert.rejects(f.engine.pi34Gate(f.card, f.s), /agent session not found/);
  // A scoped review started before the kit update has no launch to repeat: the scoped gate starts it again.
  const legacy = await lostSessionEngine(t);
  Object.assign(legacy.s, { pi34: true, pi34Attempted: true, pi34Route: { provider: "claudeAgent" },
    phase: "verifying", verifier: "cf-legacy", verifiedHead: "abc1234" });
  legacy.gone.add("cf-legacy");
  assert.equal(await legacy.engine.pi34Gate(legacy.card, legacy.s), true);
  assert.equal(legacy.s.phase, "ci");
  assert.equal(legacy.s.verifier, undefined);
  assert.equal(legacy.s.pi34Attempted, undefined);
  assert.equal(legacy.s.pi34Route, undefined);
  await legacy.engine.scopedReview(legacy.card, legacy.s, {}, "claudeAgent", "Review abc1234 for both cards.");
  assert.equal(legacy.s.verifier, "cf-session-1");
  assert.equal(legacy.s.verifiedHead, "abc1234");
  assert.deepEqual(legacy.s.sessionSwaps.verifier, { step: "verifier", commit: "abc1234", round: 2, oldSessionId: "cf-legacy", newSessionId: "cf-session-1" });
  legacy.gone.add("cf-session-1");
  await assert.rejects(legacy.engine.pi34Gate(legacy.card, legacy.s), /agent session not found/);
  assert.equal(legacy.starts.length, 1);
});

test("CF-597 AC1 a legacy verifier whose PR moved gets a normal review of the new commit", async (t) => {
  const f = await lostSessionEngine(t, { repo: { converge: true } });
  Object.assign(f.s, { phase: "verifying", verifier: "cf-legacy", verifiedHead: "abc1234", confirmRun: true,
    ledger: [{ id: "F1", status: "open" }] });
  f.gone.add("cf-legacy");
  await f.engine.steps.verifying(f.card, f.s);
  f.s.head = "def5678"; // the builder pushed while the session was lost
  await f.engine.steps.ci(f.card, f.s);
  assert.match(f.starts[0].prompt, /between abc1234 and def5678/);
  assert.equal(f.s.verifiedHead, "def5678");
  assert.equal(f.s.reviews, 2);
});

test("CF-597 (a) a verifier running when the kit is updated gets exactly one new session, same commit and round", async (t) => {
  const f = await lostSessionEngine(t);
  Object.assign(f.s, { phase: "verifying", verifier: "cf-legacy", verifiedHead: "abc1234" }); // no verifierStart
  f.gone.add("cf-legacy");
  await f.engine.steps.verifying(f.card, f.s);
  await f.engine.steps.ci(f.card, f.s);
  assert.equal(f.starts.length, 1);
  assert.equal(f.s.phase, "verifying");
  assert.equal(f.s.verifier, "cf-session-1");
  assert.deepEqual([f.s.verifiedHead, f.s.reviews], ["abc1234", 2]);
  assert.deepEqual([f.s.verifierStart.commit, f.s.verifierStart.round], ["abc1234", 2]);
  assert.ok(!f.comments.some((text) => text.startsWith("Sergio ask")));
  await f.engine.steps.verifying(f.card, f.s);
  assert.equal(f.starts.length, 1);
});

test("CF-597 (b) the scoped review's session checks go through the swap path: exactly one new session", async (t) => {
  const f = await lostSessionEngine(t);
  Object.assign(f.s, { pi34: true, rearm: true });
  await f.engine.scopedReview(f.card, f.s, {}, "claudeAgent", "Review abc1234 for both cards.");
  f.s.phase = "building"; // the rearm check reads the earlier scoped verifier
  f.gone.add("cf-session-1");
  assert.equal(await f.engine.pi34Gate(f.card, f.s), true);
  assert.equal(f.starts.length, 2);
  assert.deepEqual(f.starts[1], f.starts[0]);
  f.gone.add("cf-session-2");
  await assert.rejects(f.engine.pi34Gate(f.card, f.s), /agent session not found/);
  assert.equal(f.starts.length, 2);
});

test("CF-597 (c) a new commit during a legacy recovery gets its own single swap", async (t) => {
  const f = await lostSessionEngine(t);
  Object.assign(f.s, { phase: "verifying", verifier: "cf-legacy", verifiedHead: "abc1234" });
  f.gone.add("cf-legacy");
  await f.engine.steps.verifying(f.card, f.s);
  f.s.head = "def5678"; // pushed before CI started the replacement
  await f.engine.steps.ci(f.card, f.s);
  assert.equal(f.s.sessionSwaps.verifier, undefined, "the old commit's record is removed");
  assert.equal(f.s.verifiedHead, "def5678");
  f.gone.add("cf-session-1");
  await f.engine.steps.verifying(f.card, f.s);
  assert.equal(f.starts.length, 2);
  assert.deepEqual(f.starts[1], f.starts[0]);
  assert.deepEqual(f.s.sessionSwaps.verifier, { step: "verifier", commit: "def5678", round: 2, oldSessionId: "cf-session-1", newSessionId: "cf-session-2" });
  f.gone.add("cf-session-2");
  // The error reaches the tick, which stops the card in Needs you after cfg.maxErrors, as today.
  await assert.rejects(f.engine.steps.verifying(f.card, f.s), /agent session not found/);
  assert.equal(f.starts.length, 2);
});

test("CF-597 AC2 a lost decider session is replaced with the same question", async (t) => {
  const f = await lostSessionEngine(t);
  const resume = { to: "building" };
  await f.engine.decide(f.card, f.s, "Builder asks: thyme or basil?", resume, "question", "F1 open");
  f.s.decisions = 2; // the cap is reached: the same question still gets its new session
  f.gone.add("cf-session-1");
  await f.engine.steps.deciding(f.card, f.s);
  assert.equal(f.starts.length, 2);
  assert.deepEqual(f.starts[1], f.starts[0]);
  assert.deepEqual(f.s.decision, { thread: "cf-session-2", ask: "Builder asks: thyme or basil?", resume, kind: "question", findings: "F1 open" });
  assert.equal(f.s.decisions, 2, "the same question does not use up another decision");
  assert.equal(f.s.phase, "deciding");
  assert.ok(!f.comments.some((text) => text.startsWith("Sergio ask")));
  assert.deepEqual(f.swaps().at(-1), {
    card: "CF-9", note: "decider session not found; started a new one", role: "decider", lost: "cf-session-1", thread: "cf-session-2",
  });
});

test("CF-597 AC2 a second question on the same commit and round gets its own swap", async (t) => {
  const f = await lostSessionEngine(t);
  await f.engine.decide(f.card, f.s, "Builder asks: thyme?", { to: "building" });
  f.gone.add("cf-session-1");
  await f.engine.steps.deciding(f.card, f.s);
  assert.equal(f.s.decision.thread, "cf-session-2");
  f.s.phase = "building"; // the decider answered
  await f.engine.decide(f.card, f.s, "Builder asks: basil?", { to: "building" });
  assert.equal(f.s.decision.thread, "cf-session-3");
  assert.equal(f.s.sessionSwaps.decider, undefined, "the first question's record ends with it");
  assert.equal(f.s.decisions, 2);
  f.gone.add("cf-session-3");
  await f.engine.steps.deciding(f.card, f.s);
  assert.equal(f.starts.length, 4);
  assert.deepEqual(f.starts[3], f.starts[2]);
  assert.deepEqual(f.s.decision.ask, "Builder asks: basil?");
  assert.equal(f.s.decisions, 2);
  f.gone.add("cf-session-4");
  await assert.rejects(f.engine.steps.deciding(f.card, f.s), /agent session not found/);
  assert.equal(f.starts.length, 4);
});

test("CF-597 AC2 a failed start keeps the decision count, and a failed comment keeps the swap", async (t) => {
  const f = await lostSessionEngine(t);
  await f.engine.decide(f.card, f.s, "Builder asks: water daily?", { to: "building" });
  f.gone.add("cf-session-1");
  f.failStart = new Error("connection refused");
  await assert.rejects(f.engine.steps.deciding(f.card, f.s), /connection refused/);
  assert.equal(f.s.decisions, 1);
  assert.equal(f.s.decision.thread, "cf-session-1");

  const g = await lostSessionEngine(t);
  await g.engine.decide(g.card, g.s, "Builder asks: water daily?", { to: "building" });
  g.gone.add("cf-session-1");
  g.failComment = /^Decider started/;
  await assert.rejects(g.engine.steps.deciding(g.card, g.s), /Trello is down/);
  assert.equal(g.s.decision.thread, "cf-session-2");
  assert.deepEqual(g.s.sessionSwaps.decider, { step: "decider", commit: "abc1234", round: 2, oldSessionId: "cf-session-1", newSessionId: "cf-session-2", ask: "Builder asks: water daily?" });
  assert.equal(g.s.decisions, 1);
  g.gone.add("cf-session-2");
  await assert.rejects(g.engine.steps.deciding(g.card, g.s), /agent session not found/);
  assert.equal(g.starts.length, 2, "no third session");
});

test("CF-597 AC2 a replacement that waits for quota is tied to the session it starts later", async (t) => {
  const f = await lostSessionEngine(t);
  await f.engine.decide(f.card, f.s, "Builder asks: compost?", { to: "building" });
  f.gone.add("cf-session-1");
  f.state.depleted = { claudeAgent: Date.now() + 3600e3 };
  await f.engine.steps.deciding(f.card, f.s);
  assert.equal(f.starts.length, 1);
  assert.ok(f.s.quotaDecision);
  assert.ok(!f.swaps().some((e) => e.thread), "no new session is logged before one exists");
  delete f.state.depleted;
  const { ask, resume, kind, findings } = f.s.quotaDecision;
  await f.engine.decide(f.card, f.s, ask, resume, kind, findings);
  assert.equal(f.s.decision.thread, "cf-session-2");
  assert.equal(f.s.decisions, 1);
  assert.deepEqual(f.swaps().at(-1), {
    card: "CF-9", note: "decider session not found; started a new one", role: "decider", lost: "cf-session-1", thread: "cf-session-2",
  });
  f.gone.add("cf-session-2");
  await assert.rejects(f.engine.steps.deciding(f.card, f.s), /agent session not found/);
  assert.equal(f.starts.length, 2);
});

test("CF-597 AC3 a replacement that is lost too fails as before, without a second replacement", async (t) => {
  const f = await lostSessionEngine(t);
  await f.engine.review(f.card, f.s, { verifier: codexPick }, "Review abc1234.");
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

test("CF-597 AC3 a restart after the attempt was saved never opens a second replacement", async (t) => {
  for (const role of ["verifier", "decider"]) {
    const f = await lostSessionEngine(t);
    if (role === "verifier") await f.engine.review(f.card, f.s, { verifier: codexPick }, "Review abc1234.");
    else await f.engine.decide(f.card, f.s, "Builder asks: water daily?", { to: "building" });
    f.gone.add("cf-session-1");
    f.failStart = new Error("power cut"); // the process dies while the new session starts
    const step = role === "verifier" ? "verifying" : "deciding";
    await assert.rejects(f.engine.steps[step](f.card, f.s), /power cut/);
    const saved = f.saved.at(-1);
    assert.deepEqual(saved.cards.card.sessionSwaps[role].oldSessionId, "cf-session-1");

    const restarted = await lostSessionEngine(t, { dir: f.dir, state: saved });
    restarted.gone.add("cf-session-1");
    await restarted.engine.steps[step](restarted.card, restarted.s);
    assert.deepEqual(restarted.starts, []);
    assert.equal(restarted.s.phase, "asking", "Needs you: the new session may have started");
    assert.match(restarted.comments.at(-1), /stopped while it started a new one/);
    await assert.rejects(restarted.engine.steps[step](restarted.card, { ...restarted.s, phase: step }), /agent session not found/);
    assert.deepEqual(restarted.starts, []);
  }
});

test("CF-597 AC3 a restart while a later replacement starts never starts it twice", async (t) => {
  // The verifier that CI starts again, and the decider that waited for quota.
  for (const role of ["verifier", "decider"]) {
    const f = await lostSessionEngine(t, { repo: { converge: true } });
    if (role === "verifier") {
      Object.assign(f.s, { phase: "verifying", verifier: "cf-legacy", verifiedHead: "abc1234", ledger: [{ id: "F1", status: "open" }] });
      f.gone.add("cf-legacy");
      await f.engine.steps.verifying(f.card, f.s);
      f.failStart = new Error("power cut");
      await assert.rejects(f.engine.steps.ci(f.card, f.s), /power cut/);
    } else {
      await f.engine.decide(f.card, f.s, "Builder asks: compost?", { to: "building" });
      f.gone.add("cf-session-1");
      f.state.depleted = { claudeAgent: Date.now() + 3600e3 };
      await f.engine.steps.deciding(f.card, f.s);
      delete f.state.depleted;
      f.failStart = new Error("power cut");
      const { ask, resume, kind, findings } = f.s.quotaDecision;
      await assert.rejects(f.engine.decide(f.card, f.s, ask, resume, kind, findings), /power cut/);
    }
    const saved = f.saved.at(-1);
    assert.equal(saved.cards.card.sessionSwaps[role].starting, true, "saved before the start");

    const restarted = await lostSessionEngine(t, { dir: f.dir, state: saved, repo: { converge: true } });
    const s = restarted.s;
    restarted.gone.add("cf-session-1");
    await restarted.engine.steps[role === "verifier" ? "ci" : "deciding"](restarted.card, s);
    assert.deepEqual(restarted.starts, []);
    assert.equal(s.phase, "asking");
    assert.match(restarted.comments.at(-1), /stopped while it started a new one/);
    assert.equal(s.sessionSwaps[role].newSessionId, "unknown");
  }
});

test("CF-597 AC4 other agent errors keep failing as before, without a new session", async (t) => {
  for (const message of ["agent unavailable", "not logged in", "usage limit reached", "connection refused"]) {
    const f = await lostSessionEngine(t, { failure: () => new Error(message) });
    await f.engine.review(f.card, f.s, { verifier: codexPick }, "Review abc1234.");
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
  const engine = makeEngine({ cfg: { repo: {} }, state, t3: f.t3, trello: { ready: [], building: [card] } });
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
  // A dispatcher with today's kit whose backup is not the file from before the kit keeps refusing it.
  const unrelated = setup(t);
  run(["apply", unrelated], patches.map(([file, edits]) => [file, edits.filter((edit) => !added.includes(edit))]));
  writeFileSync(join(unrelated, "lib/engine.mjs.before-native-agents"), "// an unrelated file\n");
  const kept = snapshot(unrelated);
  for (const mode of ["check", "apply"]) {
    assert.throws(() => runPatch(mode, unrelated), /existing backup differs/);
    assert.deepEqual(snapshot(unrelated), kept);
  }
  // Nor is a copy of the installed engine, with or without this card's edits.
  for (const backupOf of ["today", "upgraded"]) {
    const copy = setup(t);
    run(["apply", copy], patches.map(([file, edits]) => [file, edits.filter((edit) => !added.includes(edit))]));
    const engineFile = join(copy, "lib/engine.mjs");
    const installed = readFileSync(engineFile, "utf8");
    if (backupOf === "upgraded") {
      runPatch("apply", setup(t)); // the kit itself is unchanged by this
      const { patch: apply } = await import("./patch-dispatcher.mjs");
      writeFileSync(engineFile + ".before-native-agents", apply(installed, "lib/engine.mjs", patches[2][1]).output);
    } else writeFileSync(engineFile + ".before-native-agents", installed);
    const before = snapshot(copy);
    for (const mode of ["check", "apply"]) {
      assert.throws(() => runPatch(mode, copy), /existing backup differs/);
      assert.deepEqual(snapshot(copy), before);
    }
  }
});

// CF-638: the decider runs the commands its prompt asks for, and every run ends in DECISION or ESCALATE.
const earlierKit = (patches, added) => patches.map(([file, edits]) => [file, edits.filter((edit) => !added.includes(edit))]);

test("S4 decider launch carries full access", async (t) => {
  const f = await lostSessionEngine(t);
  await f.engine.decide(f.card, f.s, "Builder asks: thyme or basil?", { to: "building" });
  await f.engine.groomStart({ id: "todo", shortLink: "CF-10", name: "Garden Office: plant" }, f.cfg.repo);
  assert.equal(f.starts.length, 2);
  assert.deepEqual(f.starts.map(({ title, role, access }) => ({ title, role, access })), [
    { title: "DSP CF-9 decide", role: "decider", access: "full" },
    { title: "DSP CF-10 groom", role: "decider", access: "full" },
  ]);
});

test("S4 a dispatcher with the earlier kit gets only the decider pairs, and applying again changes nothing", async (t) => {
  const { run, patches, deciderEngine } = await import("./patch-dispatcher.mjs");
  const dir = setup(t);
  const original = snapshot(dir);
  run(["apply", dir], earlierKit(patches, deciderEngine));
  const earlier = snapshot(dir);
  const engine = join(dir, "lib/engine.mjs");
  assert.ok(!earlier[engine].includes('access: "full", prompt: decisions'));
  runPatch("check", dir);
  assert.deepEqual(snapshot(dir), earlier);
  runPatch("apply", dir);
  const upgraded = snapshot(dir);
  const { patch } = await import("./patch-dispatcher.mjs");
  assert.equal(upgraded[engine], patch(earlier[engine], "lib/engine.mjs", deciderEngine).output, "only the new pairs were applied");
  assert.equal(upgraded[engine + ".before-native-agents"], original[engine], "the backup keeps the file from before any kit");
  for (const path of Object.keys(earlier)) if (path !== engine) assert.equal(upgraded[path], earlier[path], path);
  runPatch("apply", dir);
  assert.deepEqual(snapshot(dir), upgraded);
});

test("S4 an engine that task-clone upgraded after the earlier kit still gets the decider pairs", async (t) => {
  const { run, patches, deciderEngine } = await import("./patch-dispatcher.mjs");
  const engineOf = (dir) => join(dir, "lib/engine.mjs");
  const read = (path) => readFileSync(path, "utf8");
  // Stands in for task-clone's patchEngine: its later revision rewrites its own lines in an engine this kit patched.
  const upgrade = (source) => source.replace("  // task-clone kit revision 3\n", "  // task-clone kit revision 4\n  const sweepTaskClones = async () => {};\n");
  function earlierDispatcher() {
    const dir = setup(t);
    writeFileSync(engineOf(dir), read(engineOf(dir)).replace("  const dry = false;\n", "  const dry = false;\n  // task-clone kit revision 3\n"));
    run(["apply", dir], earlierKit(patches, deciderEngine));
    writeFileSync(engineOf(dir), upgrade(read(engineOf(dir))));
    return dir;
  }

  const dir = earlierDispatcher();
  const backup = read(engineOf(dir) + ".before-native-agents");
  run(["check", dir], patches, { upgrade });
  run(["apply", dir], patches, { upgrade });
  const upgraded = read(engineOf(dir));
  assert.ok(upgraded.includes('role: "decider", provider: who.provider, access: "full",'));
  assert.ok(upgraded.includes("const sweepTaskClones"));
  assert.equal(read(engineOf(dir) + ".before-native-agents"), backup);
  const again = snapshot(dir);
  run(["apply", dir], patches, { upgrade });
  assert.deepEqual(snapshot(dir), again);

  // Any difference beyond task-clone's upgrade is refused: a backup whose settings changed, or an engine edited by hand.
  const changedBackup = earlierDispatcher();
  writeFileSync(engineOf(changedBackup) + ".before-native-agents",
    read(engineOf(changedBackup) + ".before-native-agents").replace("const dry = false;", "const dry = true;"));
  const editedEngine = earlierDispatcher();
  writeFileSync(engineOf(editedEngine), read(engineOf(editedEngine)).replace("revision 4\n", "revision 4\n  const edited = true;\n"));
  for (const refused of [changedBackup, editedEngine]) {
    const before = snapshot(refused);
    for (const mode of ["check", "apply"]) {
      assert.throws(() => run([mode, refused], patches, { upgrade }), /existing backup differs/);
      assert.deepEqual(snapshot(refused), before);
    }
  }
});

test("S4 check stops on a missing decider anchor", async (t) => {
  const { run, patches, deciderEngine } = await import("./patch-dispatcher.mjs");
  const dir = setup(t);
  run(["apply", dir], earlierKit(patches, deciderEngine));
  const engine = join(dir, "lib/engine.mjs");
  writeFileSync(engine, readFileSync(engine, "utf8").replace('card: s.shortLink, role: "decider", provider: who.provider,', 'card: s.shortLink, role: "decider", provider: pick.provider,'));
  const before = snapshot(dir);
  for (const mode of ["check", "apply"]) {
    let failure;
    try { runPatch(mode, dir); } catch (error) { failure = error; }
    assert.ok(failure, `${mode} must fail`);
    assert.notEqual(failure.status, 0);
    assert.match(String(failure.stderr), /lib\/engine\.mjs: expected one anchor for card: s\.shortLink, role: "decider", provider: who\.provider,/);
    assert.deepEqual(snapshot(dir), before);
  }
});

async function decided(t, reply, repoConfig = {}, ask = "Builder asks: thyme or basil?") {
  const f = await lostSessionEngine(t);
  Object.assign(f.cfg, repoConfig);
  // Like Trello, the card store refuses a comment over 16,384 characters, counting the "Dispatcher | " the engine adds.
  if (!repoConfig.store) f.failComment = { test: (text) => `Dispatcher | ${text}`.length > 16_384 };
  f.s.builder = "cf-builder";
  await f.engine.decide(f.card, f.s, ask, { to: "building" });
  f.idle = new Set(["cf-session-1"]);
  f.replies = { "cf-session-1": reply };
  await f.engine.steps.deciding(f.card, f.s);
  assert.deepEqual(f.settled, ["cf-session-1"]);
  return f;
}

test("S4 DECISION resumes the builder", async (t) => {
  const f = await decided(t, "I read the diff with gh pr diff.\n\nDECISION: Plant thyme in the north bed.\n");
  assert.equal(f.s.phase, "building");
  assert.deepEqual(f.sent, [{ id: "cf-builder", text: "Answer from the decider (acting under the authority Sergio gave root): Plant thyme in the north bed." }]);
  assert.ok(f.comments.some((text) => text.includes("Decision: Plant thyme in the north bed.")));
  assert.equal(f.s.ask, undefined);
});

test("S4 ESCALATE asks with Decider escalated", async (t) => {
  const f = await decided(t, "Basil costs money.\n**ESCALATE:** a new seed vendor; I recommend thyme.");
  assert.equal(f.s.phase, "asking");
  assert.equal(f.s.ask, "Builder asks: thyme or basil?\nDecider escalated: a new seed vendor; I recommend thyme.");
  assert.deepEqual(f.s.resume, { to: "building" });
  assert.deepEqual(f.sent, []);
});

test("S4 output without DECISION or ESCALATE escalates", async (t) => {
  const replies = {
    "no marker": ["I could not run gh pr diff.", "I could not run gh pr diff."],
    empty: ["  \n", "the decider gave no reply"],
    "a marker with no text": ["DECISION:", "DECISION:"],
    "both on the last line": ["DECISION: thyme ESCALATE: basil", "DECISION: thyme ESCALATE: basil"],
    "text after the decision": ["DECISION: plant thyme.\nLet me know if you need more.", "DECISION: plant thyme.\nLet me know if you need more."],
    "lowercase marker": ["decision: plant thyme", "decision: plant thyme"],
    "ESCALATE then DECISION": ["ESCALATE: Ask Sergio.\nDECISION: Proceed.", "ESCALATE: Ask Sergio.\nDECISION: Proceed."],
    "DECISION then ESCALATE": ["DECISION: Proceed.\n**ESCALATE:** Ask Sergio.", "DECISION: Proceed.\n**ESCALATE:** Ask Sergio."],
    "both words on an earlier line": ["DECISION: thyme ESCALATE: basil\nDECISION: Proceed.", "DECISION: thyme ESCALATE: basil\nDECISION: Proceed."],
    "a verdict word after a space or a bracket": ["Not (ESCALATE: yet).\nDECISION: Proceed.", "Not (ESCALATE: yet).\nDECISION: Proceed."],
  };
  for (const [name, [reply, why]] of Object.entries(replies)) {
    const f = await decided(t, reply);
    assert.equal(f.s.phase, "asking", name);
    assert.equal(f.s.ask, `Builder asks: thyme or basil?\nDecider escalated: ${why}`, name);
    assert.deepEqual(f.sent, [], name);
    assert.ok(f.comments.some((text) => text.startsWith("Sergio ask: Builder asks: thyme or basil?\nDecider escalated:")), name);
  }
});

test("CF-597 with S4 a replaced decider keeps one decision, starts with full access, and its DECISION resumes the builder", async (t) => {
  const f = await lostSessionEngine(t);
  f.s.builder = "cf-builder";
  await f.engine.decide(f.card, f.s, "Builder asks: thyme or basil?", { to: "building" });
  f.gone.add("cf-session-1");
  await f.engine.steps.deciding(f.card, f.s);
  assert.equal(f.s.decisions, 1, "the swap does not count as a second decision");
  assert.deepEqual(f.starts.map(({ access }) => access), ["full", "full"]);
  f.idle = new Set(["cf-session-2"]);
  f.replies = { "cf-session-2": "DECISION: Plant thyme." };
  await f.engine.steps.deciding(f.card, f.s);
  assert.equal(f.s.decisions, 1);
  assert.equal(f.s.phase, "building");
  assert.deepEqual(f.sent.map(({ id }) => id), ["cf-builder"]);
});

test("S4 a malformed reply longer than 800 characters reaches Decisions whole", async (t) => {
  for (const reply of [
    `${"I compared both beds. ".repeat(60)}The final detail: basil needs a new vendor.`,
    `The opening detail: thyme is cheaper. ${"x".repeat(15_500)} The final detail.`,
  ]) {
    assert.ok(reply.length > 800);
    const f = await decided(t, reply);
    assert.equal(f.s.ask, `Builder asks: thyme or basil?\nDecider escalated: ${reply}`);
    assert.ok(f.comments.includes(`Sergio ask: Builder asks: thyme or basil?\nDecider escalated: ${reply}\nReply with a comment on this card; I pass it on and resume.`));
  }
});

test("S4 a dispatcher with an earlier version of this card's kit is upgraded, and applying again changes nothing", async (t) => {
  const { run, patches, deciderEngine } = await import("./patch-dispatcher.mjs");
  const engine = (dir) => join(dir, "lib/engine.mjs");
  const fresh = setup(t);
  runPatch("apply", fresh);
  const current = readFileSync(engine(fresh), "utf8");
  // The kit as this card first shipped it, without the whole-reply pair, and as the first correction shipped it.
  const [verdict, escalation] = deciderEngine.slice(2);
  const versions = {
    df405d7: deciderEngine.filter((edit) => edit !== escalation).map((edit) => edit === verdict ? [edit[0], edit[2][0]] : edit),
    "72cfa37": deciderEngine.map((edit) => edit === verdict ? [edit[0], edit[2][1]] : edit === escalation ? [edit[0], edit[2][2]] : edit),
    "6c52597": deciderEngine.map((edit) => edit === verdict ? [edit[0], edit[2][2]] : edit === escalation ? [edit[0], edit[2][1]] : edit),
    bbc1091: deciderEngine.map((edit) => edit === verdict ? [edit[0], edit[2][3]] : edit === escalation ? [edit[0], edit[2][0]] : edit),
    "5bf3d64": deciderEngine.map((edit) => edit === escalation ? [edit[0], edit[2][3]] : edit),
  };
  for (const [name, earlier] of Object.entries(versions)) {
    const dir = setup(t);
    const original = snapshot(dir);
    run(["apply", dir], patches.map(([file, edits]) => [file, file === "lib/engine.mjs" ? [...edits.filter((edit) => !deciderEngine.includes(edit)), ...earlier] : edits]));
    const installed = readFileSync(engine(dir), "utf8");
    assert.notEqual(installed, current, name);
    runPatch("check", dir);
    runPatch("apply", dir);
    const upgraded = snapshot(dir);
    assert.equal(upgraded[engine(dir)], current, `${name}: the same engine as a new install`);
    assert.equal(upgraded[engine(dir) + ".before-native-agents"], original[engine(dir)], `${name}: the backup keeps the file from before any kit`);
    runPatch("apply", dir);
    assert.deepEqual(snapshot(dir), upgraded, `${name}: a second apply changes nothing`);
  }
});

test("S4 a full-access session without a clone starts at the root of a Git work tree", async (t) => {
  const { agentCli } = await import("./agents.mjs");
  const home = mkdtempSync(join(tmpdir(), "native-agents-home-"));
  t.after(() => rmSync(home, { recursive: true, force: true }));
  const previousHome = process.env.HOME;
  process.env.HOME = home;
  t.after(() => { if (previousHome === undefined) delete process.env.HOME; else process.env.HOME = previousHome; });
  const log = join(home, "args.log");
  const bin = join(home, "cherry-flow");
  writeFileSync(bin, `#!/bin/sh\nprintf '%s\\n' "$*" >> ${JSON.stringify(log)}\nprintf '{"thread":"cf-1"}\\n'\n`, { mode: 0o700 });
  const agents = agentCli({ bin });
  const workspace = (name) => join(home, "Library/Application Support/Cherry Flow/workspaces", name);
  // The check ClaudeDriver makes before a full-access session.
  const driverAccepts = (dir) => execFileSync("git", ["rev-parse", "--is-inside-work-tree", "--show-prefix"], { cwd: dir, encoding: "utf8" }) === "true\n\n";

  await agents.start({ workspaceProject: "Garden Office", title: "DSP CF-10 groom", prompt: "Decide.", role: "decider", access: "full", provider: "claudeAgent" });
  assert.ok(driverAccepts(workspace("Garden Office")));
  await agents.start({ workspaceProject: "Garden Office", title: "DSP CF-9 decide", prompt: "Decide.", role: "decider", access: "full", provider: "claudeAgent" });
  assert.ok(driverAccepts(workspace("Garden Office")), "a second start keeps the same repository");

  await agents.start({ workspaceProject: "Seed Shop", title: "Chat", prompt: "Hi.", provider: "claudeAgent" });
  assert.throws(() => readdirSync(join(workspace("Seed Shop"), ".git")), { code: "ENOENT" }, "a read-only session gets no repository");

  const clone = join(home, "clone");
  execFileSync("git", ["init", "--quiet", clone]);
  await agents.start({ workspaceProject: "Garden Office", clone: { path: clone }, title: "DSP CF-9 decide", prompt: "Decide.", role: "decider", access: "full", provider: "claudeAgent" });
  const lines = readFileSync(log, "utf8").trim().split("\n");
  assert.equal(lines.length, 4);
  assert.ok(lines[3].includes(`--cwd ${clone} `));
  assert.ok(lines[3].includes("--access=full"));
});

test("S4 a word that only ends in a verdict word is not one", async (t) => {
  for (const word of ["MUST_ESCALATE:", "NOESCALATE:", "ÉESCALATE:", "E\u0301ESCALATE:", "٣ESCALATE:", "日ESCALATE:", "x_DECISION:"]) {
    const f = await decided(t, `I checked ${word} it is false.\nDECISION: Plant thyme.`);
    assert.equal(f.s.phase, "building", word);
    assert.deepEqual(f.sent.map(({ text }) => text), ["Answer from the decider (acting under the authority Sergio gave root): Plant thyme."], word);
  }
  // Two real verdict words still escalate, after punctuation or a space in any script.
  for (const reply of ["I checked «ESCALATE: no».\nDECISION: Plant thyme.", "Primeiro ESCALATE: não.\nDECISION: Plant thyme."]) {
    const f = await decided(t, reply);
    assert.equal(f.s.ask, `Builder asks: thyme or basil?\nDecider escalated: ${reply}`);
  }
});

test("S4 a 20,000-character reply reaches CherryAgent whole and a Trello comment within 16,384 characters", async (t) => {
  const reply = `The opening detail: thyme is cheaper. ${"x".repeat(20_000)} The final detail: basil needs a new vendor.`;
  const shortAsk = "Builder asks: thyme or basil?";
  // CherryAgent: the whole ask and the whole reply.
  const cherry = await decided(t, reply, { store: { kind: "cherry", socket: "/tmp/cherry.sock" } });
  assert.equal(cherry.s.ask, `${shortAsk}\nDecider escalated: ${reply}`);
  assert.ok(cherry.comments.some((text) => text.includes(`Decider escalated: ${reply}\n`)));
  // Trello refuses a comment over 16,384 characters. The posted comment is "Dispatcher | " and needSergio's whole text.
  const longAsk = `Builder asks: the opening of the question. ${"q".repeat(16_250)} The end of the question?`;
  for (const [ask, answer] of [[shortAsk, reply], [longAsk, reply], [longAsk, "A short reply with no verdict."]]) {
    const f = await decided(t, answer, {}, ask);
    const comment = f.comments.find((text) => text.startsWith("Sergio ask:"));
    assert.ok(comment, "the request for a decision was posted");
    assert.ok(`Dispatcher | ${comment}`.length <= 16_384, `${`Dispatcher | ${comment}`.length} characters`);
    assert.equal(f.s.phase, "asking");
    assert.ok(f.s.ask.startsWith(ask.slice(0, 40)), "the ask keeps its start");
    assert.ok(f.s.ask.includes(ask.slice(-25) + "\nDecider escalated: "), "the ask keeps its end");
    const why = f.s.ask.slice(f.s.ask.indexOf("\nDecider escalated: ") + "\nDecider escalated: ".length);
    assert.ok(why.startsWith(answer.slice(0, 30)), "the reply keeps its start");
    assert.ok(why.endsWith(answer.slice(-30)), "the reply keeps its end");
    if (ask.length + answer.length > 16_000) assert.match(comment, /\[… \d+ characters, cut here\. The whole text is in thread cf-session-1\. …\]/);
    else assert.equal(why, answer);
  }
});

test("S4 a Trello cut through emoji keeps each emoji whole", async (t) => {
  // 🪴 is two UTF-16 units: 7,000 of them, with a long reply, force the question's middle to be cut. Prefixes of both parities put the cut points on either half of a pair.
  for (const pad of ["", "a"]) {
    const ask = `Builder asks: ${pad}${"🪴".repeat(7_000)} Which bed?`;
    const reply = `${pad}${"🌿".repeat(10_000)} No verdict here.`;
    for (const [question, answer] of [[ask, "A short reply with no verdict."], [ask, reply], ["Builder asks: thyme or basil?", reply]]) {
      const f = await decided(t, answer, {}, question);
      const comment = f.comments.find((text) => text.startsWith("Sergio ask:"));
      assert.ok(comment, "the request for a decision was posted");
      // A lone half of a surrogate pair reaches Trello as "�".
      assert.ok(comment.isWellFormed() && f.s.ask.isWellFormed(), "no emoji is split");
      assert.ok(`Dispatcher | ${comment}`.length <= 16_384, `${`Dispatcher | ${comment}`.length} characters`);
      if (question.length + answer.length > 16_200) assert.match(comment, /\[… \d+ characters, cut here\. The whole text is in thread cf-session-1\. …\]/);
      assert.ok(f.s.ask.includes(" Which bed?\nDecider escalated: ") || question.endsWith("basil?"));
      assert.equal(f.s.phase, "asking");
    }
  }
});

test("S4 a groomer and a decider without a clone start where the driver's full-access check passes", async (t) => {
  const dir = setup(t);
  runPatch("apply", dir);
  const { makeEngine } = await import(pathToFileURL(join(dir, "lib/engine.mjs")));
  const { agentCli } = await import(pathToFileURL(join(dir, "lib/agents.mjs")));
  const home = join(dir, "home");
  const previousHome = process.env.HOME;
  process.env.HOME = home;
  t.after(() => { if (previousHome === undefined) delete process.env.HOME; else process.env.HOME = previousHome; });
  const bin = join(dir, "cherry-flow"), log = join(dir, "args.log");
  writeFileSync(bin, `#!/bin/sh\nprintf '%s\\n' "$*" >> ${JSON.stringify(log)}\nprintf '{"thread":"cf-1"}\\n'\n`, { mode: 0o700 });
  const state = { cards: { card: { shortLink: "CF-9", repo: "example/garden", business: "Garden Office", head: "abc1234", decisions: 0 } } };
  const engine = makeEngine({ cfg: { repo: { builder: claudePick, verifier: codexPick, decider: claudePick }, configJson: {}, maxDecisions: 2 },
    state, t3: { ...agentCli({ bin }), limits: async () => [] }, trello: { comment: async () => {} } });
  await engine.groomStart({ id: "todo", shortLink: "CF-10", name: "Garden Office: plant" }, { decider: claudePick });
  await engine.decide({ id: "card", shortLink: "CF-9" }, state.cards.card, "Builder asks: thyme or basil?", { to: "building" });
  const starts = readFileSync(log, "utf8").trim().split("\n");
  assert.equal(starts.length, 2);
  for (const [line, title] of starts.map((line, i) => [line, ["DSP CF-10 groom", "DSP CF-9 decide"][i]])) {
    assert.ok(line.includes(`--title=${title}`) && line.includes("--access=full") && line.includes("--role=decider"), line);
    const cwd = /--cwd (.+?) --prompt-file/.exec(line)[1];
    assert.equal(cwd, join(home, "Library/Application Support/Cherry Flow/workspaces/Garden Office"));
    // ClaudeDriver.checkDirectory runs this in the session folder and needs "true" and an empty prefix.
    const check = execFileSync("git", ["rev-parse", "--is-inside-work-tree", "--show-prefix"], { cwd, encoding: "utf8" });
    t.diagnostic(`${title}: git rev-parse --is-inside-work-tree --show-prefix in ${cwd} -> ${JSON.stringify(check)}`);
    assert.equal(check, "true\n\n");
  }
});
