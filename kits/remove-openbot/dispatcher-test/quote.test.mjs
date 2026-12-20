// B2 and B3 (spec R5.b): the graphify script reaches the builder and verifier prompts as one shell word, expanded and single-quoted.
// apply copies this file into the dispatcher's test/ folder, so it drives the dispatcher's own makeEngine with an invented repo.
import test from "node:test";
import assert from "node:assert/strict";
import { readdirSync, readFileSync } from "node:fs";
import { makeEngine } from "../lib/engine.mjs";

const live = JSON.parse(readFileSync(new URL("../config.json", import.meta.url), "utf8"));
const PROMPTS = new URL("../prompts/", import.meta.url);
const prompts = Object.fromEntries(readdirSync(PROMPTS).filter((f) => f.endsWith(".md")).map((f) => [f.slice(0, -3), readFileSync(new URL(f, PROMPTS), "utf8")]));
const REPO = "acme/widgets";
const LOCAL = "/work/widgets";
const PR = `https://github.com/${REPO}/pull/7`;


// A small fake board, T3 and GitHub: one Ready card goes to a builder, reports a PR with a graph, passes CI and gets a verifier.
function world(script) {
  let clock = Date.parse("2026-12-02T12:00:00Z");
  const now = () => clock;
  const cfg = structuredClone({ ...live, dryRun: false, graphify: { version: "0.9.129", script } });
  delete cfg.overrides; delete cfg.vaults;
  cfg.repos = { [REPO]: { t3Project: "widgets", baseBranch: "main", level: "A", autoMerge: false, localPath: LOCAL, graphify: true,
    builder: { provider: "claudeAgent", model: "model-x" }, verifier: { provider: "codex", model: "model-y" } } };
  cfg.wip = { acme: 1 };
  const names = Object.values(cfg.lists);
  const card = { id: "c1", shortLink: "c1", shortUrl: "https://trello.com/c/c1", name: "[Acme] Quote the graph script", desc: `Type: build\nRepo: ${REPO} · Path: src\n## Goal\nx`, pos: 0 };
  let where = cfg.lists.ready;
  const trello = {
    lists: async () => names.map((n, i) => ({ id: "L" + i, name: n, cards: where === n ? [card] : [] })),
    move: async (id, idList) => { where = names[Number(idList.slice(1))]; },
    comment: async () => {}, comments: async () => [], label: async () => {}, setDesc: async () => {},
    card: async () => ({ list: { name: "unknown" } }), createCard: async () => ({}),
  };
  const threads = {}; const starts = []; let n = 0;
  const t3 = {
    start: async (args) => { const id = "T" + ++n; starts.push({ id, ...args }); threads[id] = { title: args.title, state: "running", queued: 0, lastReplyAt: null, reply: "" }; return id; },
    send: async (id) => { threads[id].state = "running"; },
    status: async (id) => ({ ...threads[id] }),
    read: async (id) => threads[id].reply,
    pending: async () => [], answer: async () => {}, settle: async () => {},
  };
  const reply = (id, text) => { clock += 60e3; Object.assign(threads[id], { state: "idle", lastReplyAt: new Date(clock).toISOString(), reply: text }); };
  const pr = { state: "OPEN", baseRefName: "main", headRefOid: "aaaaaaa111", additions: 10, deletions: 2, files: [{ path: "src/x.ts" }] };
  const checks = [{ name: "ci", bucket: "pass" }];
  const gh = { pr: async () => ({ ...pr }), checks: async () => checks, allChecks: async () => checks, merge: async () => {},
    reviews: async () => ({ state: "OPEN", headRefOid: "bbbbbbb222", reviews: [] }), rerunFailed: async () => 0 };
  const state = { cards: {} };
  const files = new Set();
  const eng = makeEngine({ trello, t3, gh, cfg, state, prompts, log: () => {}, now, exists: (p) => files.has(p) });
  return { eng, starts, reply, state, files };
}

// The builder's and the verifier's first prompts, built with HOME set to `home`.
async function promptsFor(script, home = "/Users/x") {
  const old = process.env.HOME;
  process.env.HOME = home;
  try {
    const w = world(script);
    await w.eng.tick();
    const build = w.starts.find((t) => t.title === "DSP c1 build");
    assert.ok(build, "the builder thread started");
    w.files.add(`${w.state.cards.c1.worktree}/graphify-out/.cherry-graphify.json`);
    w.reply(build.id, `RESULT: PR ${PR}`);
    await w.eng.tick(); await w.eng.tick();
    const verify = w.starts.find((t) => t.title === "DSP c1 verify");
    assert.ok(verify, "the verifier thread started");
    return { builder: build.prompt, verifier: verify.prompt, worktree: w.state.cards.c1.worktree };
  } finally {
    if (old === undefined) delete process.env.HOME; else process.env.HOME = old;
  }
}

test("B2 a spaced graphify script reaches the prompt as one quoted, expanded path", async () => {
  const p = await promptsFor("~/Library/Application Support/Cherry Flow/dispatcher/bin/graphify-card.sh");
  const cmd = "'/Users/x/Library/Application Support/Cherry Flow/dispatcher/bin/graphify-card.sh' ";
  assert.equal(p.worktree, `${LOCAL}-dsp-c1`);
  assert.ok(p.builder.includes(cmd + p.worktree), `builder prompt lacks ${cmd}${p.worktree}`);
  assert.ok(p.verifier.includes(`${cmd}${LOCAL}-verify-c1`), `verifier prompt lacks ${cmd}${LOCAL}-verify-c1`);
  assert.ok(!p.builder.includes("~/Library/Application Support"), "the builder prompt still holds the unexpanded path");
});

test("B3 a quote inside the path is escaped", async () => {
  const p = await promptsFor("~/it's/g.sh");
  const cmd = `'/Users/x/it'\\''s/g.sh' `;
  assert.ok(p.builder.includes(cmd + p.worktree), `builder prompt lacks ${cmd}${p.worktree}`);
  assert.ok(p.verifier.includes(`${cmd}${LOCAL}-verify-c1`), `verifier prompt lacks ${cmd}${LOCAL}-verify-c1`);
});
