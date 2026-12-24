import assert from "node:assert/strict";
import { cpSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { pathToFileURL } from "node:url";
import { after, test } from "node:test";
import { patchEngine } from "./patch-engine.mjs";

const dir = mkdtempSync(join(tmpdir(), "dispatcher-merge-wake-"));
after(() => rmSync(dir, { recursive: true, force: true }));
const installed = process.env.CF_TEST_DISPATCHER;
if (installed) {
  for (const name of ["core", "overrides", "providers", "recovery", "riskHook", "startRequests", "verdict-retry"]) {
    cpSync(join(installed, "lib", name + ".mjs"), join(dir, name + ".mjs"));
  }
}
const source = readFileSync(installed ? join(installed, "lib", "engine.mjs") : new URL("./fixtures/engine.mjs", import.meta.url), "utf8");
const engine = join(dir, "engine.mjs");
writeFileSync(engine, patchEngine(source));
const { makeEngine } = await import(pathToFileURL(engine));

const repo = "sample/widget";
const pr = "https://github.com/sample/widget/pull/81";
const head = "0".repeat(40);
const baseRefName = "feature/example";
const nowAtStart = Date.UTC(2026, 1, 2, 12);
const minute = 60_000;
const lists = { ready: "Ready", building: "Building", done: "Done", discarded: "Discarded" };

function waiting(pr, elapsed = 0) {
  return { phase: "waiting", wait: { pr, needs: "merged", checkedAt: nowAtStart - elapsed * minute, since: nowAtStart } };
}

function setup(initial, merged = [pr]) {
  let time = nowAtStart;
  const sent = [], reviews = [], comments = [], log = [], merges = [];
  const cards = Object.fromEntries(Object.entries(initial).map(([id, entry]) => [
    id, { ...entry, shortLink: id, builder: id, repo, business: "Example", phaseAt: time },
  ]));
  const locations = Object.fromEntries(Object.keys(cards).map(id => [id, cards[id].phase === "waiting" ? lists.ready : lists.building]));
  const ctx = {
    now: () => time,
    state: { cards },
    cfg: { lists, repos: {}, wip: {}, overrides: join(dir, "no-overrides.json"), cherryRisk: join(dir, "no-risk-cli") },
    prompts: { answer: "{{answer}}" },
    log: entry => log.push(entry),
    trello: {
      lists: async () => Object.values(lists).map(name => ({
        id: name, name, cards: Object.keys(cards).filter(id => locations[id] === name).map(id => ({
          id, shortLink: id, name: "[Example] Task", desc: "Repo: " + repo,
        })),
      })),
      comments: async () => [],
      move: async (id, name) => { locations[id] = name; },
      comment: async (id, text) => { comments.push({ id, text }); },
    },
    t3: {
      send: async (id, prompt) => { sent.push({ id, prompt }); },
      settle: async () => {},
      status: async (id) => id === "verifier"
        ? { state: "idle", lastReplyAt: new Date(time + 1).toISOString() }
        : { state: "running" },
      read: async () => "VERDICT: PASS",
    },
    gh: {
      pr: async (url) => ({ state: merged.includes(url) ? "MERGED" : "OPEN", baseRefName, headRefOid: head }),
      checks: async () => [],
      reviews: async (url) => { reviews.push(url); return { state: merged.includes(url) ? "MERGED" : "OPEN" }; },
      merge: async (url) => { merges.push(url); merged.push(url); },
    },
  };
  let dispatcher = makeEngine(ctx);
  return { cards, sent, reviews, comments, log, merges, locations, tick: () => dispatcher.tick(),
    advance: minutes => { time += minutes * minute; },
    restart: () => { ctx.state = JSON.parse(JSON.stringify(ctx.state)); dispatcher = makeEngine(ctx); },
  };
}

const sourceCard = { phase: "ci", pr };
const reviewedCard = { phase: "verifying", pr, base: baseRefName, verifiedHead: head, verifier: "verifier" };

test("AC1 a recorded merge wakes every matching waiter on the next tick", async () => {
  const h = setup({ early: waiting(pr), source: reviewedCard, late: waiting(pr.toUpperCase()) }, []);
  await h.tick();
  assert.deepEqual(h.merges, [pr]);
  assert.equal(h.cards.source.phase, "done");
  assert.deepEqual(h.sent, []);
  h.restart();
  await h.tick();
  assert.deepEqual(h.sent.map(({ id }) => id), ["early", "late"]);
  assert.deepEqual(h.locations, { early: lists.building, source: lists.done, late: lists.building });
  assert.deepEqual(h.reviews, []);
});

test("AC2 a PR with the same number in a different repo stays parked", async () => {
  const other = "https://github.com/sample/other/pull/81";
  const h = setup({ source: sourceCard, unrelated: waiting(other), matching: waiting(pr) });
  await h.tick();
  await h.tick();
  assert.equal(h.cards.unrelated.phase, "waiting");
  assert.equal(h.locations.unrelated, lists.ready);
  assert.deepEqual(h.sent.map(({ id }) => id), ["matching"]);
});

test("AC3 the 30-minute poll still detects external merges and tells later waiters", async () => {
  const h = setup({ older: waiting(pr), newer: waiting(pr, -10) });
  h.advance(29);
  await h.tick();
  assert.deepEqual(h.sent, []);
  assert.deepEqual(h.reviews, []);
  h.advance(1);
  await h.tick();
  assert.deepEqual(h.reviews, [pr]);
  assert.deepEqual(h.sent.map(({ id }) => id), ["older"]);
  await h.tick();
  assert.deepEqual(h.sent.map(({ id }) => id), ["older", "newer"]);
  assert.deepEqual(h.reviews, [pr]);
});

test("AC4 a recorded merge and a due poll resume the same builder once", async () => {
  const h = setup({ waiter: waiting(pr), source: sourceCard });
  await h.tick();
  h.advance(30);
  await h.tick();
  await h.tick();
  assert.deepEqual(h.sent.map(({ id }) => id), ["waiter"]);
  assert.deepEqual(h.reviews, []);
});

test("AC5 the waiting card's log names the merged PR that released it", async () => {
  const h = setup({ source: sourceCard, waiter: waiting(pr) });
  await h.tick();
  await h.tick();
  const entry = "Dependency met: " + pr + " merged; builder resumed.";
  assert.ok(h.comments.some(({ id, text }) => id === "waiter" && text.includes(entry)));
  assert.ok(h.log.some(({ act }) => act?.includes(entry)));
});
