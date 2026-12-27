import assert from "node:assert/strict";
import { existsSync, mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import test from "node:test";
import { patchEngine } from "./patch-engine.mjs";
import { dispatcher, installDispatcher, kit, task } from "./fixtures/dispatcher-e2e.mjs";

const hour = 60 * 60_000;

async function setup(t, sweep = `echo '{"note":null,"results":[]}'`) {
  const installed = await installDispatcher(t);
  const cli = join(installed.root, "Library/Application Support/Cherry Flow/bin/cherry-flow");
  const calls = join(installed.root, "sweeps");
  mkdirSync(dirname(cli), { recursive: true });
  writeFileSync(cli, `#!/bin/sh
if [ "$2" = sweep ]; then echo "$@" >> "${calls}"; ${sweep}; exit; fi
echo '{"status":"created","path":"/clones/new"}'
`, { mode: 0o700 });
  let time = Date.UTC(2026, 0, 5);
  const run = dispatcher(t, installed, { now: () => time });
  return { ...run, pass: (ms) => { time += ms; }, time: () => time,
    sweeps: () => (existsSync(calls) ? readFileSync(calls, "utf8").trim().split("\n") : []) };
}

test("the sweep keeps every card still in progress and leaves finished ones out", async (t) => {
  const run = await setup(t);
  const add = (shortLink, phase, more = {}) => { run.state.cards["id-" + shortLink] = { shortLink, phase, phaseAt: run.time(), ...more }; };
  add("A1", "building", { clone: { path: "/clones/a1" } });
  add("A2", "asking");
  add("A3", "waiting");
  add("D1", "done");
  add("D2", "stopped");
  // Moved to Done by hand: its agent may still be working.
  add("D3", "stopped", { clone: { path: "/clones/d3" } });
  add("D4", "stopped", { clone: { path: "/clones/d4" }, phaseAt: run.time() - 25 * hour });
  await run.tick(task("T1"));
  assert.deepEqual(run.sweeps(), ["clone sweep --keep A1 --keep A2 --keep A3 --keep D3"]);
});

test("the sweep runs once an hour, also after a failure, and a failure stops no card", async (t) => {
  const run = await setup(t, "exit 1");
  await run.tick(task("T1"));
  assert.equal(run.starts.length, 1);
  assert.ok(run.events.some((entry) => /clone sweep failed/.test(entry.note)));
  await run.tick(task("T2"));
  assert.equal(run.sweeps().length, 1);
  run.pass(hour);
  await run.tick(task("T3"));
  assert.equal(run.sweeps().length, 2);
});

test("a swept folder is forgotten, so a card that comes back gets a new clone", async (t) => {
  const run = await setup(t, `echo '{"note":"kept","results":[{"status":"removed","path":"/clones/d4"},{"status":"unsent","path":"/clones/d5"}]}'; exit 1`);
  run.state.cards.d4 = { shortLink: "D4", phase: "stopped", phaseAt: 0, clone: { path: "/clones/d4" } };
  run.state.cards.d5 = { shortLink: "D5", phase: "stopped", phaseAt: 0, clone: { path: "/clones/d5" } };
  await run.tick(task("T1"));
  assert.equal(run.state.cards.d4.clone, undefined);
  assert.ok(run.state.cards.d5.clone);
  assert.ok(run.events.some((entry) => entry.note === "clone sweep: 1 removed, 1 kept, 0 failed"));
  assert.ok(!run.comments.some((note) => note.includes("kept")), "the card already got its note when its round ended");
});

test("an engine with the third revision is upgraded once", () => {
  const current = patchEngine(readFileSync(join(kit, "fixtures", "engine.mjs"), "utf8"));
  const earlier = current.replace("kit revision 4", "kit revision 3")
    .replace(/  \/\/ Removes the task clones[\s\S]*?\n  }\n\n(?=  async function createTaskClone)/, "")
    .replace("    await sweepTaskClones();\n", "");
  assert.ok(!earlier.includes("sweepTaskClones"));
  assert.equal(patchEngine(earlier), current);
  assert.equal(patchEngine(current), current);
});

test("the real tick gets one sweep, also after the merge-wake kit added lines to it", () => {
  const fixture = patchEngine(readFileSync(join(kit, "fixtures", "engine.mjs"), "utf8"));
  const top = "    recordedMerges = new Set();\n    const removedRepos = removedReposForTick();\n";
  const real = (call) => fixture.replace("// Reduced from the dispatcher engine.", "//")
    .replace(/  async function tick\(card\) \{\n    await sweepTaskClones\(\);\n/, "  async function tick() {\n" + top + call);
  const patched = patchEngine(real(""));
  assert.equal(patched, real("    await sweepTaskClones();\n"));
  assert.equal(patchEngine(patched), patched);
});
