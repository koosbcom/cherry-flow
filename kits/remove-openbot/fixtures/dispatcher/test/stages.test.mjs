// Invented stand-in for the dispatcher's test/stages.test.mjs: the graphify tests (R185/R186) with the live regex line.
import test from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { makeEngine } from "../lib/engine.mjs";

const baseCfg = JSON.parse(readFileSync(new URL("../config.json", import.meta.url), "utf8"));
const prompts = Object.fromEntries(["builder", "verifier", "verifierRecheck"].map((k) => [k, readFileSync(new URL(`../prompts/${k}.md`, import.meta.url), "utf8")]));
prompts.nudgeGraphify = "Run `{{script}} {{worktree}}` to build the code graph, then report the PR again.";
const PR = "https://github.com/acme/widgets/pull/7";

function world({ cfgOverride = {} } = {}) {
  let clock = Date.parse("2026-12-02T12:00:00Z");
  const now = () => clock;
  const cfg = structuredClone({ ...baseCfg, ...cfgOverride });
  const card = { id: "c1", shortLink: "c1", shortUrl: "https://trello.com/c/c1", name: "[Acme] Widgets — X", desc: "Type: build\nRepo: acme/widgets · Path: src\n## Goal\nx" };
  let where = cfg.lists.ready;
  const names = Object.values(cfg.lists);
  const trello = {
    lists: async () => names.map((n, i) => ({ id: "L" + i, name: n, cards: where === n ? [card] : [] })),
    move: async (id, idList) => { where = names[Number(idList.slice(1))]; },
  };
  const threads = {}; const starts = []; const sent = []; let n = 0;
  const t3 = {
    start: async (args) => { const id = "T" + ++n; starts.push({ id, ...args }); threads[id] = { state: "running", lastReplyAt: null, reply: "" }; return id; },
    send: async (id, p) => { sent.push({ id, p }); threads[id].state = "running"; },
    status: async (id) => ({ ...threads[id] }),
    read: async (id) => threads[id].reply,
  };
  const reply = (id, text) => { clock += 60e3; Object.assign(threads[id], { state: "idle", lastReplyAt: new Date(clock).toISOString(), reply: text }); };
  const gh = { pr: async () => ({ state: "OPEN", headRefOid: "aaaaaaa111" }), checks: async () => [{ name: "ci", bucket: "pass" }] };
  const state = { cards: {} }; const logs = []; const files = new Set();
  const eng = makeEngine({ trello, t3, gh, cfg, state, prompts, log: (o) => logs.push(o), now, exists: (p) => files.has(p) });
  return { eng, starts, sent, reply, state, logs, files };
}
const builderPrompt = (w, id) => w.starts.find((t) => t.title === `DSP ${id} build`).prompt;

test("R185/R186 graphify: the builder is told to build the graph; a PR with no graph gets one nudge, then goes on", async () => {
  const graphify = { version: "0.9.129", script: "~/OpenBot/scripts/graphify-card.sh" };
  const w = world({ cfgOverride: { graphify } });
  await w.eng.tick();
  const p = builderPrompt(w, "c1");
  assert.match(p, /~\/OpenBot\/scripts\/graphify-card\.sh /);
  assert.match(p, /never run `graphify claude install`/);
  w.reply("T1", `RESULT: PR ${PR}`); await w.eng.tick();
  assert.equal(w.state.cards.c1.phase, "building");
  assert.match(w.sent.at(-1).p, /graphify-card\.sh/);
  w.reply("T1", `RESULT: PR ${PR}`); await w.eng.tick();
  assert.equal(w.state.cards.c1.phase, "ci");
  assert.ok(w.logs.some((l) => l.graphify === "missing" && l.card === "c1"));
});

test("R185 a graph built in the worktree lets the PR through at once and is logged", async () => {
  const graphify = { version: "0.9.129", script: "~/OpenBot/scripts/graphify-card.sh" };
  const w = world({ cfgOverride: { graphify } });
  await w.eng.tick();
  w.files.add(`${w.state.cards.c1.worktree}/graphify-out/.cherry-graphify.json`);
  w.reply("T1", `RESULT: PR ${PR}`); await w.eng.tick();
  assert.equal(w.state.cards.c1.phase, "ci");
  assert.ok(w.logs.some((l) => l.graphify === "ok" && l.card === "c1"));
});

test("the verifier prompt carries the graphify line and the slot-run line", async () => {
  const w = world();
  await w.eng.tick();
  w.files.add(`${w.state.cards.c1.worktree}/graphify-out/.cherry-graphify.json`);
  w.reply("T1", `RESULT: PR ${PR}`); await w.eng.tick(); await w.eng.tick();
  const v = w.starts.find((t) => t.title === "DSP c1 verify").prompt;
  assert.match(v, /graphify-card\.sh'? \/work\/widgets-verify-c1`/);
  assert.match(v, /slot-run\.sh/);
});
