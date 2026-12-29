import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { execFileSync } from "node:child_process";
import { cpSync, mkdirSync, mkdtempSync, readFileSync, readdirSync, rmSync, statSync, writeFileSync } from "node:fs";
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
  // The adapter before CF-645 had no delivery ID.
  const beforeDelivery = current
    .replace(/    \/\/ A delivery ID makes a send idempotent[^\n]*\n/, "")
    .replace("send: (id, prompt, { cwd, delivery } = {}) =>", "send: (id, prompt, { cwd } = {}) =>")
    .replace(', ...flag("cwd", cwd), ...flag("delivery", delivery))),', ', ...flag("cwd", cwd))),')
    .replace(/  \/\/ Native threads that get their sends[^\n]*\n  const deliveries = new Map\(\);\n/, "")
    .replace(/    send: \(id, prompt, options = \{\}\) => id\.startsWith[\s\S]*?finally \{ deliveries\.delete\(thread\); \}\n    \},\n/, "");
  assert.equal(createHash("sha256").update(beforeDelivery).digest("hex"), "ddc335a064142195a37e329b88e84f8ce7c02365657559665cd03d4ccbcc18db");
  // The adapter before CF-638 made a workspace a Git root for full access, and the one before it made no workspace.
  const previous = beforeDelivery
    .replace("import { mkdir, mkdtemp, realpath, rm,", "import { mkdir, mkdtemp, rm,")
    .replace(/async function gitRoot\(dir\) \{\n(?:.*\n)*?\}\n\n/, "")
    .replace(/      if \(clone == null\) \{\n        (await mkdir\(cwd, \{ recursive: true \}\);)\n(?:        .*\n)*      \}\n/, "      if (clone == null) $1\n");
  assert.equal(createHash("sha256").update(previous).digest("hex"), "3b1863ebe2bfc7a9b88b1bbf07e0fd8d8a2ac669455b4eeeb7d3aae51e470608");
  const earliest = previous
    .replace("import { mkdir, mkdtemp,", "import { mkdtemp,")
    .replace(/      \/\/ A project without task clones[^\n]*\n      if \(clone == null\)[^\n]*\n/, "");
  for (const earlier of [beforeDelivery, previous, earliest]) {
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

  // CF-645: a delivery ID reaches cherry-flow agent send, and withDelivery adds it to native sends to that thread only.
  assert.deepEqual((await native.send("cf-new", "Plant thyme", { delivery: "op-CF-9-1" })).args.slice(4), ["--delivery=op-CF-9-1"]);
  const legacySends = [];
  const delivering = routedAgents({ native, legacy: { ...legacy, send: async (...args) => { legacySends.push(args); } } });
  const inside = await delivering.withDelivery("cf-new", "op-CF-9-1", async () => [
    (await delivering.send("cf-new", "Plant thyme", { cwd: clone.path })).args.slice(4),
    (await delivering.send("cf-other", "Plant thyme")).args.slice(4),
  ]);
  assert.deepEqual(inside, [[`--cwd=${clone.path}`, "--delivery=op-CF-9-1"], []]);
  assert.deepEqual((await delivering.send("cf-new", "Plant thyme")).args.slice(4), [], "only while withDelivery runs");
  await delivering.withDelivery("legacy-thread", "op-CF-9-1", () => delivering.send("legacy-thread", "Plant thyme", { cwd: clone.path }));
  assert.deepEqual(legacySends, [["legacy-thread", "Plant thyme", { cwd: clone.path }]], "a legacy thread is sent as today");
});

