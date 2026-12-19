// End to end for the step-14 kit (CF-332): the kit is applied to a copy of fixtures/dispatcher, and the patched
// engine runs ticks that call the real cherry-risk (.build/debug/cherry-risk, or $CHERRY_RISK_BIN). GitHub is
// fixtures/fake-gh, first on PATH as `gh`; the judge is fixtures/fake-claude through CHERRY_RISK_CLAUDE. PATH holds
// only the fake gh and links to node and git, plus /usr/bin:/bin, so no real gh or claude can be found.
// The worktree is a git repo made here; nothing reaches the network or an account. Repos are invented.
import { test } from "node:test";
import assert from "node:assert/strict";
import { execFileSync, spawnSync } from "node:child_process";
import { chmodSync, cpSync, existsSync, mkdirSync, mkdtempSync, readFileSync, symlinkSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";

const KIT = dirname(dirname(fileURLToPath(import.meta.url)));
const ROOT = dirname(dirname(KIT));
const FIXTURE = join(KIT, "fixtures", "dispatcher");
const FAKE_GH = join(KIT, "fixtures", "fake-gh");
const FAKE_CLAUDE = join(KIT, "fixtures", "fake-claude");
const RISK_BIN = process.env.CHERRY_RISK_BIN || join(ROOT, ".build", "debug", "cherry-risk");
const REPO = "ACME/web";

/// Fails, never skips, when a piece is missing.
function requireTools() {
  const missing = [[RISK_BIN, "cherry-risk"], [FAKE_GH, "fake-gh"], [FAKE_CLAUDE, "fake-claude"]]
    .filter(([p]) => !existsSync(p)).map(([p, name]) => `${name} (${p})`);
  assert.equal(missing.length, 0, `missing ${missing.join(", ")}: run \`swift build\` in ${ROOT} first`);
}

const realGit = (() => {
  const r = spawnSync("/bin/sh", ["-c", "command -v git"], { encoding: "utf8" });
  return r.stdout.trim() || "/usr/bin/git";
})();

/// A dispatcher folder with the kit applied, a worktree, the fakes on PATH and the state of the fake GitHub.
function world(t, { files = ["src/util/date.ts"], mergeStatus = 0, checks } = {}) {
  requireTools();
  const tmp = mkdtempSync(join(tmpdir(), "step14-e2e-"));
  const dir = join(tmp, "dispatcher");
  cpSync(FIXTURE, dir, { recursive: true });
  const env = { ...process.env, DISPATCHER_DIR: dir, CHERRY_RISK_BIN: RISK_BIN };
  const applied = spawnSync("bash", [join(KIT, "apply.sh"), "apply"], { encoding: "utf8", env });
  assert.equal(applied.status, 0, applied.stdout + applied.stderr);

  // The worktree the hook names: <localPath>-dsp-<shortLink>.
  const localPath = join(tmp, "web");
  const shortLink = "e2eweb";
  const worktree = `${localPath}-dsp-${shortLink}`;
  mkdirSync(join(worktree, "src", "util"), { recursive: true });
  mkdirSync(join(worktree, "src", "app"), { recursive: true });
  writeFileSync(join(worktree, "src", "util", "date.ts"), "export function isoDay(d: Date): string {\n  return d.toISOString().slice(0, 10);\n}\n");
  writeFileSync(join(worktree, "src", "app", "main.ts"), 'import { isoDay } from "../util/date";\n\nexport const today = isoDay(new Date(0));\n');
  const git = (...args) => execFileSync(realGit, ["-c", "user.name=Test", "-c", "user.email=test@example.invalid",
    "-c", "commit.gpgsign=false", ...args], { cwd: worktree, encoding: "utf8" }).trim();
  git("init", "-q", "-b", "main");
  git("add", ".");
  git("commit", "-q", "-m", "date helper");
  const head = git("rev-parse", "HEAD");

  // PATH: the fake gh as `gh`, links to node and git, and the system folders. No real gh or claude.
  const bin = join(tmp, "bin");
  mkdirSync(bin);
  symlinkSync(FAKE_GH, join(bin, "gh"));
  symlinkSync(process.execPath, join(bin, "node"));
  symlinkSync(realGit, join(bin, "git"));
  chmodSync(FAKE_GH, 0o755);
  chmodSync(FAKE_CLAUDE, 0o755);
  const PATH = `${bin}:/usr/bin:/bin`;
  const found = (name) => spawnSync("/bin/sh", ["-c", `command -v ${name}`], { encoding: "utf8", env: { PATH } }).stdout.trim();
  assert.equal(found("gh"), join(bin, "gh"));
  assert.equal(found("claude"), "");

  // cherry-risk is called through a wrapper that logs its argv, then runs the real binary.
  const riskArgv = join(tmp, "cherry-risk-argv.log");
  const wrapper = join(tmp, "cherry-risk");
  writeFileSync(wrapper, `#!/bin/sh\nprintf '%s\\n' "$*" >> "${riskArgv}"\nexec "${RISK_BIN}" "$@"\n`);
  chmodSync(wrapper, 0o755);

  const url = `https://github.com/${REPO}/pull/41`;
  const stateFile = join(tmp, "gh-state.json");
  const pr = { repo: REPO, number: 41, head, base: "main", files, checks: checks || [{ name: "build", bucket: "pass" }],
               required: ["build"], comments: [], mergeStatus };
  writeFileSync(stateFile, JSON.stringify({ login: "cherry-bot", pageSize: 30, nextId: 501, prs: { [url]: pr } }));
  const rc = { mergeOnGreen: true, localPath };
  writeFileSync(join(dir, "config.json"), JSON.stringify({ repos: { [REPO]: rc } }));

  const saved = { ...process.env };
  Object.assign(process.env, {
    PATH, HOME: tmp, CHERRY_RISK_BIN: RISK_BIN, CHERRY_RISK_CLAUDE: FAKE_CLAUDE,
    FAKE_GH_STATE: stateFile, FAKE_GH_LOG: join(tmp, "gh.log"), FAKE_CLAUDE_LOG: join(tmp, "claude.log"),
  });
  t.after(() => { for (const k of Object.keys(process.env)) if (!(k in saved)) delete process.env[k]; Object.assign(process.env, saved); });

  const gh = (args) => spawnSync("gh", args, { encoding: "utf8", env: process.env });
  // The engine's GitHub, through the same fake gh that cherry-risk calls.
  const engineGh = {
    view: async (u) => {
      const v = JSON.parse(gh(["pr", "view", u, "--json", "headRefOid"]).stdout);
      const cs = JSON.parse(gh(["pr", "checks", u, "--json", "name,bucket"]).stdout);
      const n = gh(["api", "--paginate", `repos/${REPO}/pulls/41/files`, "--jq", ".[].filename"]).stdout.trim().split("\n").length;
      return { headRefOid: v.headRefOid, ciGreen: cs.length > 0 && cs.every((c) => c.bucket === "pass"), files: n };
    },
    merge: async (u, sha, method) => {
      const r = gh(["pr", "merge", u, `--match-head-commit=${sha}`, method]);
      if (r.status !== 0) throw new Error(r.stderr.trim() || `gh exited ${r.status}`);
      return r.stdout;
    },
  };

  const says = [];
  const lines = (f) => (existsSync(f) ? readFileSync(f, "utf8").trim().split("\n").filter(Boolean) : []);
  return {
    tmp, dir, url, head, worktree, shortLink, says,
    card: { repo: REPO, pr: url, base: "main", phase: "working", shortLink, verifiedHead: head },
    push(line) {
      writeFileSync(join(worktree, "src", "util", "date.ts"), readFileSync(join(worktree, "src", "util", "date.ts"), "utf8") + `// ${line}\n`);
      git("commit", "-q", "-am", line);
      const sha = git("rev-parse", "HEAD");
      const s = JSON.parse(readFileSync(stateFile, "utf8"));
      s.prs[url].head = sha;
      writeFileSync(stateFile, JSON.stringify(s));
      return sha;
    },
    state: () => JSON.parse(readFileSync(stateFile, "utf8")),
    ghCalls: () => lines(join(tmp, "gh.log")).map((l) => JSON.parse(l)),
    claudeCalls: () => lines(join(tmp, "claude.log")).map((l) => JSON.parse(l)),
    riskCalls: () => lines(riskArgv),
    async engine(cards) {
      const { createEngine } = await import(pathToFileURL(join(dir, "lib", "engine.mjs")).href + `?t=${Date.now()}`);
      return createEngine({ cfg: { cherryRisk: wrapper, repos: { [REPO]: rc } }, gh: engineGh,
                            say: async (_card, text) => { says.push(text); }, state: { cards } });
    },
  };
}

const writes = (calls) => calls.filter((a) => a.includes("--include")).map((a) => (a.includes("POST") ? "POST" : "PATCH"));
const merges = (calls) => calls.filter((a) => a[0] === "pr" && a[1] === "merge");

test("S1 two ticks with different heads post once and edit once", async (t) => {
  const w = world(t);
  const card = { ...w.card };
  const engine = await w.engine({ c1: card });
  await engine.tick();
  const second = w.push("handle the epoch");
  card.verifiedHead = second;
  await engine.tick();

  assert.deepEqual(writes(w.ghCalls()), ["POST", "PATCH"]);
  const comments = w.state().prs[w.url].comments;
  assert.equal(comments.length, 1);
  assert.ok(comments[0].body.startsWith(`<!-- cherry-flow:risk v1 head=${second} -->`), comments[0].body);
  assert.equal(merges(w.ghCalls()).length, 0);
});

test("S2 a small two-way PR auto-merges at the rated head", async (t) => {
  const w = world(t);
  const card = { ...w.card, phase: "verified" };
  const engine = await w.engine({ c1: card });
  await engine.tick();

  assert.equal(card.phase, "done");
  const closing = w.says.find((s) => s.startsWith("Auto-merged"));
  assert.ok(closing, w.says.join("\n"));
  const merge = merges(w.ghCalls());
  assert.equal(merge.length, 1);
  assert.deepEqual(merge[0].slice(0, 4), ["pr", "merge", w.url, `--match-head-commit=${w.head}`]);

  const comments = w.state().prs[w.url].comments;
  assert.equal(comments.length, 1);
  assert.ok(comments[0].body.includes("two-way") && comments[0].body.includes("small"), comments[0].body);
  assert.ok(comments[0].body.includes(`Merged at ${w.head.slice(0, 7)}`), comments[0].body);
  assert.equal(w.claudeCalls().length, 1);
  assert.ok(w.riskCalls().some((l) => l.includes(`--worktree ${w.worktree}`)), w.riskCalls().join("\n"));
  const log = readFileSync(join(w.dir, "risk-log.jsonl"), "utf8").trim().split("\n");
  assert.match(log.at(-1), /"decision":"merged"/);
});

test("S5 a workflow change is not merged and the ask ends with Not eligible", async (t) => {
  const w = world(t, { files: [".github/workflows/ci.yml"] });
  const card = { ...w.card, phase: "verified" };
  const engine = await w.engine({ c1: card });
  await engine.tick();

  assert.equal(merges(w.ghCalls()).length, 0);
  const ask = w.says.find((s) => s.startsWith("Sergio ask:"));
  assert.ok(ask, w.says.join("\n"));
  const last = ask.split("\n").at(-1);
  assert.ok(last.startsWith("Not eligible:"), ask);
  assert.ok(last.includes("ci:"), ask);
  assert.notEqual(card.phase, "done");
});

test("409 on the merge is not tried a second time", async (t) => {
  const w = world(t, { mergeStatus: 409 });
  const card = { ...w.card, phase: "verified" };
  const engine = await w.engine({ c1: card });
  await engine.tick();

  assert.equal(merges(w.ghCalls()).length, 1);
  assert.notEqual(card.phase, "done");
  const ask = w.says.find((s) => s.startsWith("Sergio ask:"));
  assert.ok(ask && ask.includes("Not eligible: merge refused by GitHub"), w.says.join("\n"));
  assert.equal(w.state().prs[w.url].merged, undefined);
});
