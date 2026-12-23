import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { cpSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";
import { test } from "node:test";

const step14 = new URL("../step-14-risk/", import.meta.url);
const installer = new URL("./install.mjs", import.meta.url);
const repo = "acme/web";
const url = `https://github.com/${repo}/pull/41`;
const head = "a".repeat(40);
const green = { __typename: "CheckRun", isRequired: true, status: "COMPLETED", conclusion: "SUCCESS" };

function node(script, ...args) {
  const result = spawnSync(process.execPath, [fileURLToPath(script), ...args], { encoding: "utf8" });
  assert.equal(result.status, 0, result.stdout + result.stderr);
}

async function tick(t, { enabled = true, base = "integration", defaultBranch = "main", checks = [green],
  mergeable = "MERGEABLE", isDraft = false, locked = false, commit = head, remoteHead = head, mergeRefused = false,
  phase = "verifying", projects, project = "Storefront", extraChecks, verifiedHead = head, ticks = 1 } = {}) {
  const folder = mkdtempSync(join(tmpdir(), "feature-auto-merge-"));
  t.after(() => rmSync(folder, { recursive: true, force: true }));
  const dir = join(folder, "dispatcher");
  const bin = join(folder, "gh");
  cpSync(new URL("fixtures/dispatcher/", step14), dir, { recursive: true });
  const engine = join(dir, "lib", "engine.mjs");
  // Add the live verifying entry point to the step-14 fixture's verifier-pass path.
  const fixture = readFileSync(engine, "utf8")
    .replace('if (s.phase === "verified") await onVerifierPass(card, s, pr);',
      'if (s.phase === "verifying") await verifying(card, s);')
    .replace("  async function tick() {", `  const enter = (s, phase) => { s.phase = phase; };
  const passed = async (card, s) => onVerifierPass(card, s, await gh.pr(s.pr));
  async function verifying(card, s) {
    const pr0 = await gh.pr(s.pr);
    s.reviews = (s.reviews || 0) + 1;
    return onVerifierPass(card, s, pr0);
  }

  async function tick() {`);
  writeFileSync(engine, fixture);
  node(new URL("patch-engine.mjs", step14), "apply", engine);
  cpSync(new URL("lib/riskHook.mjs", step14), join(dir, "lib", "riskHook.mjs"));
  node(installer, "apply", dir);
  const support = join(folder, "Library", "Application Support", "Cherry Flow");
  mkdirSync(support, { recursive: true });
  const rules = join(support, "project-rules.json");
  writeFileSync(rules, JSON.stringify({ [project]: { autoMergeFeature: enabled } }));
  if (projects) writeFileSync(join(support, "projects.json"), JSON.stringify({ projects }));

  const pr = { baseRefName: base, headRefOid: head, state: "OPEN", isDraft, ciGreen: true, files: 1 };
  const snapshot = {
    data: { repository: { defaultBranchRef: { name: defaultBranch }, pullRequest: {
      ...pr, mergeable, headRefOid: remoteHead,
      commits: { nodes: [{ commit: { oid: commit, statusCheckRollup: {
        contexts: { nodes: checks, pageInfo: { hasNextPage: false } },
      } } }] },
    } } },
  };
  const snapshots = [snapshot];
  if (extraChecks) {
    const first = snapshot.data.repository.pullRequest.commits.nodes[0].commit.statusCheckRollup.contexts;
    const second = structuredClone(snapshot);
    first.pageInfo = { hasNextPage: true, endCursor: "next" };
    second.data.repository.pullRequest.commits.nodes[0].commit.statusCheckRollup.contexts.nodes = extraChecks;
    snapshots.push(second);
  }
  const reads = join(folder, "reads");
  writeFileSync(bin, `#!${process.execPath}
import { appendFileSync } from "node:fs";
appendFileSync(${JSON.stringify(reads)}, JSON.stringify(process.argv.slice(2)) + "\\n");
console.log(${JSON.stringify(JSON.stringify(snapshots))});
`, { mode: 0o755 });
  const merges = [];
  const moves = [];
  const state = { cards: { a: { repo, pr: url, base, verifiedHead, phase } } };
  const { createEngine } = await import(pathToFileURL(engine).href);
  const original = process.env.PATH;
  const originalHome = process.env.HOME;
  // The fake provides every GitHub response. No executable other than the fake can be found as gh.
  process.env.PATH = folder;
  process.env.HOME = folder;
  try {
    const app = createEngine({
      cfg: { cherryRisk: join(folder, "no-risk-cli"), repos: { [repo]: { business: "storefront" } } },
      gh: {
        pr: async () => pr,
        view: async () => pr,
        merge: async (...args) => {
          if (mergeRefused) throw new Error("head moved");
          merges.push(args);
        },
      },
      state,
      say: async () => {},
      moveTo: async (_, list) => moves.push(list),
    });
    if (locked) writeFileSync(join(dir, "auto-merge-locks.json"), JSON.stringify({ "ACME/WEB": "Owner lock" }));
    for (let i = 0; i < ticks; i++) await app.tick();
  } finally {
    process.env.PATH = original;
    if (originalHome === undefined) delete process.env.HOME;
    else process.env.HOME = originalHome;
  }
  const calls = (() => {
    try { return readFileSync(reads, "utf8").trim().split("\n").map(JSON.parse); } catch { return []; }
  })();
  return { merges, calls, moves, reviews: state.cards.a.reviews };
}

test("a green feature PR merges only when the rule is on", async (t) => {
  const off = await tick(t, { enabled: false });
  assert.deepEqual(off.merges, []);
  assert.deepEqual(off.calls, []);
  const on = await tick(t);
  assert.deepEqual(on.merges, [[url, head, "--merge"]]);
  assert.equal(on.calls.length, 1);
  assert.deepEqual(on.calls[0].slice(0, 4), ["api", "graphql", "--paginate", "--slurp"]);
});

for (const [name, input] of Object.entries({
  "red CI": { checks: [{ ...green, conclusion: "FAILURE" }] },
  "pending CI": { checks: [{ ...green, status: "IN_PROGRESS", conclusion: null }] },
  "no required CI": { checks: [{ ...green, isRequired: false }] },
  "a stale result": { commit: "b".repeat(40) },
  "an unreviewed head": { verifiedHead: "b".repeat(40) },
  "a moved head": { remoteHead: "b".repeat(40) },
  "a conflict": { mergeable: "CONFLICTING" },
  "unknown mergeability": { mergeable: "UNKNOWN" },
  "a draft": { isDraft: true },
  "main": { base: "main" },
  "the default branch": { base: "develop", defaultBranch: "develop" },
  "an owner lock": { locked: true },
  "a rule on another project": { project: "Other" },
  "a head rejected by GitHub": { mergeRefused: true },
})) {
  test(`leaves the PR alone with ${name}`, async (t) => {
    assert.deepEqual((await tick(t, input)).merges, []);
  });
}

test("a failing required check on the next page blocks the merge", async (t) => {
  const out = await tick(t, { extraChecks: [{ __typename: "StatusContext", isRequired: true, state: "FAILURE" }] });
  assert.deepEqual(out.merges, []);
});

for (const [name, input] of Object.entries({
  "red CI": { checks: [{ ...green, conclusion: "FAILURE" }] },
  "a conflict": { mergeable: "CONFLICTING" },
  "a draft": { isDraft: true },
  "no required checks": { checks: [{ ...green, isRequired: false }] },
  "an owner lock": { locked: true },
})) {
  test(`a feature/ PR with ${name} reaches manual approval without merging`, async (t) => {
    const out = await tick(t, { base: "feature/saved-cart", ...input });
    assert.deepEqual(out.merges, []);
    assert.deepEqual(out.moves, ["Needs Sergio"]);
  });
}

test("a required commit status can pass alongside an optional failure", async (t) => {
  const out = await tick(t, { checks: [
    { __typename: "StatusContext", isRequired: true, state: "SUCCESS" },
    { ...green, isRequired: false, conclusion: "FAILURE" },
  ] });
  assert.deepEqual(out.merges, [[url, head, "--merge"]]);
});

test("the rule intercepts the existing feature merge only while it is on", async (t) => {
  const pending = { base: "feature/saved-cart", checks: [{ ...green, status: "IN_PROGRESS" }] };
  assert.deepEqual((await tick(t, pending)).merges, []);
  assert.deepEqual((await tick(t, { ...pending, enabled: false })).merges, [[url, head, "--squash"]]);
});

for (const [name, input] of Object.entries({
  "pending checks": { checks: [{ ...green, status: "IN_PROGRESS" }] },
  "unknown mergeability": { mergeable: "UNKNOWN" },
})) {
  test(`${name} wait quietly for six ticks, then reach manual approval`, async (t) => {
    const options = { base: "feature/saved-cart", ...input };
    const quiet = await tick(t, { ...options, ticks: 6 });
    assert.deepEqual(quiet.moves, []);
    assert.equal(quiet.reviews, 1);
    const expired = await tick(t, { ...options, ticks: 7 });
    assert.deepEqual(expired.merges, []);
    assert.deepEqual(expired.moves, ["Needs Sergio"]);
    assert.equal(expired.reviews, 1);
  });
}

test("a renamed project can merge while waiting for approval", async (t) => {
  const projects = { Orchard: { step9: { business: "storefront" } } };
  const out = await tick(t, { project: "Orchard", projects, phase: "awaiting-ci" });
  assert.deepEqual(out.merges, [[url, head, "--merge"]]);
});