// CF-597: CherryAgent lost a session (a power cut before its record was written).
const lost = () => new Error("agent session not found");
const codexPick = { provider: "codex", model: "garden-codex" };
const claudePick = { provider: "claudeAgent", model: "garden-claude" };
async function lostSessionEngine(t, { failure = lost, dir = undefined, state = undefined, repo = {} } = {}) {
  if (!dir) { dir = setup(t); runPatch("apply", dir); }
  const { makeEngine } = await import(pathToFileURL(join(dir, "lib/engine.mjs")));
  const f = { dir, gone: new Set(), starts: [], comments: [], events: [], saved: [], sent: [], settled: [], failStart: null, failComment: null,
    delivered: new Set(), deliveries: new Map() };
  let next = 0;
  f.t3 = {
    start: async (args) => {
      if (f.failStart) throw f.failStart;
      f.starts.push(args); return `cf-session-${++next}`;
    },
    status: async (id) => { if (f.gone.has(id)) throw failure(); return { state: f.idle?.has(id) ? "idle" : "running" }; },
    read: async (id) => f.replies?.[id] ?? "VERDICT: PASS",
    // Like CherryAgent: a native session that already has a message with this delivery ID sends nothing and says ok.
    send: async (id, text, options = {}) => {
      const delivery = options.delivery ?? (id.startsWith("cf-") ? f.deliveries.get(id) : undefined);
      if (delivery && f.delivered.has(`${id} ${delivery}`)) return;
      if (f.failSend) throw f.failSend;
      if (delivery) f.delivered.add(`${id} ${delivery}`);
      f.sent.push({ id, text, ...(delivery ? { delivery } : {}) });
      if (f.loseReply) throw new Error("the reply was lost");
    },
    // Like routedAgents in lib/agents.mjs.
    withDelivery: async (thread, delivery, work) => {
      f.deliveries.set(thread, delivery);
      try { return await work(); } finally { f.deliveries.delete(thread); }
    },
    settle: async (id) => { f.settled.push(id); },
    stop: async (id) => { (f.stopped ??= []).push(id); },
    limits: async () => [],
  };
  // The Operator reads its rule and writes its runs under supportDir, never under the real home folder.
  f.support = mkdtempSync(join(tmpdir(), "operator-support-"));
  t.after(() => rmSync(f.support, { recursive: true, force: true }));
  f.cfg = { repo: { builder: claudePick, verifier: codexPick, decider: claudePick, ...repo }, configJson: {}, maxDecisions: 2, supportDir: f.support };
  f.state = state ?? { cards: { card: { shortLink: "CF-9", repo: "example/garden", head: "abc1234", reviews: 2, decisions: 0 } } };
  // say() passes the text alone; the decider's decision comment passes the card id first, as the real engine does.
  const trello = { comment: async (...args) => { const text = args.at(-1); if (f.failComment?.test(text)) throw new Error("Trello is down"); f.comments.push(text); } };
  f.make = (state = f.state) => makeEngine({ cfg: f.cfg, state, t3: f.t3, trello, log: (o) => f.events.push(o),
    save: () => f.saved.push(JSON.parse(JSON.stringify(state))), now: () => f.time ?? Date.now() });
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
// The kit before CF-638 had neither the decider pairs nor the Operator pairs (CF-645) anchored on them.
const { deciderEngine: deciderPairs, operatorEngine: operatorPairs } = await import("./patch-dispatcher.mjs");
const beforeDecider = [...deciderPairs, ...operatorPairs];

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
  run(["apply", dir], earlierKit(patches, beforeDecider));
  const earlier = snapshot(dir);
  const engine = join(dir, "lib/engine.mjs");
  assert.ok(!earlier[engine].includes('access: "full", prompt: decisions'));
  runPatch("check", dir);
  assert.deepEqual(snapshot(dir), earlier);
  runPatch("apply", dir);
  const upgraded = snapshot(dir);
  const { patch } = await import("./patch-dispatcher.mjs");
  assert.equal(upgraded[engine], patch(earlier[engine], "lib/engine.mjs", beforeDecider).output, "only the new pairs were applied");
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
    run(["apply", dir], earlierKit(patches, beforeDecider));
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
  run(["apply", dir], earlierKit(patches, beforeDecider));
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
    run(["apply", dir], patches.map(([file, edits]) => [file, file === "lib/engine.mjs" ? [...edits.filter((edit) => !beforeDecider.includes(edit)), ...earlier] : edits]));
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

// ---- Operator module ----

const readme = readFileSync(fileURLToPath(new URL("README.md", import.meta.url)), "utf8");
const example = (tag) => {
  const match = new RegExp("```[a-z]+ " + tag + "\\n([\\s\\S]*?)\\n```").exec(readme);
  assert.ok(match, `README has the ${tag} example`);
  return match[1];
};
const operator = () => import("./operator.mjs");
const supportDir = (t) => {
  const dir = mkdtempSync(join(tmpdir(), "operator-"));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  return dir;
};

test("operator answer parses with evidence", async () => {
  const { parseOperator, formatAnswer } = await operator();
  const parsed = parseOperator("I read the repo.\n\n" + example("operator-agent-decision"), "Retry helper?");
  assert.deepEqual(parsed, {
    kind: "answer",
    answer: "Use the existing retry helper.",
    evidence: [
      "Sources/Net/Retry.swift:12 retry(times:delay:) is used by three callers.",
      "Tests/NetTests/RetryTests.swift covers it.",
    ],
  });
  const comment = formatAnswer(parsed);
  assert.ok(comment.startsWith("Operator answer:"));
  assert.ok(comment.includes("\nEvidence:\n"));
  assert.equal(comment, example("operator-answer"));
});

test("S3 operator escalation matches the contract", async () => {
  const { parseOperator, formatEscalation } = await operator();
  const block = example("operator-escalation");
  const output = example("operator-agent-escalate");
  assert.match(output, /\nSPLIT: /);
  const parsed = parseOperator("I checked the exporter.\n\n" + output);
  assert.equal(parsed.kind, "escalate");
  assert.equal(parsed.category, "product");
  assert.equal(parsed.split, "Ship export without billing first, then a card for billing.");
  assert.equal(formatEscalation(parsed), block);
  // F2: an escalation without evidence would lose its buttons in the app, so it is not the Operator's form.
  const bare = parseOperator(output.replace(/EVIDENCE:\n(- .*\n)+/, ""));
  assert.deepEqual([bare.category, bare.recommendation], ["unsure", null]);
});

test("drop findings is only recommended", async () => {
  const { parseOperator, formatEscalation } = await operator();
  for (const answer of ["drop F2: the finding is about code this card doesn't touch.", "Fix F1 and DROP  F12."]) {
    const parsed = parseOperator(`DECISION: ${answer}\nEVIDENCE:\n- Sources/A.swift:3 untouched`, "Can we skip F2?");
    assert.equal(parsed.kind, "escalate");
    assert.equal(parsed.category, "review-findings");
    assert.equal(parsed.recommendation, answer);
    assert.equal(parsed.question, "Can we skip F2?");
    assert.deepEqual(parsed.evidence, ["Sources/A.swift:3 untouched"]);
    assert.ok(formatEscalation(parsed).includes(`Recommendation: ${answer}`));
  }
  // "dropF2" or "drop the F2 idea" is not a dropped finding.
  assert.equal((await operator()).parseOperator("DECISION: Use a dropdown F2 key.\nEVIDENCE:\n- a.swift:1").kind, "answer");
});

test("unparsable output escalates as unsure", async () => {
  const { parseOperator, formatEscalation } = await operator();
  const outputs = [
    "",
    "I think we should use the helper.",
    "DECISION: Use the helper.",
    "DECISION: Use the helper.\nEVIDENCE:",
    "DECISION: Use the helper.\nEVIDENCE:\n- a.swift:1\nand some trailing prose",
    "DECISION:\nEVIDENCE:\n- a.swift:1",
    "ESCALATE: Which?\nCATEGORY: vibes\nEVIDENCE:\n- a.swift:1\nRECOMMENDATION: A\nOPTIONS:\n- A",
    "ESCALATE: Which?\nCATEGORY: cost\nEVIDENCE:\n- a.swift:1\nRECOMMENDATION: A\nOPTIONS:",
    "ESCALATE: Which?\nCATEGORY: cost\nEVIDENCE:\n- a.swift:1\nOPTIONS:\n- A",
    "ESCALATE: Which?\nCATEGORY: cost\nEVIDENCE:\n- a.swift:1\nRECOMMENDATION: A\nOPTIONS:\n- A\nSPLIT:",
    "ESCALATE: Which?\nCATEGORY: cost\nRECOMMENDATION: A\nOPTIONS:\n- A",
    // F1: an escalation followed by a decision, or the reverse, is never read as either.
    "ESCALATE: Which?\nCATEGORY: cost\nEVIDENCE:\n- a.swift:1\nRECOMMENDATION: A\nOPTIONS:\n- A\n\nDECISION: Use A.\nEVIDENCE:\n- a.swift:1",
    "DECISION: Use A.\nEVIDENCE:\n- a.swift:1\nDECISION: Use B.\nEVIDENCE:\n- b.swift:1",
    // F1 round 2: a decorated or loosely written first form still counts as a second form.
    ...["**ESCALATE:** Which?", "escalate: Which?", "> ESCALATE: Which?", "- ESCALATE: Which?", "ESCALATE : Which?",
      "`DECISION:` Use B.", "## Decision: Use B."].map((first) => `${first}\nCATEGORY: cost\n\nDECISION: Use A.\nEVIDENCE:\n- a.swift:1`),
    // A single decorated form is outside the format too.
    "**DECISION:** Use A.\nEVIDENCE:\n- a.swift:1",
  ];
  for (const output of outputs) {
    const parsed = parseOperator(output, "Which helper?");
    assert.equal(parsed.kind, "escalate", output);
    assert.equal(parsed.category, "unsure", output);
    assert.equal(parsed.recommendation, null, output);
    assert.deepEqual(parsed.options, [], output);
    assert.equal(parsed.question, "Which helper?");
  }
  // Without a recommendation it is a plain question to the owner, not an ask with buttons.
  assert.equal(formatEscalation(parseOperator("nope", "Which helper?")),
    "Operator escalated: Which helper?\nWhy it is yours: unsure");
});

test("operatorOn reads project-rules.json", async (t) => {
  const { operatorOn } = await operator();
  const support = supportDir(t);
  const rules = join(support, "project-rules.json");
  writeFileSync(join(support, "projects.json"), JSON.stringify({
    projects: { Storefront: { step9: { added: { repos: { "acme/web": {} } } } } },
  }));
  const on = () => operatorOn({ support, repo: "acme/web", business: "Storefront" });
  assert.equal(on(), false, "file missing");
  writeFileSync(rules, JSON.stringify({ Storefront: { lint: true } }));
  assert.equal(on(), false, "key missing");
  writeFileSync(rules, JSON.stringify({ Storefront: { operator: "true" } }));
  assert.equal(on(), false, "not the boolean true");
  writeFileSync(rules, "{\"Storefront\": {\"operator\": true},");
  assert.equal(on(), false, "broken JSON");
  writeFileSync(rules, JSON.stringify({ Storefront: { operator: true } }));
  assert.equal(on(), true);
  assert.equal(operatorOn({ support, repo: "acme/other", business: "Elsewhere" }), false, "another project");
  // Read on every call, and found by business name when the repo was not added in the app.
  writeFileSync(rules, JSON.stringify({ Storefront: { operator: false }, Garden: { operator: true } }));
  assert.equal(on(), false);
  assert.equal(operatorOn({ support, repo: "acme/garden", business: "garden" }), true);
});

test("operator prompt asks for evidence, lists the owner's categories and fixes the output", async () => {
  const { operatorPrompt } = await operator();
  const prompt = operatorPrompt({ ask: "Retry helper?", kind: "question", findings: ["F1 missing test"], decisions: [] });
  for (const category of readme.match(/^- `([a-z-]+)`:/gm).map((line) => line.slice(3, -2))) {
    assert.ok(prompt.includes(`- ${category}:`), category);
  }
  for (const text of ["Retry helper?", "F1 missing test", "file:line", "In doubt, escalate", "DECISION:", "EVIDENCE:",
    "ESCALATE:", "CATEGORY:", "RECOMMENDATION:", "OPTIONS:", "SPLIT:"]) assert.ok(prompt.includes(text), text);
});

test("runs older than 90 days are pruned", async (t) => {
  const { appendRun, pruneRuns } = await operator();
  const support = supportDir(t);
  const file = join(support, "operator", "runs.jsonl");
  const ids = () => readFileSync(file, "utf8").split("\n").filter(Boolean)
    .map((line) => { try { return JSON.parse(line).id; } catch { return "(unreadable)"; } });
  const now = new Date(2026, 11, 28, 12, 0, 0);
  const at = (ms) => new Date(now.getTime() - ms).toISOString();
  const day = 24 * 60 * 60 * 1000;

  assert.equal(pruneRuns(support, now), false, "no runs file yet");
  rmSync(join(support, "operator"), { recursive: true, force: true });

  // appendRun keeps earlier lines, and a half-written last line stays on its own line.
  appendRun(support, { id: "old", at: at(90 * day + 1000) });
  appendRun(support, { id: "edge", at: at(90 * day) });
  assert.deepEqual(ids(), ["old", "edge"]);
  writeFileSync(file, readFileSync(file, "utf8") + "{\"id\":\"half");
  appendRun(support, { id: "new", at: at(0) });
  assert.deepEqual(ids(), ["old", "edge", "(unreadable)", "new"]);

  // Exactly 90 days stays, 90 days and 1 s goes; an unreadable line is kept for readers to skip.
  assert.equal(pruneRuns(support, now), true);
  assert.deepEqual(ids(), ["edge", "(unreadable)", "new"]);
  assert.ok(readFileSync(file, "utf8").endsWith("\n"));
  assert.deepEqual(readdirSync(join(support, "operator")).sort(), ["runs.jsonl", "runs.pruned"]);

  // Same local day: the file is not rewritten, even with an old line in it.
  appendRun(support, { id: "stale", at: at(200 * day) });
  const before = statSync(file);
  const later = new Date(2026, 11, 28, 23, 59, 59);
  assert.equal(pruneRuns(support, later), false);
  assert.deepEqual(ids(), ["edge", "(unreadable)", "new", "stale"]);
  assert.equal(statSync(file).ino, before.ino);

  // The next local day prunes again.
  assert.equal(pruneRuns(support, new Date(2026, 11, 29, 0, 0, 1)), true);
  assert.deepEqual(ids(), ["(unreadable)", "new"]);
});

test("F3 card texts keep the spacing inside a field", async () => {
  const { parseOperator, formatAnswer, formatEscalation } = await operator();
  const answer = parseOperator('DECISION: Search with rg -F "alpha  beta".\nEVIDENCE:\n- rg -F "alpha  beta" Sources → 2 hits\n- a\tb.swift:1');
  assert.equal(formatAnswer(answer),
    'Operator answer: Search with rg -F "alpha  beta".\nEvidence:\n- rg -F "alpha  beta" Sources → 2 hits\n- a\tb.swift:1');
  // A line break inside a field still never starts a new line in the comment.
  assert.equal(formatAnswer({ answer: "one\ntwo  three", evidence: ["x\r\ny"] }),
    "Operator answer: one two  three\nEvidence:\n- x y");
  const ask = formatEscalation({ question: "Keep  `a  b`?", category: "cost", evidence: ["cmd  x"],
    recommendation: "Run  it", options: ["A  1"], split: "S  2" });
  for (const text of ["Keep  `a  b`?", "- cmd  x", "Recommendation: Run  it", "1. A  1", "Split: S  2"]) {
    assert.ok(ask.includes(text), text);
  }
});

test("F4 operatorOn reads the key projectFor chose, never a case twin", async (t) => {
  const { operatorOn } = await operator();
  const support = supportDir(t);
  writeFileSync(join(support, "projects.json"), JSON.stringify({
    projects: { Storefront: { step9: { added: { repos: { "acme/web": {} } } } } },
  }));
  const on = () => operatorOn({ support, repo: "acme/web", business: "Storefront" });
  for (const rules of [{ Storefront: { operator: false }, storefront: { operator: true } },
    { storefront: { operator: true }, Storefront: { operator: false } },
    { storefront: { operator: true }, Storefront: { operator: true } }]) {
    writeFileSync(join(support, "project-rules.json"), JSON.stringify(rules));
    assert.equal(on(), false, JSON.stringify(rules));
  }
  // One key that differs only in case is the project's own entry.
  writeFileSync(join(support, "project-rules.json"), JSON.stringify({ STOREFRONT: { operator: true } }));
  assert.equal(on(), true);
});

test("F5 pruning keeps other rows byte for byte and drops only old rows with a contract time", async (t) => {
  const { pruneRuns, runTime } = await operator();
  const support = supportDir(t);
  const dir = join(support, "operator");
  const file = join(dir, "runs.jsonl");
  mkdirSync(dir, { recursive: true });
  const now = new Date(2026, 11, 28, 12, 0, 0);
  const old = new Date(now.getTime() - 200 * 24 * 60 * 60 * 1000).toISOString();
  const row = (fields) => Buffer.from(JSON.stringify({ v: 1, id: "x", ...fields }) + "\n");
  const badUtf8 = Buffer.concat([Buffer.from(`{"v":1,"id":"bad","at":"${old}","question":"`), Buffer.from([0xff, 0xfe]),
    Buffer.from('"}\n')]);
  const kept = [
    badUtf8,
    row({ id: "zero", at: 0 }),
    row({ id: "number", at: Date.parse(old) }),
    row({ id: "loose", at: old.slice(0, 10) }),
    row({ id: "impossible", at: "2026-02-30T00:00:00Z" }),
    Buffer.from("not json at all \u00e9\n"),
    // F6: a row that starts with a BOM is unreadable for the Swift reader, so it stays as it is, old `at` or not.
    Buffer.concat([Buffer.from([0xef, 0xbb, 0xbf]), row({ id: "bom", at: old })]),
    row({ id: "recent", at: now.toISOString() }),
  ];
  const dropped = [row({ id: "old", at: old }), row({ id: "old-offset", at: "2026-01-01T00:00:00.000+01:00" })];
  writeFileSync(file, Buffer.concat([dropped[0], ...kept.slice(0, 3), dropped[1], ...kept.slice(3)]));
  assert.equal(pruneRuns(support, now), true);
  assert.ok(readFileSync(file).equals(Buffer.concat(kept)));
  assert.equal(runTime("2026-12-27T14:00:00.5+01:00"), Date.parse("2026-12-27T14:00:00.5+01:00"));
  for (const bad of ["2026-12-27", "2026-12-27T14:00:00", "2026-02-29T00:00:00Z", "2026-12-27T24:00:00Z", 0, null]) {
    assert.equal(runTime(bad), null, String(bad));
  }
});

test("one form header per output: items that look like headers stay items", async () => {
  const { parseOperator } = await operator();
  const escalate = "ESCALATE: Which?\nCATEGORY: cost\nEVIDENCE:\n- a.swift:1\nRECOMMENDATION: A\nOPTIONS:\n- A";
  const decide = "DECISION: Use A.\nEVIDENCE:\n- a.swift:1";
  for (const output of [`${escalate}\n\n${decide}`, `${decide}\n**ESCALATE:** Which?`, `${decide}\n> decision : Use B.`]) {
    const parsed = parseOperator(output, "Q?");
    assert.deepEqual([parsed.category, parsed.recommendation], ["unsure", null], output);
  }
  const options = parseOperator("I looked.\n\nESCALATE: Which?\nCATEGORY: product\nEVIDENCE:\n- ESCALATE: quoted text\n" +
    "- a.swift:1\nRECOMMENDATION: A\nOPTIONS:\n- Decision: show the chosen action\n- Keep it");
  assert.equal(options.kind, "escalate");
  assert.equal(options.category, "product");
  assert.deepEqual(options.evidence, ["ESCALATE: quoted text", "a.swift:1"]);
  assert.deepEqual(options.options, ["Decision: show the chosen action", "Keep it"]);
  // F8: a bare `- ` item keeps the list open, so the next item stays an item even when it looks like a header.
  assert.deepEqual(parseOperator("EVIDENCE:\n- \n- ESCALATE: quoted text\nDECISION: Use A.\nEVIDENCE:\n- a.swift:1"),
    { kind: "answer", answer: "Use A.", evidence: ["a.swift:1"] });
  // The form's own grammar stays strict: a bare `- ` inside the form's list is outside the format.
  assert.equal(parseOperator("DECISION: Use A.\nEVIDENCE:\n- \n- a.swift:1").category, "unsure");
  const answer = parseOperator("Some prose first.\nDECISION: Use A.\nEVIDENCE:\n- ESCALATE: quoted text\n- DECISION: old note");
  assert.deepEqual(answer, { kind: "answer", answer: "Use A.", evidence: ["ESCALATE: quoted text", "DECISION: old note"] });
});

// ---- Operator in the dispatcher (CF-645) ----

const BOARD = "5f00000000000000000000a1";
const MINUTE = 60 * 1000;
const T0 = Date.parse("2026-12-28T10:00:00.000Z");

// A card of the project "Garden Office" (repo example/garden, added in the app) waiting for an answer in Building.
async function operatorCard(t, { on = true, dir = undefined } = {}) {
  const f = await lostSessionEngine(t, { dir });
  writeFileSync(join(f.support, "projects.json"), JSON.stringify({
    projects: { "Garden Office": { step9: { added: { repos: { "example/garden": {} } } } } },
  }));
  writeFileSync(join(f.support, "project-rules.json"), JSON.stringify({ "Garden Office": { operator: on } }));
  Object.assign(f.s, { business: "Garden Office", builder: "cf-builder" });
  f.card.idBoard = BOARD;
  f.time = T0;
  f.runs = () => {
    try { return readFileSync(join(f.support, "operator/runs.jsonl"), "utf8").trim().split("\n").filter(Boolean).map((line) => JSON.parse(line)); }
    catch (error) { if (error.code === "ENOENT") return []; throw error; }
  };
  f.asks = () => f.comments.filter((text) => text.startsWith("Sergio ask"));
  // One tick's step for the card, through the engine's own dispatch (quota retries, phases, the Operator's checks).
  f.step = (engine = f.engine, s = f.s) => engine.step(f.card, s, {});
  // The engine a restart makes from the state saved last.
  f.restart = () => { const state = JSON.parse(JSON.stringify(f.saved.at(-1))); return { engine: f.make(state), s: state.cards.card }; };
  f.ask = (text = "Builder asks: the existing retry helper or a new one?") => f.engine.decide(f.card, f.s, text, { to: "building" }, "question", "- F1 open");
  f.finish = async (thread, reply) => {
    f.idle = new Set([thread]);
    f.replies = { [thread]: reply };
    await f.engine.steps.deciding(f.card, f.s);
  };
  return f;
}

test("S1 operator answers a technical question without asking", async (t) => {
  const f = await operatorCard(t);
  await f.ask();
  assert.equal(f.s.phase, "deciding");
  assert.deepEqual(f.s.operator, { until: "2026-12-28T11:00:00.000Z", startedAt: "2026-12-28T10:00:00.000Z" });
  assert.deepEqual(f.saved.at(-1).cards.card.operator, f.s.operator, "the window is saved with the start");
  assert.ok(f.starts[0].prompt.startsWith("Card: CF-9\nRepo: example/garden\nPR: none yet\n\nYou are the Operator."), "the Operator's prompt replaces the decider's");
  assert.ok(f.starts[0].prompt.endsWith("SPLIT: <proposal to split the card, optional line>\n"), "nothing after the output forms");
  assert.ok(f.starts[0].prompt.includes("Builder asks: the existing retry helper or a new one?"));
  assert.ok(f.starts[0].prompt.includes("- F1 open"));
  assert.deepEqual([f.starts[0].role, f.starts[0].access, f.starts[0].provider], ["decider", "full", "claudeAgent"]);
  assert.equal(f.s.decisions, 1, "the Operator uses the decider's counter");

  f.time = T0 + 4 * MINUTE;
  await f.finish("cf-session-1", "I read the repo.\n\n" + example("operator-agent-decision"));
  const answer = f.comments.find((text) => text.startsWith("Operator answer:"));
  assert.equal(answer, example("operator-answer"));
  assert.deepEqual(f.asks(), [], "no decision request");
  assert.equal(f.s.ask, undefined);
  assert.equal(f.s.phase, "building");
  assert.deepEqual(f.sent, [{ id: "cf-builder", text: "Answer from the Operator: Use the existing retry helper.", delivery: `op-CF-9-${T0}` }]);
  assert.deepEqual(f.settled, ["cf-session-1"]);
  assert.equal(f.s.operator, undefined);
  assert.deepEqual(f.runs(), [{
    v: 1, id: `op-CF-9-${T0}`, card: "CF-9", project: "Garden Office", repo: "example/garden",
    at: "2026-12-28T10:00:00.000Z", endedAt: "2026-12-28T10:04:00.000Z", question: "Builder asks: the existing retry helper or a new one?",
    outcome: "answered", category: null, reason: null,
    evidence: ["Sources/Net/Retry.swift:12 retry(times:delay:) is used by three callers.", "Tests/NetTests/RetryTests.swift covers it."],
    answer: "Use the existing retry helper.", recommendation: null, options: [], split: null, thread: "cf-session-1", board: BOARD,
  }]);
});

test("a run carries the card's board only when the card has one", async (t) => {
  const f = await operatorCard(t);
  delete f.card.idBoard;
  await f.ask();
  await f.finish("cf-session-1", example("operator-agent-decision"));
  assert.equal(f.runs().length, 1);
  assert.equal(Object.hasOwn(f.runs()[0], "board"), false);
});

test("S1 rule off keeps the decider path", async (t) => {
  const { run, patches } = await import("./patch-dispatcher.mjs");
  const replies = {
    decision: "I read the diff.\nDECISION: Plant thyme in the north bed.",
    escalation: "Basil costs money.\nESCALATE: a new seed vendor.",
    operatorForm: example("operator-agent-decision"),
    malformed: "I could not decide.",
  };
  const outcome = (f) => ({ comments: f.comments, state: f.state, sent: f.sent, starts: f.starts, settled: f.settled, saved: f.saved, events: f.events });
  for (const [name, reply] of Object.entries(replies)) {
    for (const rules of ["off", "missing"]) {
      const withOperator = await operatorCard(t, { on: false });
      const dir = setup(t);
      run(["apply", dir], earlierKit(patches, operatorPairs));
      assert.ok(!readFileSync(join(dir, "lib/engine.mjs"), "utf8").includes("operator"), "the engine without the Operator");
      const without = await operatorCard(t, { on: false, dir });
      if (rules === "missing") rmSync(join(withOperator.support, "project-rules.json"));
      for (const f of [withOperator, without]) {
        await f.ask();
        f.time = T0 + 90 * MINUTE; // past the window: nothing times out without the rule
        await f.engine.steps.deciding(f.card, f.s);
        await f.finish("cf-session-1", reply);
      }
      assert.deepEqual(outcome(withOperator), outcome(without), `${name}, rule ${rules}`);
      assert.equal(withOperator.s.operator, undefined);
      assert.deepEqual(withOperator.runs(), [], `${name}: no run without the rule`);
    }
  }
});

test("S3 operator escalation reaches Decisions in the contract format", async (t) => {
  const { parseOperator, formatEscalation } = await operator();
  const f = await operatorCard(t);
  await f.ask("Builder asks: should export include billing?");
  const output = "I checked the exporter.\n\n" + example("operator-agent-escalate");
  assert.match(output, /\nSPLIT: /);
  f.time = T0 + 7 * MINUTE;
  await f.finish("cf-session-1", output);
  const block = formatEscalation(parseOperator(output, "Builder asks: should export include billing?"));
  assert.equal(block, example("operator-escalation"));
  assert.equal(f.s.ask, block, "the decision request is exactly the contract block");
  assert.deepEqual(f.s.resume, { to: "building" });
  assert.equal(f.s.phase, "asking");
  assert.deepEqual(f.asks(), [`Sergio ask: ${block}\nReply with a comment on this card; I pass it on and resume.`]);
  assert.deepEqual(f.sent, [], "the builder is not resumed");
  assert.ok(!f.comments.some((text) => text.startsWith("Operator answer:")));
  const [line] = f.runs();
  assert.equal(f.runs().length, 1);
  assert.equal(line.outcome, "escalated");
  assert.equal(line.category, "product");
  assert.equal(line.split, "Ship export without billing first, then a card for billing.");
  assert.equal(line.board, BOARD);
});

test("an Operator reply outside the form and a dropped finding escalate, never answer", async (t) => {
  for (const [reply, category] of [["I think the helper is fine.", "unsure"],
    ["DECISION: drop F1, it is out of scope.\nEVIDENCE:\n- Sources/A.swift:3 untouched", "review-findings"]]) {
    const f = await operatorCard(t);
    await f.ask();
    await f.finish("cf-session-1", reply);
    assert.equal(f.s.phase, "asking", reply);
    assert.ok(f.s.ask.startsWith("Operator escalated: Builder asks: the existing retry helper or a new one?\nWhy it is yours: " + category), reply);
    assert.deepEqual(f.sent, []);
    assert.deepEqual(f.runs().map(({ outcome, category: c }) => [outcome, c]), [["escalated", category]]);
  }
});

test("quiet window 59 and 61 minutes, survives restart", async (t) => {
  const f = await operatorCard(t);
  await f.ask();
  const saved = f.saved.at(-1);
  assert.equal(saved.cards.card.operator.until, "2026-12-28T11:00:00.000Z");

  // F1: the checkpoint decide() saves holds the deciding phase with the window.
  assert.equal(saved.cards.card.phase, "deciding");
  f.time = T0 + 59 * MINUTE;
  await f.step();
  assert.equal(f.s.phase, "deciding");
  assert.deepEqual(f.asks(), []);
  assert.deepEqual(f.runs(), []);

  // A dispatcher restarted from that checkpoint keeps the same deadline through its normal dispatch: quiet at 59
  // minutes, asking at 61.
  const { engine, s } = f.restart();
  await f.step(engine, s);
  assert.equal(s.phase, "deciding");
  assert.deepEqual(f.asks(), []);
  f.time = T0 + 61 * MINUTE;
  await f.step(engine, s);
  assert.equal(s.phase, "asking");
  assert.equal(s.ask, "Builder asks: the existing retry helper or a new one?", "the question reaches Decisions as today");
  assert.deepEqual(s.resume, { to: "building" });
  assert.equal(f.asks().length, 1);
  assert.deepEqual(f.stopped, ["cf-session-1"], "the session stops");
  assert.equal(s.operator, undefined);
  assert.deepEqual(f.runs().map(({ outcome, endedAt, thread, board }) => ({ outcome, endedAt, thread, board })),
    [{ outcome: "timedOut", endedAt: "2026-12-28T11:01:00.000Z", thread: "cf-session-1", board: BOARD }]);

  // The first engine, still running on its own state, times out at 61 minutes too.
  await f.step();
  assert.equal(f.s.phase, "asking");
  assert.deepEqual(f.sent, []);
});

test("a window with an unreadable time ends at once instead of never", async (t) => {
  const f = await operatorCard(t);
  await f.ask();
  f.s.operator.until = "soon";
  await f.engine.steps.deciding(f.card, f.s);
  assert.equal(f.s.phase, "asking");
  assert.deepEqual(f.runs().map(({ outcome }) => outcome), ["timedOut"]);
});

test("session swap records one run", async (t) => {
  const f = await operatorCard(t);
  await f.ask();
  const window = f.s.operator;
  f.time = T0 + 20 * MINUTE;
  f.gone.add("cf-session-1");
  await f.engine.steps.deciding(f.card, f.s);
  assert.equal(f.starts.length, 2);
  assert.deepEqual(f.starts[1], f.starts[0], "the same Operator prompt in the new session");
  assert.equal(f.s.decision.thread, "cf-session-2");
  assert.deepEqual(f.s.operator, window, "a swap never extends the window");
  assert.deepEqual(f.runs(), [], "a swap is not the end of the run");
  f.time = T0 + 25 * MINUTE;
  await f.finish("cf-session-2", example("operator-agent-decision"));
  assert.equal(f.s.decisions, 1);
  assert.equal(f.s.phase, "building");
  assert.deepEqual(f.runs().map(({ outcome, thread, at }) => ({ outcome, thread, at })),
    [{ outcome: "answered", thread: "cf-session-2", at: "2026-12-28T10:00:00.000Z" }]);
  assert.deepEqual(f.asks(), []);
});

test("an Operator session that fails records one failed run and asks as before", async (t) => {
  const f = await operatorCard(t);
  await f.ask();
  f.t3.status = async () => ({ state: "error", lastError: "boom" });
  await f.engine.steps.deciding(f.card, f.s);
  assert.equal(f.s.ask, "Builder asks: the existing retry helper or a new one? (decider could not run: boom)");
  assert.deepEqual(f.runs().map(({ outcome, reason }) => ({ outcome, reason })), [{ outcome: "failed", reason: "The Operator could not run: boom" }]);
  assert.equal(f.s.operator, undefined);
});

test("a window a question left without an end is recorded once, when the next question starts", async (t) => {
  const f = await operatorCard(t);
  await f.ask("Builder asks: thyme?");
  f.s.phase = "building"; // ended outside the Operator's paths, as a restart during a replacement does
  await f.ask("Builder asks: basil?");
  assert.deepEqual(f.runs().map(({ outcome, question }) => ({ outcome, question })), [{ outcome: "failed", question: "Builder asks: thyme?" }]);
  assert.equal(f.s.operator.startedAt, "2026-12-28T10:00:00.000Z");
  assert.equal(f.s.decision.ask, "Builder asks: basil?");
});

test("the tick prunes old runs once a day", async (t) => {
  const f = await operatorCard(t);
  mkdirSync(join(f.support, "operator"));
  const old = JSON.stringify({ v: 1, at: "2026-01-01T00:00:00.000Z" }), recent = JSON.stringify({ v: 1, at: "2026-12-27T00:00:00.000Z" });
  writeFileSync(join(f.support, "operator/runs.jsonl"), `${old}\n${recent}\n`);
  Object.assign(f.t3, { modelSelection: async () => ({}) });
  const trello = { ready: [], building: [], done: [] };
  const { makeEngine } = await import(pathToFileURL(join(f.dir, "lib/engine.mjs")));
  await makeEngine({ cfg: f.cfg, state: f.state, t3: f.t3, trello, now: () => f.time }).tick();
  assert.equal(readFileSync(join(f.support, "operator/runs.jsonl"), "utf8"), `${recent}\n`);
});

test("apply installs lib/operator.mjs whole and refuses a different one", async (t) => {
  const dir = setup(t);
  runPatch("apply", dir);
  const module = join(dir, "lib/operator.mjs");
  assert.equal(readFileSync(module, "utf8"), readFileSync(new URL("operator.mjs", import.meta.url), "utf8"));
  const installed = snapshot(dir);
  runPatch("apply", dir);
  assert.deepEqual(snapshot(dir), installed);
  writeFileSync(module, "// someone else's operator\n");
  const before = snapshot(dir);
  for (const mode of ["check", "apply"]) {
    assert.throws(() => runPatch(mode, dir), /lib\/operator\.mjs already exists with different contents/);
    assert.deepEqual(snapshot(dir), before);
  }
});

test("a dispatcher with the CF-638 kit gets only the Operator pairs and module, and applying again changes nothing", async (t) => {
  const { run, patches, patch: apply } = await import("./patch-dispatcher.mjs");
  const dir = setup(t);
  const original = snapshot(dir);
  run(["apply", dir], earlierKit(patches, operatorPairs));
  rmSync(join(dir, "lib/operator.mjs"));
  const earlier = snapshot(dir);
  const engine = join(dir, "lib/engine.mjs");
  runPatch("check", dir);
  assert.deepEqual(snapshot(dir), earlier);
  runPatch("apply", dir);
  const upgraded = snapshot(dir);
  assert.equal(upgraded[engine], apply(earlier[engine], "lib/engine.mjs", operatorPairs).output, "only the Operator pairs were applied");
  assert.equal(upgraded[engine + ".before-native-agents"], original[engine]);
  assert.ok(upgraded[join(dir, "lib/operator.mjs")]);
  for (const path of Object.keys(earlier)) if (path !== engine) assert.equal(upgraded[path], earlier[path], path);
  runPatch("apply", dir);
  assert.deepEqual(snapshot(dir), upgraded);
});

// ---- CF-645 review round 1 ----

test("F2 a lost session waiting for quota still times out at 61 minutes and never starts a replacement", async (t) => {
  const f = await operatorCard(t);
  await f.ask();
  f.time = T0 + 20 * MINUTE;
  f.state.depleted = { claudeAgent: T0 + 10 * 60 * MINUTE }; // the decider's only provider is out for ten hours
  f.gone.add("cf-session-1");
  await f.step();
  assert.ok(f.s.quotaDecision, "the replacement waits for quota");
  assert.equal(f.starts.length, 1);
  f.time = T0 + 59 * MINUTE;
  await f.step();
  assert.deepEqual(f.asks(), [], "quiet within the window");
  f.time = T0 + 61 * MINUTE;
  await f.step();
  assert.equal(f.s.phase, "asking");
  assert.equal(f.s.ask, "Builder asks: the existing retry helper or a new one?");
  assert.equal(f.s.quotaDecision, undefined, "the quota wait ends with the question");
  assert.deepEqual(f.runs().map(({ outcome }) => outcome), ["timedOut"]);
  f.time = T0 + 90 * MINUTE;
  delete f.state.depleted;
  await f.step();
  assert.equal(f.starts.length, 1, "no replacement after the window");
  assert.equal(f.asks().length, 1);
});

test("F2 a reply read that ends past the window is a timeout, not an answer", async (t) => {
  const f = await operatorCard(t);
  await f.ask();
  f.time = T0 + 59 * MINUTE;
  f.idle = new Set(["cf-session-1"]);
  f.t3.read = async () => { f.time = T0 + 61 * MINUTE; return example("operator-agent-decision"); };
  await f.step();
  assert.equal(f.s.phase, "asking");
  assert.deepEqual(f.sent, [], "the builder gets no answer");
  assert.ok(!f.comments.some((text) => text.startsWith("Operator answer:")));
  assert.deepEqual(f.runs().map(({ outcome }) => outcome), ["timedOut"]);
});

test("F3 a restart from any checkpoint of an answered run sends one answer and writes one line", async (t) => {
  const f = await operatorCard(t);
  await f.ask();
  f.time = T0 + 10 * MINUTE;
  f.gone.add("cf-session-1");
  await f.step(); // the replacement
  assert.equal(f.s.decision.thread, "cf-session-2");
  const from = f.saved.length;
  f.idle = new Set(["cf-session-2"]);
  f.replies = { "cf-session-2": example("operator-agent-decision") };
  f.time = T0 + 12 * MINUTE;
  await f.step();
  assert.equal(f.sent.length, 1);
  assert.equal(f.runs().length, 1);
  const checkpoints = f.saved.slice(from - 1);
  assert.equal(f.saved.at(-1).cards.card.operator, undefined, "the last checkpoint has the run ended");
  for (const [i, checkpoint] of checkpoints.entries()) {
    const sent = f.sent.length;
    const state = JSON.parse(JSON.stringify(checkpoint));
    await f.step(f.make(state), state.cards.card);
    assert.equal(f.runs().length, 1, `checkpoint ${i}: one line`);
    assert.equal(f.runs()[0].outcome, "answered");
    assert.equal(f.sent.length, sent, `checkpoint ${i}: the builder already has the answer`);
    assert.equal(state.cards.card.operator, undefined, `checkpoint ${i}: the run ends`);
    assert.equal(state.cards.card.phase, "building");
  }
  // Once the outcome is saved, a replay never reads the reply again: it finishes what the first attempt started.
  const answered = checkpoints.find((cp) => cp.cards.card.operator?.end && !cp.cards.card.operator.done?.length);
  assert.ok(answered);
  const state = JSON.parse(JSON.stringify(answered));
  f.replies = { "cf-session-2": "ESCALATE: something else entirely" };
  await f.step(f.make(state), state.cards.card);
  assert.equal(state.cards.card.phase, "building");
  assert.equal(f.sent.at(-1).text, "Answer from the Operator: Use the existing retry helper.");
});

test("F4 an interrupted replacement that asks Sergio ends the run at once", async (t) => {
  const f = await operatorCard(t);
  await f.ask();
  f.time = T0 + 10 * MINUTE;
  f.gone.add("cf-session-1");
  f.failStart = new Error("the dispatcher stopped");
  await assert.rejects(f.step(), /the dispatcher stopped/);
  assert.equal(f.s.sessionSwaps.decider.starting, true);
  f.failStart = null;
  const { engine, s } = f.restart();
  await f.step(engine, s);
  assert.equal(s.phase, "asking");
  assert.match(s.ask, /dispatcher stopped while it started a new one/);
  assert.equal(s.operator, undefined);
  assert.deepEqual(f.runs().map(({ outcome, reason, board }) => ({ outcome, reason, board })),
    [{ outcome: "failed", reason: "The question left the Operator before it finished.", board: BOARD }]);
  assert.equal(f.saved.at(-1).cards.card.operator, undefined, "saved without the window");
});

test("F5 an escalation longer than a Trello comment is cut, keeps its sections, and a failed post is retried", async (t) => {
  const f = await operatorCard(t);
  await f.ask();
  const evidence = Array.from({ length: 300 }, (_, i) => `- Sources/Export/Part${i}.swift:${i} ${"the exporter writes every row twice ".repeat(3)}`);
  const output = ["ESCALATE: Should export include billing?", "CATEGORY: product", "EVIDENCE:", ...evidence,
    "RECOMMENDATION: Ship export without billing first.", "OPTIONS:", "- Without billing", "- With billing",
    "SPLIT: Export first, then billing."].join("\n");
  f.idle = new Set(["cf-session-1"]);
  f.replies = { "cf-session-1": output };
  f.failComment = { test: () => true }; // Trello is down for the first attempt
  await assert.rejects(f.step(), /Trello is down/);
  assert.equal(f.s.phase, "deciding", "a failed post leaves the question to retry");
  assert.equal(f.s.ask, undefined);
  assert.deepEqual(f.runs(), []);
  f.failComment = { test: (text) => `Dispatcher | ${text}`.length > 16_384 }; // Trello's own limit
  await f.step();
  assert.equal(f.s.phase, "asking");
  const [ask] = f.asks();
  assert.ok(`Dispatcher | ${ask}`.length <= 16_384, `${ask.length}`);
  const order = ["Operator escalated: Should export include billing?", "\nWhy it is yours: product", "\nEvidence:\n- Sources/Export/Part0",
    "\nRecommendation: Ship export without billing first.", "\nOptions:\n1. Without billing\n2. With billing", "\nSplit: Export first, then billing."];
  let at = -1;
  for (const part of order) { const next = f.s.ask.indexOf(part); assert.ok(next > at, part); at = next; }
  const [line] = f.runs();
  assert.equal(f.runs().length, 1);
  assert.equal(line.evidence.length, 300, "the run keeps every item");
  // With CherryAgent as the card store, the block goes whole.
  const g = await operatorCard(t);
  g.cfg.store = { kind: "cherry" };
  await g.ask();
  await g.finish("cf-session-1", output);
  const { parseOperator, formatEscalation } = await operator();
  assert.equal(g.s.ask, formatEscalation(parseOperator(output, "Builder asks: the existing retry helper or a new one?")));
});

// ---- CF-645 review round 2 ----

// Sergio's ruling on F3: the send is idempotent through its delivery ID, the run id; it is sent again after a restart or
// a lost reply, and the card moves on only after an ok.
async function answerReady(t) {
  const f = await operatorCard(t);
  await f.ask();
  f.time = T0 + 5 * MINUTE;
  f.idle = new Set(["cf-session-1"]);
  f.replies = { "cf-session-1": example("operator-agent-decision") };
  return f;
}
const answerSent = { id: "cf-builder", text: "Answer from the Operator: Use the existing retry helper.", delivery: `op-CF-9-${T0}` };

test("F3 a restart before the send gives one send", async (t) => {
  const f = await answerReady(t);
  f.failSend = new Error("the dispatcher stopped");
  await assert.rejects(f.step(), /the dispatcher stopped/);
  f.failSend = null;
  assert.deepEqual(f.sent, []);
  assert.equal(f.s.phase, "deciding", "no ok, so the card did not move on");
  const { engine, s } = f.restart();
  assert.equal(Object.hasOwn(s.operator, "delivering"), false);
  await f.step(engine, s);
  assert.deepEqual(f.sent, [answerSent]);
  assert.equal(s.phase, "building");
  assert.equal(s.operator, undefined);
  assert.deepEqual(f.runs().map(({ id, outcome }) => ({ id, outcome })), [{ id: `op-CF-9-${T0}`, outcome: "answered" }]);
  assert.equal(f.comments.filter((text) => text.startsWith("Operator answer:")).length, 1);
});

test("F3 an answer the agent accepted but whose reply was lost gives one send", async (t) => {
  for (const restart of [false, true]) {
    const f = await answerReady(t);
    f.loseReply = true;
    await assert.rejects(f.step(), /the reply was lost/);
    f.loseReply = false;
    assert.deepEqual(f.sent, [answerSent], "the agent has it");
    assert.equal(f.s.phase, "deciding", "no ok, so the card did not move on");
    const { engine, s } = restart ? f.restart() : { engine: f.engine, s: f.s };
    await f.step(engine, s); // sent again with the same delivery ID: ok, nothing more reaches the agent
    assert.deepEqual(f.sent, [answerSent], `restart ${restart}`);
    assert.equal(s.phase, "building");
    assert.equal(s.operator, undefined);
    assert.deepEqual(f.runs().map(({ outcome }) => outcome), ["answered"], `restart ${restart}`);
  }
});

test("F3 a legacy builder thread gets the answer without a delivery ID, as today", async (t) => {
  const f = await answerReady(t);
  f.s.builder = "t3-builder";
  await f.step();
  assert.deepEqual(f.sent, [{ id: "t3-builder", text: "Answer from the Operator: Use the existing retry helper." }]);
});

test("F6 an answer with more evidence than a Trello comment holds is cut to fit; the run keeps it whole", async (t) => {
  const f = await operatorCard(t);
  f.failComment = { test: (text) => `Dispatcher | ${text}`.length > 16_384 };
  await f.ask();
  const evidence = Array.from({ length: 300 }, (_, i) => `- Sources/Net/Retry${i}.swift:${i} ${"retry(times:delay:) is used here ".repeat(3)}`);
  const output = ["DECISION: Use the existing retry helper.", "EVIDENCE:", ...evidence].join("\n");
  f.idle = new Set(["cf-session-1"]);
  f.replies = { "cf-session-1": output };
  f.time = T0 + 30 * MINUTE;
  await f.step();
  const [comment] = f.comments.filter((text) => text.startsWith("Operator answer:"));
  assert.ok(comment, "the answer is posted");
  assert.ok(`Dispatcher | ${comment}`.length <= 16_384);
  assert.ok(comment.startsWith("Operator answer: Use the existing retry helper.\nEvidence:\n- Sources/Net/Retry0.swift:0"));
  assert.deepEqual(f.sent, [{ id: "cf-builder", text: "Answer from the Operator: Use the existing retry helper.", delivery: `op-CF-9-${T0}` }]);
  assert.deepEqual(f.asks(), []);
  const [line] = f.runs();
  assert.equal(f.runs().length, 1);
  assert.equal(line.outcome, "answered");
  assert.equal(line.evidence.length, 300, "the run keeps every item whole");
  assert.equal(line.evidence[299], evidence[299].slice(2).trim());
  // With CherryAgent as the card store, the comment is whole.
  const g = await operatorCard(t);
  g.cfg.store = { kind: "cherry" };
  await g.ask();
  await g.finish("cf-session-1", output);
  const { parseOperator, formatAnswer } = await operator();
  assert.ok(g.comments.includes(formatAnswer(parseOperator(output))));
});

test("F1 the checkpoint decide() saves holds the deciding phase with the window, and a restart from it times out", async (t) => {
  const f = await operatorCard(t);
  await f.ask();
  const checkpoints = f.saved.filter((state) => state.cards.card.operator);
  assert.ok(checkpoints.length >= 1);
  for (const state of checkpoints) assert.equal(state.cards.card.phase, "deciding", "never a window without the phase");
  f.time = T0 + 61 * MINUTE;
  const { engine, s } = f.restart();
  await f.step(engine, s);
  assert.equal(s.phase, "asking");
  assert.deepEqual(f.runs().map(({ outcome }) => outcome), ["timedOut"]);
});
