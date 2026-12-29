import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { cpSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import { fileURLToPath, pathToFileURL } from "node:url";

const here = (name) => fileURLToPath(new URL(name, import.meta.url));
const fakeCLIs = here("../../Tests/Fixtures/fake-clis/");
const repo = "example/garden";
const codex = { provider: "codex", model: "default", effort: "medium" };
const claude = { provider: "claudeAgent", model: "opus", effort: "medium" };
const agy = { provider: "antigravity", model: "default", effort: "medium" };
const activities = ["interviewer", "researcher", "planner", "refuter", "question", "brief", "digest", "newTask",
  "builder", "verifier", "decider"];

async function setup(t) {
  const dir = mkdtempSync(join(tmpdir(), "cf-dispatcher-"));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  cpSync(here("fixtures/"), dir, { recursive: true });
  const home = join(dir, "home");
  const native = join(home, "Library/Application Support/Cherry Flow/bin");
  mkdirSync(native, { recursive: true });
  const previousHome = process.env.HOME;
  process.env.HOME = home;
  t.after(() => {
    if (previousHome === undefined) delete process.env.HOME;
    else process.env.HOME = previousHome;
  });
  const log = join(dir, "native.log");
  const limits = join(dir, "limits.json");
  writeFileSync(limits, "[]");
  writeFileSync(join(native, "cherry-flow"), `#!/bin/sh
set -eu
log=${shellQuote(log)}
limits=${shellQuote(limits)}
[ "$1" = agent ]
shift
printf '%s\\n' "$*" >> "$log"
case "$1" in
  limits) cat "$limits" ;;
  new)
    case " $* " in
      *" verify "*) printf '{"thread":"cf-review"}\\n' ;;
      *) printf '{"thread":"cf-builder"}\\n' ;;
    esac ;;
  status) printf '{"state":"idle"}\\n' ;;
  read) printf '{"text":"Native reply"}\\n' ;;
  model) printf '{"instanceId":"codex"}\\n' ;;
  send)
    shift
    while [ "$#" -gt 0 ]; do
      if [ "$1" = --prompt-file ]; then
        [ "$(cat "$2")" = "Plant another row." ]
        printf '{"ok":true}\\n'
        exit
      fi
      shift
    done
    exit 2 ;;
  *) exit 2 ;;
esac
`, { mode: 0o700 });

  const legacyState = join(dir, "legacy-state");
  writeFileSync(legacyState, "running");
  writeFileSync(join(dir, "lib/adapters.mjs"), `
import { execFileSync } from "node:child_process";
import { readFileSync } from "node:fs";
const dir = ${JSON.stringify(dir)};
export function t3Cli({ t3ctl }) {
  const run = (cmd, id = "") => execFileSync(t3ctl, [cmd, id], {
    encoding: "utf8", env: {
      PATH: "/usr/bin:/bin", HOME: ${JSON.stringify(home)}, FAKE_LOG: dir,
      FAKE_CLIS: ${JSON.stringify(fakeCLIs)}, FAKE_FIXTURES: dir,
      FAKE_T3_STATE: readFileSync(${JSON.stringify(legacyState)}, "utf8"),
    },
  }).trim();
  return { start: () => run("new"), limits: async () => [],
    status: (id) => JSON.parse(run("status", id)), read: (id) => run("read", id),
    send: (id) => run("send", id),
  };
}
export const ghCli = () => ({});
export const envCheck = () => ({});
`);
  execFileSync(process.execPath, [here("patch-dispatcher.mjs"), "apply", dir]);
  const { dispatcher, validate } = await import(pathToFileURL(join(dir, "dispatcher.mjs")));
  const overrides = await import(pathToFileURL(join(dir, "lib/overrides.mjs")));
  const state = { cards: {} };
  const comments = [];
  const cards = { ready: [], building: [], done: [], comment: async (text) => comments.push(text) };
  const config = { repo: { builder: claude, verifier: codex }, t3ctl: join(fakeCLIs, "t3ctl") };
  const createCard = (id, shortLink) => ({ id, shortLink, clone: { path: dir } });
  return {
    dir, cards, state, config, comments, limits, legacyState, overrides, validate, createCard,
    engine: (now) => dispatcher({ cards, state, cfg: config, now }),
    nativeCalls: () => readFileSync(log, "utf8").trim().split("\n"),
    legacyCalls: () => readFileSync(join(dir, "t3ctl.args"), "utf8").trim().split("\n"),
  };
}

function shellQuote(value) {
  return "'" + value.replaceAll("'", "'\\''") + "'";
}

test("S2 the dispatcher starts a Codex review of Codex's own work from the saved overrides", async (t) => {
  const f = await setup(t);
  const file = join(f.dir, "dispatcher-overrides.json");
  writeFileSync(file, JSON.stringify({
    connectedProviders: ["codex"],
    models: Object.fromEntries(activities.map((activity) => [activity, codex])),
    fallback: Object.fromEntries(activities.map((activity) => [activity, [codex]])),
  }));
  const { mergeOverrides, settingsFor, cardRc } = f.overrides;
  const merged = mergeOverrides({ repos: { [repo]: f.config.repo }, fallback: {} }, JSON.parse(readFileSync(file, "utf8")));
  const rc = cardRc(merged, repo, settingsFor(merged, repo));
  f.validate({ [repo]: rc });
  Object.assign(f.config, merged, { repo: rc });
  const card = f.createCard("new", "CF-1");
  f.cards.ready.push(card);
  const engine = f.engine();
  await engine.tick();
  const saved = f.state.cards.new;
  assert.equal(saved.builder, "cf-builder");
  await engine.review(card, { ...saved, repo }, rc, "Check the thyme.");
  assert.deepEqual(f.comments, ["Builder started: thread cf-builder", "Verifier started: thread cf-review"]);
  const starts = f.nativeCalls().filter((call) => call.startsWith("new "));
  assert.equal(starts.length, 2);
  assert.ok(starts.every((call) => call.includes("--provider codex")));
});

test("S4 exhausted builders get one comment across ticks and launch at the first reset", async (t) => {
  const f = await setup(t);
  const resetAt = "2026-12-24T16:00:00.000Z";
  const reset = Date.parse(resetAt);
  let now = reset - 31_000;
  writeFileSync(f.limits, JSON.stringify([
    { id: "cf-claude", provider: claude.provider, resetAt: new Date(reset + 60_000).toISOString() },
    { id: "cf-codex", provider: codex.provider, resetAt },
    { id: "cf-agy", provider: agy.provider, resetAt: new Date(reset + 30_000).toISOString() },
  ]));
  f.config.repo.fallbacks = { builder: [codex, agy] };
  f.cards.ready.push(f.createCard("new", "CF-2"));
  const engine = f.engine(() => now);
  await engine.tick();
  await engine.tick();
  assert.deepEqual(f.comments, [`Waiting for quota until ${resetAt}`]);
  assert.deepEqual(f.nativeCalls(), ["limits", "limits"]);
  assert.deepEqual(f.state.cards, {});

  now = reset;
  await engine.tick();
  assert.equal(f.state.cards.new.builder, "cf-builder");
  assert.deepEqual(f.comments, [`Waiting for quota until ${resetAt}`, "Builder started: thread cf-builder"]);
  assert.ok(f.nativeCalls().some((call) => call.startsWith("new ") && call.includes("--provider codex")));
  assert.deepEqual(f.state.quotaWaits, {});
});

test("S5 dispatcher ticks keep the old card on t3ctl and route the new card and correction to Cherry Flow", async (t) => {
  const f = await setup(t);
  const old = f.createCard("old", "CF-3");
  const modern = f.createCard("new", "CF-4");
  f.state.cards.old = { builder: "t3-existing" };
  f.cards.ready.push(modern);
  f.cards.building.push(old);
  const engine = f.engine();
  await engine.tick();
  assert.equal(f.state.cards.new.builder, "cf-builder");
  assert.deepEqual(f.legacyCalls(), ["--- invocation ---", "arg: status", "arg: t3-existing"]);

  f.cards.ready.pop();
  f.cards.building.push(modern);
  writeFileSync(f.legacyState, "idle");
  await engine.tick();
  await engine.sendTaskBuilder(f.state.cards.new, "send back", "Plant another row.");
  const legacyThroughDone = f.legacyCalls();
  assert.deepEqual(legacyThroughDone, [
    "--- invocation ---", "arg: status", "arg: t3-existing",
    "--- invocation ---", "arg: status", "arg: t3-existing",
    "--- invocation ---", "arg: read", "arg: t3-existing",
  ]);
  f.cards.building.shift();
  f.cards.done.push(old);
  await engine.tick();
  assert.deepEqual(f.legacyCalls(), legacyThroughDone);
  const calls = f.nativeCalls().filter((call) => call !== "limits");
  assert.equal(calls.filter((call) => call.startsWith("new ")).length, 1);
  assert.ok(calls[0].includes("CF-4"));
  assert.ok(calls.some((call) => call.startsWith("send --thread cf-builder ")));
  assert.ok(calls.slice(1).every((call) => call.includes("--thread cf-builder")));
});

// ---- Operator end to end (CF-647) ----
// The kit is applied to a copy of the fixture dispatcher, which runs against a fake `cherry-flow agent` CLI. The run
// lines, the S1 comments and the S3 ask it writes are the fixtures CherryCore's OperatorEndToEndTests read, so a change
// on either side fails here or there. UPDATE_OPERATOR_FIXTURES=1 writes them again.

const operatorFixtures = here("../../Tests/CherryCoreTests/Fixtures/operator/");
const BOARD = "5f00000000000000000000a1";
const T0 = Date.parse("2026-12-28T10:00:00.000Z");
const MINUTE = 60 * 1000;
// HOME as the process started with it; every Operator case must find it again, never a case's deleted fixture.
const processHome = process.env.HOME;

function matchesFixture(name, actual) {
  const path = join(operatorFixtures, name);
  if (process.env.UPDATE_OPERATOR_FIXTURES === "1") writeFileSync(path, actual);
  assert.equal(actual, readFileSync(path, "utf8"), `${name} is what the dispatcher writes`);
}

// A fake CherryAgent CLI: each call is logged with the text of its prompt file. `new` opens cf-decider-<n>; a thread is
// idle once the test gives it a reply; a send whose delivery ID the thread already has sends nothing, as CherryAgent does.
async function operatorSetup(t, { rules } = {}) {
  assert.equal(process.env.HOME, processHome, "an earlier case left HOME pointing at its fixture");
  const dir = mkdtempSync(join(tmpdir(), "cf-operator-"));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  cpSync(here("fixtures/"), dir, { recursive: true });
  const home = join(dir, "home");
  const bin = join(home, "Library/Application Support/Cherry Flow/bin");
  mkdirSync(bin, { recursive: true });
  const previousHome = process.env.HOME;
  process.env.HOME = home;
  t.after(() => {
    if (previousHome === undefined) delete process.env.HOME;
    else process.env.HOME = previousHome;
  });
  const agentState = join(dir, "agent-state.json");
  const log = join(dir, "agent.log");
  writeFileSync(agentState, JSON.stringify({ next: 0, replies: {}, delivered: [] }));
  writeFileSync(join(bin, "cherry-flow"), `#!${process.execPath}
const fs = require("node:fs");
const [, , verb, cmd, ...args] = process.argv;
if (verb !== "agent") process.exit(2);
const file = ${JSON.stringify(agentState)};
const state = JSON.parse(fs.readFileSync(file, "utf8"));
const value = (name) => {
  const i = args.indexOf("--" + name);
  if (i >= 0) return args[i + 1];
  const eq = args.find((arg) => arg.startsWith("--" + name + "="));
  return eq?.slice(name.length + 3);
};
const promptFile = value("prompt-file");
const entry = { cmd, args: args.filter((arg, i) => arg !== "--prompt-file" && args[i - 1] !== "--prompt-file") };
if (promptFile) entry.prompt = fs.readFileSync(promptFile, "utf8");
fs.appendFileSync(${JSON.stringify(log)}, JSON.stringify(entry) + "\\n");
const thread = value("thread");
let out;
if (cmd === "new") out = { thread: "cf-decider-" + (++state.next) };
else if (cmd === "status") out = { state: Object.hasOwn(state.replies, thread) ? "idle" : "running" };
else if (cmd === "read") out = { text: state.replies[thread] ?? "" };
else if (cmd === "limits") out = [];
else if (cmd === "model") out = { instanceId: "claudeAgent" };
else if (cmd === "settle" || cmd === "stop") out = { ok: true };
else if (cmd === "send") {
  const key = thread + " " + value("delivery");
  if (value("delivery") && state.delivered.includes(key)) entry.duplicate = true;
  else if (value("delivery")) state.delivered.push(key);
  out = { ok: true };
} else process.exit(2);
fs.writeFileSync(file, JSON.stringify(state));
console.log(JSON.stringify(out));
`, { mode: 0o700 });
  writeFileSync(join(dir, "lib/adapters.mjs"), `
export function t3Cli() {
  const legacy = () => { throw new Error("no legacy thread in these tests"); };
  return { start: legacy, status: legacy, read: legacy, send: legacy, settle: legacy, stop: legacy, limits: async () => [] };
}
export const ghCli = () => ({});
export const envCheck = () => ({});
`);
  execFileSync(process.execPath, [here("patch-dispatcher.mjs"), "apply", dir]);
  const { dispatcher } = await import(pathToFileURL(join(dir, "dispatcher.mjs")));

  const support = join(dir, "support");
  mkdirSync(support, { recursive: true });
  if (rules) writeFileSync(join(support, "project-rules.json"), rules);
  const comments = [];
  // The fixture engine's say() passes the text alone, the decision comment passes the card id first.
  const cards = { ready: [], building: [], done: [], comment: async (...args) => { comments.push(args.at(-1)); } };
  const state = { cards: {} };
  const cfg = { repo: { builder: claude, verifier: codex, decider: claude }, maxDecisions: 2, supportDir: support, t3ctl: "/nonexistent" };
  const f = { dir, support, comments, state, cfg, time: T0 };
  f.engine = dispatcher({ cards, state, cfg, now: () => f.time, save: () => {} });
  f.card = (shortLink) => {
    const card = { id: `id-${shortLink}`, shortLink, idBoard: BOARD };
    cards.building.push(card);
    state.cards[card.id] = { shortLink, repo, business: "Garden Office", builder: "cf-builder", phase: "building",
      clone: { path: dir } };
    return { card, s: state.cards[card.id] };
  };
  f.calls = () => {
    try { return readFileSync(log, "utf8").trim().split("\n").filter(Boolean).map((line) => JSON.parse(line)); }
    catch (error) { if (error.code === "ENOENT") return []; throw error; }
  };
  f.reply = (thread, text) => {
    const saved = JSON.parse(readFileSync(agentState, "utf8"));
    saved.replies[thread] = text;
    writeFileSync(agentState, JSON.stringify(saved));
  };
  f.runsText = () => {
    try { return readFileSync(join(support, "operator/runs.jsonl"), "utf8"); }
    catch (error) { if (error.code === "ENOENT") return ""; throw error; }
  };
  f.asks = () => comments.filter((text) => text.startsWith("Sergio ask:"));
  return f;
}

// The Operator's closed output, as in kits/native-agents/README.md.
const operatorDecision = `I read Sources/Net/Retry.swift and its tests.

DECISION: Use the existing retry helper.
EVIDENCE:
- Sources/Net/Retry.swift:12 retry(times:delay:) is used by three callers.
- Tests/NetTests/RetryTests.swift covers it.
`;
const operatorEscalation = `I checked the exporter.

ESCALATE: Charge the new export by page or by file?
CATEGORY: product
EVIDENCE:
- Sources/Export/Exporter.swift:40 writes one file per order.
RECOMMENDATION: Charge by file; pages vary too much between customers.
OPTIONS:
- Charge by file
- Charge by page
SPLIT: Ship export without billing first, then a card for billing.
`;
// The rules file the app writes with the Operator on (OperatorEndToEndTests checks the app writes this).
const rulesOn = () => readFileSync(join(operatorFixtures, "project-rules-on.json"), "utf8");
const technical = "Builder asks: use the existing retry helper or add a new one?";

test("S4 decider ends with DECISION or ESCALATE", async (t) => {
  const replies = [
    ["DECISION", "I ran gh pr diff and read the repo.\n\nDECISION: Plant thyme in the north bed."],
    ["ESCALATE", "Basil needs a new seed vendor, which costs money.\nESCALATE: a paid vendor; I recommend thyme."],
    ["neither word", "I could not run gh pr diff."],
  ];
  // Each case is its own subtest, so its fixture and HOME are cleaned up before the next one starts.
  for (const [name, reply] of replies) await t.test(name, async (t) => {
    const f = await operatorSetup(t);
    const { card, s } = f.card("CF-9100");
    await f.engine.decide(card, s, "Builder asks: thyme or basil?", { to: "building" });
    assert.equal(s.phase, "deciding", name);
    const [start] = f.calls().filter(({ cmd }) => cmd === "new");
    assert.ok(start.args.includes("--access=full"), `${name}: the decider starts with full access`);
    assert.ok(start.args.includes("--role=decider") && start.args.includes("--card=CF-9100"), name);
    assert.equal(start.args[start.args.indexOf("--cwd") + 1], f.dir, `${name}: in the card's task clone`);
    assert.ok(!start.prompt.includes("You are the Operator."), `${name}: the decider's own prompt without the rule`);
    assert.ok(start.prompt.includes("Builder asks: thyme or basil?"), `${name}: the decider is given the builder's question before it answers`);
    assert.ok(f.comments.includes("Decider started on: Builder asks: thyme or basil? (T3 thread cf-decider-1)."), name);

    await f.engine.step(card, s, {});
    assert.equal(s.phase, "deciding", `${name}: a running decider is left alone`);
    f.reply("cf-decider-1", reply);
    await f.engine.step(card, s, {});
    const sends = f.calls().filter(({ cmd }) => cmd === "send");
    assert.ok(f.calls().some(({ cmd, args }) => cmd === "settle" && args.includes("cf-decider-1")), `${name}: settled`);
    if (name === "DECISION") {
      assert.equal(s.phase, "building");
      assert.equal(s.ask, undefined);
      assert.deepEqual(sends.map(({ args, prompt }) => [args.slice(0, 2), prompt]), [[["--thread", "cf-builder"],
        "Answer from the decider (acting under the authority Sergio gave root): Plant thyme in the north bed."]]);
      assert.ok(f.comments.some((text) => text.startsWith("Decider | Builder asks: thyme or basil?\nDecision: Plant thyme in the north bed.")));
      assert.deepEqual(f.asks(), []);
    } else {
      const why = name === "ESCALATE" ? "a paid vendor; I recommend thyme." : reply;
      assert.equal(s.phase, "asking", name);
      assert.equal(s.ask, `Builder asks: thyme or basil?\nDecider escalated: ${why}`, name);
      assert.deepEqual(s.resume, { to: "building" }, name);
      assert.deepEqual(f.asks(), [`Sergio ask: ${s.ask}\nReply with a comment on this card; I pass it on and resume.`], name);
      assert.deepEqual(sends, [], `${name}: the builder waits for the owner`);
    }
    assert.equal(f.runsText(), "", `${name}: no Operator run without the rule`);
  });
});

test("S1 technical question answered without notification", async (t) => {
  const f = await operatorSetup(t, { rules: rulesOn() });
  const { card, s } = f.card("CF-9101");
  await f.engine.decide(card, s, technical, { to: "building" });
  assert.equal(s.phase, "deciding");
  assert.deepEqual(s.operator, { until: "2026-12-28T11:00:00.000Z", startedAt: "2026-12-28T10:00:00.000Z" });
  const [start] = f.calls().filter(({ cmd }) => cmd === "new");
  assert.ok(start.args.includes("--access=full") && start.args.includes("--role=decider"));
  assert.ok(start.prompt.startsWith("Card: CF-9101\nRepo: example/garden\nPR: none yet\n\nYou are the Operator."));
  assert.ok(start.prompt.includes(technical));

  f.time = T0 + 4 * MINUTE;
  f.reply("cf-decider-1", operatorDecision);
  await f.engine.step(card, s, {});
  assert.equal(s.phase, "building", "the builder goes on");
  assert.equal(s.ask, undefined);
  assert.deepEqual(f.asks(), [], "no decision request, so the app has nothing to notify");
  assert.ok(f.comments.includes(`Operator answer: Use the existing retry helper.
Evidence:
- Sources/Net/Retry.swift:12 retry(times:delay:) is used by three callers.
- Tests/NetTests/RetryTests.swift covers it.`));
  const sends = f.calls().filter(({ cmd }) => cmd === "send");
  assert.deepEqual(sends.map(({ args, prompt }) => [args, prompt]), [[
    ["--thread", "cf-builder", `--delivery=op-CF-9101-${T0}`], "Answer from the Operator: Use the existing retry helper.",
  ]]);
  const runs = f.runsText().trim().split("\n").map((line) => JSON.parse(line));
  assert.deepEqual(runs.map(({ outcome, card: c, board }) => [outcome, c, board]), [["answered", "CF-9101", BOARD]]);

  // A tick after the answer changes nothing: one comment, one send, one line.
  await f.engine.step(card, s, {});
  assert.equal(f.calls().filter(({ cmd }) => cmd === "send").length, 1);
  assert.equal(f.runsText().trim().split("\n").length, 1);

  matchesFixture("dispatcher-s1-runs.jsonl", f.runsText());
  // The real engine signs each comment it posts; the fixture engine leaves that to the card store.
  matchesFixture("dispatcher-s1-comments.json", JSON.stringify(f.comments.map((text) => `Dispatcher | ${text}`), null, 2) + "\n");
});

test("S1 with the rule off, a technical question takes today's decider path", async (t) => {
  for (const rules of [undefined, JSON.stringify({ "Garden Office": { ...JSON.parse(rulesOn())["Garden Office"], operator: false } })]) {
    const name = rules ? "rule off" : "no rules file";
    await t.test(name, async (t) => {
      const f = await operatorSetup(t, { rules });
      const { card, s } = f.card("CF-9101");
      await f.engine.decide(card, s, technical, { to: "building" });
      assert.equal(s.operator, undefined, name);
      const [start] = f.calls().filter(({ cmd }) => cmd === "new");
      assert.ok(!start.prompt.includes("You are the Operator."), name);
      assert.ok(start.prompt.includes(technical), `${name}: the decider is given the question`);
      assert.ok(f.comments.includes(`Decider started on: ${technical} (T3 thread cf-decider-1).`), name);
      // Past what would be the Operator's window: nothing times out without the rule.
      f.time = T0 + 90 * MINUTE;
      await f.engine.step(card, s, {});
      assert.equal(s.phase, "deciding", name);
      // The Operator's own form is no verdict for the decider: its last line is evidence, so it escalates as today.
      f.reply("cf-decider-1", operatorDecision);
      await f.engine.step(card, s, {});
      assert.equal(s.phase, "asking", name);
      assert.equal(s.ask, `${technical}\nDecider escalated: ${operatorDecision.trim()}`, name);
      assert.ok(!f.comments.some((text) => text.startsWith("Operator answer:")), name);
      assert.deepEqual(f.calls().filter(({ cmd }) => cmd === "send"), [], name);
      assert.equal(f.runsText(), "", `${name}: no run line`);
    });
  }
});

test("S3 an Operator escalation with SPLIT is recorded as the ask the app reads", async (t) => {
  const f = await operatorSetup(t, { rules: rulesOn() });
  const { card, s } = f.card("CF-9102");
  f.time = T0 + 60 * MINUTE;
  await f.engine.decide(card, s, "Builder asks: should the export include billing?", { to: "building" });
  const [start] = f.calls().filter(({ cmd }) => cmd === "new");
  assert.ok(start.prompt.includes("Builder asks: should the export include billing?"), "the Operator is given the question");
  f.time = T0 + 66 * MINUTE;
  f.reply("cf-decider-1", operatorEscalation);
  await f.engine.step(card, s, {});
  assert.equal(s.phase, "asking");
  assert.deepEqual(s.resume, { to: "building" });
  assert.match(s.ask, /^Operator escalated: Charge the new export by page or by file\?\n/);
  assert.match(s.ask, /\nSplit: Ship export without billing first, then a card for billing\.$/);
  assert.deepEqual(f.asks(), [`Sergio ask: ${s.ask}\nReply with a comment on this card; I pass it on and resume.`]);
  assert.deepEqual(f.calls().filter(({ cmd }) => cmd === "send"), [], "the builder waits for the owner");
  const [run] = f.runsText().trim().split("\n").map((line) => JSON.parse(line));
  assert.deepEqual([run.outcome, run.category, run.options, run.split],
    ["escalated", "product", ["Charge by file", "Charge by page"], "Ship export without billing first, then a card for billing."]);

  matchesFixture("dispatcher-s3-ask.txt", s.ask + "\n");
  matchesFixture("dispatcher-s3-runs.jsonl", f.runsText());
});
