import assert from "node:assert/strict";
import { copyFileSync, existsSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import test from "node:test";
import "./s3-correcao.mjs";
import { dispatcher, git, installCLI, installDispatcher, kit, repo, task } from "./fixtures/dispatcher-e2e.mjs";

test("S3 o kit instalado entrega o clone à tarefa e limpa depois do push", async (t) => {
  const installed = await installDispatcher(t);
  const { clones, remote } = installCLI(installed);
  const run = dispatcher(t, installed);
  const card = task("T1");
  await run.tick(card);
  assert.equal(run.starts.length, 1, run.comments.join("\n"));
  const path = run.state.cards[card.id].clone.path;
  assert.ok(path.startsWith(join(clones, "cf-task-T1-owner-x-")));
  assert.equal(run.starts[0].worktree, null);
  assert.ok(run.starts[0].prompt.includes('Run `cd "' + path + '"` first'));
  assert.equal(readFileSync(join(path, "README.md"), "utf8"), "Initial checkout\n");

  writeFileSync(join(path, "result.txt"), "Shipped from the task clone\n");
  git("-C", path, "add", "result.txt");
  git("-C", path, "-c", "user.name=Fixture", "-c", "user.email=fixture@localhost", "commit", "-m", "Complete task");
  git("-C", path, "push", "origin", "HEAD:main");
  assert.equal(git("-C", remote, "show", "main:result.txt"), "Shipped from the task clone\n");

  run.setReply("RESULT: PR https://github.com/owner/x/pull/1");
  await run.tick(card);
  assert.equal(run.state.cards[card.id].phase, "ci");
  assert.equal(existsSync(path), false);
});

test("S5 o kit pula os dois cards do repo removido antes de lançar a tarefa", async (t) => {
  const installed = await installDispatcher(t);
  const run = dispatcher(t, installed);
  // The Swift S5 test checks this fixture against the overrides saved after removing the repo.
  copyFileSync(join(kit, "fixtures", "removed-override.json"), run.overrides);
  await run.tick(task("T1"));
  await run.tick(task("T2"));
  await run.tick(task("T1"));
  assert.deepEqual(run.starts, []);
  assert.deepEqual(run.comments, []);
  assert.deepEqual(run.state.cards, {});
  // No CLI is installed here, so the hourly sweep logs its own failure.
  assert.deepEqual(run.events.filter((entry) => entry.card), [
    { card: "T1", repo, note: "skipped: repo removed" },
    { card: "T2", repo, note: "skipped: repo removed" },
  ]);
});
