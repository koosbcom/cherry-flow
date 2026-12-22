import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import {
  chmodSync, copyFileSync, existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, symlinkSync, writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import test from "node:test";
import { fileURLToPath, pathToFileURL } from "node:url";
import { originals } from "./fixtures/original-prompts.mjs";

const kit = fileURLToPath(new URL(".", import.meta.url));
const repo = "owner/x";
const task = (shortLink) => ({
  id: "id-" + shortLink,
  shortLink,
  shortUrl: "https://example.test/cards/" + shortLink,
  name: "[Garden] Plant labels",
  desc: "Repo: " + repo,
});

const gitEnv = {
  PATH: "/usr/bin:/bin",
  GIT_CONFIG_NOSYSTEM: "1",
  GIT_CONFIG_GLOBAL: "/dev/null",
  GIT_ALLOW_PROTOCOL: "file",
};

function run(program, args, env) {
  const result = spawnSync(program, args, { env, encoding: "utf8", timeout: 30_000 });
  if (result.error) throw result.error;
  assert.equal(result.status, 0, [program, ...args, result.stdout, result.stderr].join("\n"));
  return result.stdout;
}

const git = (...args) => run("/usr/bin/git", args, gitEnv);

async function installDispatcher(t) {
  const root = mkdtempSync(join(tmpdir(), "task-clone e2e "));
  t.after(() => rmSync(root, { recursive: true, force: true }));
  const engine = join(root, "lib", "engine.mjs");
  const promptsDir = join(root, "prompts");
  mkdirSync(dirname(engine));
  mkdirSync(promptsDir);
  copyFileSync(join(kit, "fixtures", "engine.mjs"), engine);
  for (const [name, original] of Object.entries(originals)) writeFileSync(join(promptsDir, name), original);

  // Match KitInstall's order, including both checks before either apply.
  for (const mode of ["check", "apply"]) {
    run(process.execPath, [join(kit, "patch-engine.mjs"), mode, engine]);
    run(process.execPath, [join(kit, "install-prompts.mjs"), mode, promptsDir]);
    if (mode === "check") {
      assert.equal(existsSync(engine + ".before-task-clone"), false);
      assert.equal(readFileSync(join(promptsDir, "builder.md"), "utf8"), originals["builder.md"]);
    }
  }

  const prompts = {};
  for (const [name, original] of Object.entries(originals)) {
    const installed = readFileSync(join(promptsDir, name), "utf8");
    assert.equal(readFileSync(join(promptsDir, name + ".before-task-clone"), "utf8"), original);
    assert.equal(installed, readFileSync(join(kit, "prompts", name), "utf8"));
    prompts[name.slice(0, -3)] = installed;
  }
  const { makeEngine } = await import(pathToFileURL(engine));
  return { root, makeEngine, prompts };
}

const shellArg = (value) => "'" + value.replaceAll("'", "'\\''") + "'";

function installCLI({ root }) {
  const binary = fileURLToPath(new URL("../../.build/debug/cherry-flow", import.meta.url));
  assert.ok(existsSync(binary), "Run swift build to compile the real cherry-flow CLI");
  const cli = join(root, "Library/Application Support/Cherry Flow/bin/cherry-flow");
  const tools = join(root, "tools");
  const gh = join(tools, "gh");
  const clones = join(root, "clones");
  mkdirSync(tools);
  copyFileSync(join(kit, "fixtures", "fake-gh.sh"), gh);
  chmodSync(gh, 0o700);
  symlinkSync(gh, join(tools, "git"));
  run(gh, ["seed", "fixture"], gitEnv);
  mkdirSync(dirname(cli), { recursive: true });
  const env = Object.entries(gitEnv).map(([key, value]) => shellArg(key + "=" + value));
  // The dispatcher still launches the real CLI through its normal per-home path.
  writeFileSync(cli, "#!/bin/sh\nexec /usr/bin/env -i " + env.join(" ") + " " + shellArg(binary)
    + ' "$@" --root ' + shellArg(clones) + " --tool-root " + shellArg(tools) + "\n", { mode: 0o700 });
  return { clones, remote: join(tools, "fixture.git") };
}

function dispatcher(t, kit) {
  const originalHome = process.env.HOME;
  process.env.HOME = kit.root;
  t.after(() => {
    if (originalHome === undefined) delete process.env.HOME;
    else process.env.HOME = originalHome;
  });
  const starts = [], comments = [], events = [];
  const state = { cards: {} };
  const overrides = join(kit.root, "dispatcher-overrides.json");
  let reply = "";
  const engine = kit.makeEngine({
    cfg: {
      overrides,
      repos: { [repo]: { t3Project: "empty-workspace", baseBranch: "main", localPath: "" } },
      lists: { building: "Building", verifying: "Verifying" },
    },
    state,
    prompts: kit.prompts,
    log: (entry) => events.push(entry),
    trello: { comment: async (_id, note) => comments.push(note) },
    t3: {
      start: async (args) => { starts.push(args); return "builder-1"; },
      status: async () => ({ state: "idle" }),
      read: async () => reply,
      settle: async () => {},
    },
  });
  return { tick: (card) => engine.tick(card), setReply: (value) => { reply = value; },
    state, starts, comments, events, overrides };
}

test("S3 o kit instalado entrega o clone à tarefa e limpa depois do push", async (t) => {
  const installed = await installDispatcher(t);
  const { clones, remote } = installCLI(installed);
  const run = dispatcher(t, installed);
  const card = task("T1");
  await run.tick(card);
  assert.equal(run.starts.length, 1, run.comments.join("\n"));
  const path = run.state.cards[card.id].clone.path;
  assert.equal(path, join(clones, "cf-task-T1-owner-x"));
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
  assert.deepEqual(run.events, [
    { card: "T1", repo, note: "skipped: repo removed" },
    { card: "T2", repo, note: "skipped: repo removed" },
  ]);
});
