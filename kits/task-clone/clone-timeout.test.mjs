import assert from "node:assert/strict";
import { mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import test from "node:test";
import { patchEngine } from "./patch-engine.mjs";
import { dispatcher, installDispatcher, kit, task } from "./fixtures/dispatcher-e2e.mjs";

const removed = '{"note":null,"results":[{"status":"removed","path":"/clones/example"}]}';

function writeCLI(cli, remove) {
  writeFileSync(cli, `#!/bin/sh
if [ "$2" = remove ]; then ${remove}; exit 0; fi
echo '{"status":"created","path":"/clones/example"}'
`, { mode: 0o700 });
}

test("a clone removal that hangs is stopped, and the next tick finishes the card's round", { timeout: 15_000 }, async (t) => {
  const installed = await installDispatcher(t);
  const cli = join(installed.root, "Library/Application Support/Cherry Flow/bin/cherry-flow");
  mkdirSync(dirname(cli), { recursive: true });
  // The background sleep keeps the output pipe open, as a stuck git does.
  writeCLI(cli, "sleep 8 & sleep 8");
  const run = dispatcher(t, installed, { cloneRemoveTimeoutMs: 300 });
  const card = task("T1");
  await run.tick(card);
  run.setReply("RESULT: PR https://github.com/owner/x/pull/1");

  const began = Date.now();
  await assert.rejects(run.tick(card), /timed out/);
  assert.ok(Date.now() - began < 5_000);
  assert.ok(run.state.cards[card.id].clone, "the clone is kept for the next try");

  writeCLI(cli, `echo '${removed}'`);
  await run.tick(card);
  assert.equal(run.state.cards[card.id].clone, undefined);
});

test("an engine installed before the limit is upgraded once", () => {
  const current = patchEngine(readFileSync(join(kit, "fixtures", "engine.mjs"), "utf8"));
  const command = /  async function cloneCommand\(args\) \{[\s\S]*?\n  \}\n/;
  const earlier = current.replace(command, () => `  async function cloneCommand(args) {
    let stdout;
    try { ({ stdout } = await execClone(cloneCLI, ["clone", ...args])); }
    catch (error) {
      // The CLI returns JSON on stdout even when a clone operation fails.
      if (!error.stdout) throw error;
      stdout = error.stdout;
    }
    return JSON.parse(stdout);
  }
`);
  assert.notEqual(earlier, current);
  assert.equal(patchEngine(earlier), current);
  assert.equal(patchEngine(current), current);
});
