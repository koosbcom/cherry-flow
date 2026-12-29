import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { mkdtempSync, readdirSync, readFileSync, rmSync, statSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import { fileURLToPath } from "node:url";

import { originals } from "./fixtures/original-prompts.mjs";

const samples = {
  card_id: "CF-100",
  card_title: "Add a greeting",
  card_url: "cherryflow://card/CF-100",
  card_desc: "Repo: example/greetings",
  repo: "example/greetings",
  base: "feature/greetings",
  clone_path: "/tmp/Example Workspace/greetings",
  read_paths: ["/tmp/Example Workspace/reference"],
  step8: "Read the project notes.",
  pr_url: "https://github.com/example/greetings/pull/1",
  head: "bbbbbbb",
  decisions: "none",
  repo_rules: "none",
  prev_head: "aaaaaaa",
  sergio: "none",
  ledger: "F1: OPEN",
  replies: "Fixed F1",
  scope: "Review the changes since the last head.",
  stage: "local",
  feature: "Greetings",
  approved_pins: "none",
};

const fill = (template, vars) => template.replace(/\{\{(\w+)\}\}/g, (_, key) =>
  Object.hasOwn(vars, key) ? vars[key] : "{{" + key + "}}");

const prompt = (name) => readFileSync(new URL("prompts/" + name, import.meta.url), "utf8");
const installer = fileURLToPath(new URL("install-prompts.mjs", import.meta.url));
const install = (mode, folder) => spawnSync(process.execPath, [installer, mode, folder], { encoding: "utf8" });
const backup = (name) => name + ".before-task-clone";
// The review prompts as the kit installed them before environment failures stopped counting as findings.
const earlierReview = Object.fromEntries(["builder.md", "verifier.md", "verifierRecheck.md"].map((name) =>
  [name, readFileSync(new URL("fixtures/prompts-revision-1/" + name, import.meta.url), "utf8")]));
// All four as the kit installed them before copies had a folder inside the task clone.
const beforeScratch = Object.fromEntries(["builder.md", "verifier.md", "verifierRecheck.md", "stage.md"].map((name) =>
  [name, readFileSync(new URL("fixtures/prompts-revision-2/" + name, import.meta.url), "utf8")]));
// stage.md as the kit installed it before CF-566.
const earlierStage = readFileSync(new URL("fixtures/stage-kit-revision-3.md", import.meta.url), "utf8");

function fixture(t) {
  const folder = mkdtempSync(join(tmpdir(), "task-clone prompts "));
  t.after(() => rmSync(folder, { recursive: true, force: true }));
  for (const [name, source] of Object.entries(originals)) writeFileSync(join(folder, name), source);
  return folder;
}

function snapshot(folder) {
  return Object.fromEntries(readdirSync(folder).sort().map((name) => {
    const path = join(folder, name);
    const { ino, mtimeMs } = statSync(path);
    return [name, { text: readFileSync(path, "utf8"), ino, mtimeMs }];
  }));
}

for (const name of Object.keys(originals)) {
  test(name + " uses and renders the task clone", () => {
    const source = prompt(name);
    assert.match(source, /\{\{clone_path\}\}/);
    assert.match(source, /\{\{read_paths\}\}/);
    assert.doesNotMatch(source, /worktree\s+add|\{\{local_path\}\}/);
    const existing = fill(prompt("existingPr.md"), samples);
    const rendered = fill(source, { ...samples, existing_pr: existing });
    assert.ok(rendered.includes(samples.clone_path));
    assert.ok(rendered.includes(samples.read_paths[0]));
    assert.doesNotMatch(rendered, /\{\{/);
  });
}

test("the builder can continue a PR when D6 fills the nested template without clone variables", () => {
  const d6Fill = (template, vars) => template.replace(/\{\{(\w+)\}\}/g, (_, key) => vars[key] ?? "");
  const existing = d6Fill(prompt("existingPr.md"), { pr_url: samples.pr_url, card_id: samples.card_id });
  const rendered = d6Fill(prompt("builder.md"), { ...samples, existing_pr: existing });
  assert.ok(rendered.indexOf(samples.clone_path) < rendered.indexOf(samples.pr_url));
  assert.match(existing, /from the task clone/);
  assert.doesNotMatch(existing, /cd\s+`{2}|\{\{/);
});

test("stage steps work after the task clone is deleted", () => {
  const rendered = fill(prompt("stage.md"), samples);
  const steps = rendered.slice(rendered.indexOf("Steps:"), rendered.indexOf("\n   Pinned:"));
  assert.match(steps, /task clone is deleted as soon as this stage ends/);
  assert.match(steps, /no Steps: command may use the task clone path/);
  assert.ok(steps.includes("(" + samples.clone_path + ")"));
  assert.match(steps, /first command downloads the repo into a new folder outside the task clone/);
  assert.match(steps, /checks out the commit from Pinned:/);
  assert.match(steps, /other commands use that folder/);
  assert.ok(steps.includes("/tmp/" + samples.card_id + "-"));
});

test("check is read-only and apply backs up originals once", (t) => {
  const folder = fixture(t);
  const before = snapshot(folder);
  const check = install("check", folder);
  assert.equal(check.status, 0, check.stderr);
  assert.deepEqual(snapshot(folder), before);

  const applied = install("apply", folder);
  assert.equal(applied.status, 0, applied.stderr);
  const after = snapshot(folder);
  assert.equal(Object.keys(after).length, 2 * Object.keys(originals).length);
  for (const [name, source] of Object.entries(originals)) {
    assert.equal(after[name].text, prompt(name));
    assert.equal(after[backup(name)].text, source);
  }

  const repeatedCheck = install("check", folder);
  assert.equal(repeatedCheck.status, 0, repeatedCheck.stderr);
  const repeatedApply = install("apply", folder);
  assert.equal(repeatedApply.status, 0, repeatedApply.stderr);
  assert.deepEqual(snapshot(folder), after);
});

test("apply upgrades the stage prompt an earlier kit installed and keeps the original backup", (t) => {
  const folder = fixture(t);
  assert.equal(install("apply", folder).status, 0);
  writeFileSync(join(folder, "stage.md"), earlierStage);

  const check = install("check", folder);
  assert.equal(check.status, 0, check.stderr);
  const applied = install("apply", folder);
  assert.equal(applied.status, 0, applied.stderr);
  const after = snapshot(folder);
  assert.equal(after["stage.md"].text, prompt("stage.md"));
  assert.equal(after[backup("stage.md")].text, originals["stage.md"]);
});

for (const [label, earlier] of Object.entries({ "review prompts an earlier kit": earlierReview, "prompts the kit before .cherry-scratch": beforeScratch })) {
test("apply upgrades the " + label + " installed and keeps the original backups", (t) => {
  const folder = fixture(t);
  assert.equal(install("apply", folder).status, 0);
  for (const [name, source] of Object.entries(earlier)) writeFileSync(join(folder, name), source);

  const applied = install("apply", folder);
  assert.equal(applied.status, 0, applied.stderr);
  const after = snapshot(folder);
  for (const name of Object.keys(earlier)) {
    assert.equal(after[name].text, prompt(name));
    assert.equal(after[backup(name)].text, originals[name]);
  }
});
}

for (const name of Object.keys(beforeScratch)) {
  test(name + " keeps extra copies and builds inside the task clone", () => {
    assert.match(prompt(name), /extra copy of the repo, build.* in `\.cherry-scratch\/` inside the task clone, never in `\/tmp`, `\$TMPDIR`/);
  });
}

for (const name of ["verifier.md", "verifierRecheck.md"]) {
  test(name + " needs a cause and the builder's proof before a failing test stops being a finding", () => {
    const rendered = fill(prompt(name), samples);
    const rule = rendered.slice(rendered.indexOf("3. Run every Verify"), rendered.indexOf("\n4. Check:"));
    assert.match(rule, /this PR neither adds nor changes/);
    assert.match(rule, /Cause: .*Operation not permitted.*fails the same way on the base/);
    assert.match(rule, /git merge-base HEAD/);
    assert.ok(rule.includes("report that command on `" + samples.head + "`"));
    assert.match(rule, /covers code this PR changes, the proof must also name that test as passing/);
    assert.match(rule, /no proof, the only finding is the missing result/);
    assert.match(rule, /Without the cause, it is a finding/);
  });
}

test("a re-review judges earlier findings on the current head", () => {
  const rendered = fill(prompt("verifierRecheck.md"), samples);
  const rule = rendered.indexOf("Check each earlier finding against the code at `" + samples.head + "`");
  assert.ok(rule > 0 && rule < rendered.indexOf("F<n>: FIXED"));
});

test("the builder reports results by commit, reviews its own diff and reproduces findings first", () => {
  const rendered = fill(prompt("builder.md"), samples);
  assert.match(rendered, /its result and the commit it ran on/);
  assert.match(rendered, /run that test on the base too/);
  assert.match(rendered, /read your own diff the way the verifier will/);
  assert.match(rendered, /write a test that reproduces each one and see it fail/);
});

test("an earlier kit prompt without its backup is refused before writing any file", (t) => {
  const folder = fixture(t);
  writeFileSync(join(folder, "stage.md"), earlierStage);
  const before = snapshot(folder);
  for (const mode of ["check", "apply"]) {
    const result = install(mode, folder);
    assert.notEqual(result.status, 0);
    assert.match(result.stderr, /stage\.md\.before-task-clone is missing/);
    assert.deepEqual(snapshot(folder), before);
  }
});

test("check and apply refuse a changed anchor before writing any file", (t) => {
  const folder = fixture(t);
  writeFileSync(join(folder, "stage.md"), originals["stage.md"].replace("Work in your own worktrees", "Use a different workspace"));
  const before = snapshot(folder);
  for (const mode of ["check", "apply"]) {
    const result = install(mode, folder);
    assert.notEqual(result.status, 0);
    assert.match(result.stderr, /stage\.md.*anchor/i);
    assert.deepEqual(snapshot(folder), before);
  }
});

test("apply rejects an unrelated backup before changing any prompt", (t) => {
  const folder = fixture(t);
  writeFileSync(join(folder, backup("stage.md")), "unrelated backup");
  const before = snapshot(folder);
  const result = install("apply", folder);
  assert.notEqual(result.status, 0);
  assert.match(result.stderr, /stage\.md\.before-task-clone/i);
  assert.deepEqual(snapshot(folder), before);
});
