import assert from "node:assert/strict";
import { existsSync, readFileSync, readdirSync, writeFileSync } from "node:fs";
import { basename, join } from "node:path";
import test from "node:test";
import { dispatcher, git, installCLI, installDispatcher, task } from "./fixtures/dispatcher-e2e.mjs";

test("S3 a correção usa outro clone e preserva o rascunho do primeiro", async (t) => {
  const installed = await installDispatcher(t);
  const { clones, remote } = installCLI(installed);
  const run = dispatcher(t, installed);
  const card = task("T1");
  await run.tick(card);
  const state = run.state.cards[card.id];
  const first = state.clone;
  assert.equal(first.status, "created");
  const draft = join(first.path, "rascunho.txt");
  writeFileSync(draft, "Trabalho não enviado\n");

  const pr = "RESULT: PR https://github.com/owner/x/pull/1";
  run.setReply(pr);
  await run.tick(card);
  assert.equal(state.phase, "ci");
  const warning = run.comments.find((note) => note.includes(first.path) && note.includes("rascunho.txt"));
  assert.ok(warning, run.comments.join("\n"));

  card.desc += "\n## Context\nowner/catalog";
  await run.tick(card);
  const correction = state.clone;
  console.log("Clone inicial: " + first.path);
  console.log("Clone da correção: " + correction.path);
  console.log("Resultado da criação: " + correction.status);
  console.log("Aviso no card: " + warning);
  assert.notEqual(correction.path, first.path);
  assert.equal(correction.status, "created");
  assert.ok(basename(correction.path).startsWith("cf-task-T1-"));
  assert.equal(run.sends[0].prompt.split("\n")[1], correction.path);
  assert.equal(existsSync(join(correction.path, "rascunho.txt")), false);
  assert.equal(git("-C", correction.path, "config", "--get", "remote.origin.url").trim(), "https://github.com/owner/x.git");
  assert.deepEqual(correction.read, {});
  assert.deepEqual(readdirSync(clones).sort(), [basename(first.path), basename(correction.path)].sort());
  assert.equal(readFileSync(draft, "utf8"), "Trabalho não enviado\n");

  writeFileSync(join(correction.path, "fix.txt"), "Correção enviada\n");
  git("-C", correction.path, "add", "fix.txt");
  git("-C", correction.path, "-c", "user.name=Fixture", "-c", "user.email=fixture@localhost", "commit", "-m", "Fix CI");
  git("-C", correction.path, "push", "origin", "HEAD:refs/heads/correction");
  assert.equal(git("-C", remote, "show", "correction:fix.txt"), "Correção enviada\n");
  await run.tick(card);
  assert.equal(state.phase, "ci");
  assert.equal(existsSync(correction.path), false);
  assert.equal(readFileSync(draft, "utf8"), "Trabalho não enviado\n");
});
