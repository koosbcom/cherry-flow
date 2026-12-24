import assert from "node:assert/strict";
import { mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import test from "node:test";
import { dispatcher, installDispatcher, task } from "./fixtures/dispatcher-e2e.mjs";

const issue = "Run gh auth setup-git so Git can use gh to authenticate pushes.";
const first = Date.parse("2026-06-01T12:00:00Z");

async function setup(t) {
  const installed = await installDispatcher(t);
  const cli = join(installed.root, "Library/Application Support/Cherry Flow/bin/cherry-flow");
  const response = join(installed.root, "clone-response.json");
  mkdirSync(dirname(cli), { recursive: true });
  writeFileSync(cli, '#!/bin/sh\ncat "' + response + '"\n', { mode: 0o700 });
  let at = first;
  let saved;
  const run = dispatcher(t, installed, { now: () => at, save: (state) => { saved = structuredClone(state); } });
  const card = task("T1");
  card.list = "Ready";
  const log = () => readFileSync(join(installed.root, "clone-failures.jsonl"), "utf8")
    .trim().split("\n").map(JSON.parse);
  return {
    ...run, card, log, failure: () => saved?.cloneFailures?.[card.id],
    tick: async ({ success = false, cause = issue } = {}) => {
      writeFileSync(response, JSON.stringify(success
        ? { status: "created", path: "/clones/example" }
        : { status: "failed", path: null, issues: [cause] }));
      await run.tick(card);
      at += 30_000;
    },
  };
}

test("AC1 saves the third consecutive clone failure for the board", async (t) => {
  const run = await setup(t);
  await run.tick();
  await run.tick({ cause: "Check repository access." });
  await run.tick();
  assert.equal(run.failure()?.count, 3);
  assert.equal(run.starts.length, 0);
});

test("AC2 saves the current cause and suggested command for the card", async (t) => {
  const run = await setup(t);
  await run.tick({ cause: "Check repository access." });
  await run.tick();
  await run.tick();
  assert.equal(run.failure()?.cause, issue);
});

test("AC3 retries after escalation and clears the saved failure on recovery", async (t) => {
  const run = await setup(t);
  await run.tick();
  await run.tick();
  await run.tick();
  const before = run.failure()?.count;
  await run.tick({ success: true });
  assert.equal(run.starts.length, 1);
  assert.equal(run.state.cards[run.card.id].phase, "building");
  assert.equal(run.card.list, "Building");
  assert.equal(run.failure(), undefined);
  assert.equal(before, 3);
});

test("AC4 aggregates identical failures with their count and last occurrence", async (t) => {
  const run = await setup(t);
  await run.tick();
  await run.tick({ cause: "Check repository access." });
  await run.tick();
  const entries = run.log();
  assert.equal(entries.length, 2);
  assert.equal(entries[0].count, 2);
  assert.equal(entries[0].lastAt, new Date(first + 60_000).toISOString());
  assert.equal(entries[1].count, 1);
  assert.equal(run.comments.filter((text) => text.includes(issue)).length, 1);
});

test("AC5 records a single failure while leaving the card eligible in Ready", async (t) => {
  const run = await setup(t);
  await run.tick();
  assert.equal(run.card.list, "Ready");
  assert.deepEqual(run.state.cards, {});
  assert.equal(run.failure()?.count, 1);
});
