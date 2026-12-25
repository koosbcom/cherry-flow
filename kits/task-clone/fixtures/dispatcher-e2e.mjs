import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import {
  chmodSync, copyFileSync, existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, symlinkSync, writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";
import { originals } from "./original-prompts.mjs";

const kit = fileURLToPath(new URL("../", import.meta.url));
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
  const binary = fileURLToPath(new URL("../../../.build/debug/cherry-flow", import.meta.url));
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

function dispatcher(t, kit, { now, save, cloneRemoveTimeoutMs } = {}) {
  const originalHome = process.env.HOME;
  process.env.HOME = kit.root;
  t.after(() => {
    if (originalHome === undefined) delete process.env.HOME;
    else process.env.HOME = originalHome;
  });
  const starts = [], sends = [], comments = [], events = [];
  const state = { cards: {} };
  const overrides = join(kit.root, "dispatcher-overrides.json");
  let reply = "";
  const engine = kit.makeEngine({
    cfg: {
      overrides,
      ...(cloneRemoveTimeoutMs ? { cloneRemoveTimeoutMs } : {}),
      repos: { [repo]: { t3Project: "empty-workspace", baseBranch: "main", localPath: "" } },
      maxCiFixes: 3,
      lists: { building: "Building", verifying: "Verifying" },
    },
    state, now, save: () => save?.(state),
    prompts: { ...kit.prompts, ciFix: "Fix CI" },
    gh: { pr: async () => ({ headRefOid: "abc123" }), checks: async () => "fail" },
    log: (entry) => events.push(entry),
    trello: { comment: async (_id, note) => comments.push(note) },
    t3: {
      start: async (args) => { starts.push(args); return "builder-1"; },
      send: async (thread, prompt) => sends.push({ thread, prompt }),
      status: async () => ({ state: "idle" }),
      read: async () => reply,
      settle: async () => {},
    },
  });
  return { tick: (card) => engine.tick(card), setReply: (value) => { reply = value; },
    state, starts, sends, comments, events, overrides };
}

export { dispatcher, git, installCLI, installDispatcher, kit, repo, task };
