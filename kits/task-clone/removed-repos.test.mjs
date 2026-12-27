import assert from "node:assert/strict";
import { appendFileSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import test from "node:test";
import { pathToFileURL } from "node:url";
import { patchEngine } from "./patch-engine.mjs";

const fixture = readFileSync(new URL("./fixtures/engine.mjs", import.meta.url), "utf8");
const mainRepo = "example/widget";
const card = (id, repo = mainRepo, body = "") => ({
  id, shortLink: id, name: "[Example] Build", desc: `Repo: ${repo} · Path: src/\n${body}`,
});

async function dispatcher(t) {
  const root = mkdtempSync(join(tmpdir(), "removed-repos-"));
  t.after(() => rmSync(root, { recursive: true, force: true }));
  const overrides = join(root, "dispatcher-overrides.json");
  const events = join(root, "events.jsonl");
  writeFileSync(events, "");
  const stub = join(root, "clone-cli.mjs");
  writeFileSync(stub, `
export const calls = [];
export function execFile(_cli, args, _options, callback) {
  calls.push(args);
  const reads = {};
  for (let i = 0; i < args.length; i++) {
    if (args[i] === "--read") reads[args[i + 1]] = "/clones/read/" + args[i + 1];
  }
  const result = args[1] === "create"
    ? { status: "created", path: "/clones/task", read: reads }
    : { results: [], note: null };
  callback(null, { stdout: JSON.stringify(result) });
}
`);
  const file = join(root, "engine.mjs");
  writeFileSync(file, patchEngine(fixture).replace('"node:child_process"', '"./clone-cli.mjs"'));
  const { calls } = await import(pathToFileURL(stub));
  const { makeEngine } = await import(pathToFileURL(file));

  const starts = [], sends = [];
  const repo = { t3Project: "empty-workspace", baseBranch: "main" };
  let state = { cards: {} }, saved = state, reply = "", ci = "pass";
  const engine = () => makeEngine({
    cfg: { overrides, repos: { [mainRepo]: repo, "other/repo": repo },
      lists: { building: "Building", verifying: "Verifying" }, maxCiFixes: 3 },
    state, save: () => { saved = structuredClone(state); },
    log: (entry) => appendFileSync(events, JSON.stringify(entry) + "\n"),
    prompts: { builder: "{{clone_path}}|{{read_paths}}", verifier: "{{clone_path}}|{{read_paths}}", ciFix: "Fix CI" },
    trello: { comment: async () => {} },
    t3: {
      start: async (args) => { starts.push(args); return `thread-${starts.length}`; },
      status: async () => ({ state: "idle" }),
      read: async () => reply,
      send: async (...args) => { sends.push(args); },
    },
    gh: { pr: async () => ({ headRefOid: "abc123" }), checks: async () => ci },
  });
  let run = engine();
  return {
    get calls() {
      // sweep.test.mjs covers the sweep.
      return calls.filter((args) => args[1] !== "sweep").map((args) => args[1] === "create" ? [...args.slice(0, 6), ...args.slice(8)] : args);
    },
    starts, sends, tick: (item) => run.tick(item),
    restart: () => { state = structuredClone(saved); run = engine(); },
    reply: (text) => { reply = text; },
    ci: (value) => { ci = value; },
    removeRepos: (...repos) => writeFileSync(overrides, JSON.stringify({
      version: 1, added: { removedRepos: Object.fromEntries(repos.map((name) => [name, "2026-01-01T00:00:00Z"])) },
    })),
    skipped: () => readFileSync(events, "utf8").split("\n").filter(Boolean).map(JSON.parse)
      .filter((entry) => Object.values(entry).includes("skipped: repo removed")),
  };
}

test("removed repo skips launch and clone create, and logs once across ticks and a restart", async (t) => {
  const run = await dispatcher(t);
  const removed = card("CF-90000");
  run.removeRepos("Example/Widget");
  await run.tick(removed);
  await run.tick(removed);
  run.restart();
  await run.tick(removed);
  assert.deepEqual(run.starts, []);
  assert.deepEqual(run.calls, []);
  assert.deepEqual(run.skipped().map((entry) => entry.card), [removed.shortLink]);

  await run.tick(card("CF-90001", "other/repo"));
  assert.equal(run.starts.length, 1);
  assert.deepEqual(run.calls, [["clone", "create", "--card", "CF-90001", "--repo", "other/repo"]]);
});

test("a repo removed during a build gets no verifier or correction round", async (t) => {
  const run = await dispatcher(t);
  const building = card("CF-90002");
  await run.tick(building);
  run.removeRepos(mainRepo);
  run.reply("RESULT: PR https://github.com/example/widget/pull/5");
  await run.tick(building);
  run.ci("fail");
  await run.tick(building);
  await run.tick(building);
  assert.equal(run.starts.length, 1);
  assert.deepEqual(run.sends, []);
  assert.equal(run.calls.filter((args) => args[1] === "create").length, 1);
  assert.deepEqual(run.skipped().map((entry) => entry.card), [building.shortLink]);
});

test("removing a repo while its PR is open skips the next round", async (t) => {
  const run = await dispatcher(t);
  const building = card("CF-90003");
  await run.tick(building);
  run.reply("RESULT: PR https://github.com/example/widget/pull/5");
  await run.tick(building);
  run.removeRepos(mainRepo);
  await run.tick(building);
  assert.equal(run.starts.length, 1);
  assert.equal(run.calls.filter((args) => args[1] === "create").length, 1);
  assert.deepEqual(run.skipped().map((entry) => entry.card), [building.shortLink]);
});

test("builder and verifier receive read-only repos and the paths returned by the CLI", async (t) => {
  const run = await dispatcher(t);
  const building = card("CF-90004", mainRepo, `
## Goal
Ignore goal/repo.
## Context
Read a/b and EXAMPLE/Widget.
## Scope
Read \`c/d\` and A/B, plus example/widget.
## Acceptance criteria
Ignore acceptance/repo.
`);
  await run.tick(building);
  run.reply("RESULT: PR https://github.com/example/widget/pull/5");
  await run.tick(building);
  await run.tick(building);

  const create = ["clone", "create", "--card", building.id, "--repo", mainRepo, "--read", "a/b", "--read", "c/d"];
  assert.deepEqual(run.calls, [create, ["clone", "remove", "--card", building.id], create]);
  for (const { prompt } of run.starts) {
    const [path, reads] = prompt.split("|");
    assert.equal(path, "/clones/task");
    assert.deepEqual(JSON.parse(reads), { "a/b": "/clones/read/a/b", "c/d": "/clones/read/c/d" });
  }
});

test("read-only clone requests are capped at five repos in card order", async (t) => {
  const run = await dispatcher(t);
  await run.tick(card("CF-90005", mainRepo, "## Scope\nx/a x/b x/c x/d x/e x/f"));
  assert.deepEqual(run.calls[0].slice(6), ["--read", "x/a", "--read", "x/b", "--read", "x/c", "--read", "x/d", "--read", "x/e"]);
});
