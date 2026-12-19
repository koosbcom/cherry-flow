// Tests for the dispatcher's risk hook. gh, say, log and autoMergeAllowed are fakes; cherry-risk is
// test/fake-cherry-risk.mjs, which records its argv so the tests can read what the hook asked for.
import { test } from "node:test";
import assert from "node:assert/strict";
import { mkdtempSync, readFileSync, writeFileSync, existsSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, dirname } from "node:path";
import { fileURLToPath } from "node:url";
import { createRiskHook } from "../lib/riskHook.mjs";

const FAKE = join(dirname(fileURLToPath(import.meta.url)), "fake-cherry-risk.mjs");
const HEAD = "1111111aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
const VERIFIED = "2222222bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb";
const PR = "https://github.com/acme/web/pull/7";

function answer(over = {}) {
  return { decision: "not-eligible", eligible: false, action: "none", head: HEAD, reasons: [],
           cardText: "Not eligible: something", checks: 3, comment: "edited", ...over };
}

function setup({ answers = {}, cherryRisk = FAKE, autoMergeAllowed = (repo) => repo === "acme/web",
                 merge = async () => "", repos } = {}) {
  const dir = mkdtempSync(join(tmpdir(), "risk-hook-"));
  const logFile = join(dir, "argv.jsonl");
  const answersFile = join(dir, "answers.json");
  process.env.FAKE_RISK_LOG = logFile;
  process.env.FAKE_RISK_ANSWERS = answersFile;
  const setAnswers = (a) => writeFileSync(answersFile, JSON.stringify(a));
  setAnswers(answers);
  const merges = [], says = [], logs = [];
  const cfg = {
    cherryRisk,
    repos: repos ?? {
      "acme/web": { localPath: "/tmp/x/web", verifier: { provider: "codex", model: "gpt-5", effort: "high" },
                    mergeOnGreen: false, mergeMethod: "--squash" },
      "acme/api": { localPath: "/tmp/x/api" },
    },
  };
  const hook = createRiskHook({
    cfg,
    gh: { merge: async (url, sha, method) => { merges.push({ url, sha, method }); return merge(url, sha, method); } },
    say: (card, text) => says.push({ card, text }),
    log: (obj) => logs.push(obj),
    rcOf: (s) => cfg.repos[s.repo],
    dir,
    autoMergeAllowed,
  });
  const calls = () => existsSync(logFile)
    ? readFileSync(logFile, "utf8").trim().split("\n").filter(Boolean).map((l) => JSON.parse(l)) : [];
  return { hook, dir, merges, says, logs, calls, setAnswers };
}

const card = { id: "card-1" };
const state = (over = {}) => ({ repo: "acme/web", pr: PR, base: "main", verifiedHead: VERIFIED, shortLink: "abc",
                                phase: "review", ...over });
const verbs = (calls) => calls.map((c) => c[0]);
const valueOf = (argv, name) => { const i = argv.indexOf(name); return i < 0 ? undefined : argv[i + 1]; };

test("eligible gate merges once at the rated head", async () => {
  const t = setup({ answers: {
    gate: answer({ decision: "eligible-waiting", eligible: true, action: "merge",
                   cardText: "Auto-merged acme/web#7 at 1111111: two-way, small, all 3 checks green." }),
    merged: answer({ decision: "merged", cardText: "Merged acme/web#7 at 1111111." }),
  } });
  const r = await t.hook.gateAndMerge(card, state(), {});
  assert.equal(t.merges.length, 1);
  assert.deepEqual(t.merges[0], { url: PR, sha: HEAD, method: "--squash" });
  assert.deepEqual(verbs(t.calls()), ["gate", "merged"]);
  assert.equal(valueOf(t.calls()[1], "--head"), HEAD);
  assert.equal(r.merged, true);
  assert.match(r.cardText, /^Auto-merged/);
});

test("merge on green uses a merge commit", async () => {
  const t = setup({
    answers: { gate: answer({ eligible: true, action: "merge", cardText: "Auto-merged acme/web#7" }), merged: answer() },
    repos: { "acme/web": { localPath: "/tmp/x/web", mergeOnGreen: true, mergeMethod: "--squash" } },
  });
  await t.hook.gateAndMerge(card, state(), {});
  assert.equal(t.merges[0].method, "--merge");
});

test("409 refreshes and never retries", async () => {
  const t = setup({
    answers: { gate: answer({ eligible: true, action: "merge", cardText: "Auto-merged acme/web#7" }), refresh: answer() },
    merge: async () => { throw new Error("HTTP 409: Head branch was modified. Review and try the merge again."); },
  });
  const r = await t.hook.gateAndMerge(card, state(), {});
  assert.equal(t.merges.length, 1);
  assert.deepEqual(verbs(t.calls()), ["gate", "refresh"]);
  assert.equal(r.merged, false);
  assert.match(r.askSuffix, /^\nNot eligible: merge refused by GitHub \(.*409.*\); head 1111111 no longer the rated commit$/);
});

test("waiting stays quiet, then asks", async () => {
  const t = setup({ answers: { gate: answer({ decision: "eligible-waiting", cardText: "Waiting: checks running" }) } });
  for (let i = 1; i <= 6; i++) {
    const r = await t.hook.gateAndMerge(card, state(), {});
    assert.equal(r.waiting, true, `gate ${i}`);
    assert.equal(r.askSuffix, undefined, `gate ${i}`);
  }
  assert.equal(t.says.length, 0);
  const seventh = await t.hook.gateAndMerge(card, state(), {});
  assert.equal(seventh.merged, false);
  assert.ok(!seventh.waiting);
  assert.equal(seventh.askSuffix, "\nWaiting: checks running");
  // The counter starts over after the request.
  assert.equal((await t.hook.gateAndMerge(card, state(), {})).waiting, true);
  assert.equal(t.merges.length, 0);
});

test("a different decision resets the wait count", async () => {
  const t = setup({ answers: { gate: answer({ decision: "eligible-waiting", cardText: "Waiting: checks" }) } });
  for (let i = 0; i < 5; i++) await t.hook.gateAndMerge(card, state(), {});
  t.setAnswers({ gate: answer() });
  assert.equal((await t.hook.gateAndMerge(card, state(), {})).askSuffix, "\nNot eligible: something");
  t.setAnswers({ gate: answer({ decision: "eligible-waiting", cardText: "Waiting: checks" }) });
  for (let i = 0; i < 6; i++) assert.equal((await t.hook.gateAndMerge(card, state(), {})).waiting, true);
});

test("updated branch says so and waits", async () => {
  const t = setup({ answers: { gate: answer({ decision: "eligible-waiting", action: "updatedBranch",
                                              cardText: "Waiting: branch updated" }) } });
  const r = await t.hook.gateAndMerge(card, state({ base: "feature/x" }), {});
  assert.equal(r.waiting, true);
  assert.equal(r.askSuffix, undefined);
  assert.equal(t.says.length, 1);
  assert.equal(t.says[0].text, "Branch updated from feature/x for auto-merge; re-verifying the new head.");
  assert.equal(t.merges.length, 0);
});

test("cherry-risk gets the worktree and verified head", async () => {
  const t = setup({ answers: { gate: answer(), refresh: answer() } });
  await t.hook.tick([{ card, s: state({ base: "feature/x" }) }]);
  await t.hook.gateAndMerge(card, state({ base: "feature/x" }), {});
  const refresh = t.calls().find((c) => c[0] === "refresh");
  const gate = t.calls().find((c) => c[0] === "gate");
  for (const argv of [refresh, gate]) {
    assert.equal(valueOf(argv, "--worktree"), "/tmp/x/web-dsp-abc");
    assert.equal(valueOf(argv, "--verified-head"), VERIFIED);
    assert.equal(valueOf(argv, "--kind"), "feature");
    assert.equal(valueOf(argv, "--dir"), t.dir);
    assert.equal(valueOf(argv, "--card"), "card-1");
    assert.equal(valueOf(argv, "--pr"), PR);
    assert.equal(valueOf(argv, "--judge"), "codex:gpt-5:high");
    assert.equal(valueOf(argv, "--fallback-judge"), "claude:claude-sonnet-5-5");
  }
  assert.equal(valueOf(gate, "--allowed"), "true");
  assert.equal(valueOf(refresh, "--allowed"), undefined);
});

test("kind follows base, stage and promote", () => {
  const t = setup();
  const rc = { localPath: "/tmp/x/web" };
  const kind = (s) => valueOf(t.hook.cliArgs(card, state(s), rc, "refresh"), "--kind");
  assert.equal(kind({ base: "feature/y" }), "feature");
  assert.equal(kind({ stage: true }), "stage");
  assert.equal(kind({ promote: true }), "promote");
  assert.equal(kind({}), "task");
  const bare = t.hook.cliArgs(card, state({ verifiedHead: undefined }), {}, "gate");
  assert.equal(bare.includes("--worktree"), false);
  assert.equal(bare.includes("--verified-head"), false);
});

test("tick refreshes each open PR at most every 5 minutes, sooner on a new head", async () => {
  const t = setup({ answers: { refresh: answer() } });
  let now = 1_000_000;
  t.hook.now = () => now;
  const cards = [{ card, s: state() }, { card: { id: "card-2" }, s: state({ pr: PR + "0", phase: "done" }) },
                 { card: { id: "card-3" }, s: state({ pr: undefined }) }];
  await t.hook.tick(cards);
  await t.hook.tick(cards);
  assert.deepEqual(verbs(t.calls()).filter((v) => v === "refresh").length, 1);
  cards[0].s.verifiedHead = "3333333";
  await t.hook.tick(cards);
  assert.deepEqual(verbs(t.calls()).filter((v) => v === "refresh").length, 2);
  now += 5 * 60_000;
  await t.hook.tick(cards);
  assert.deepEqual(verbs(t.calls()).filter((v) => v === "refresh").length, 3);
});

test("tick posts revert notices every 30 minutes and only logs errors", async () => {
  const t = setup({ answers: {
    refresh: { exit: 1, stdout: "{\"error\":\"boom\"}" },
    "scan-reverts": { notices: [{ repo: "acme/web", card: "card-1", pr: 7, revertPr: 9, text: "PR 7 was reverted" }] },
  } });
  let now = 1_000_000;
  t.hook.now = () => now;
  await t.hook.tick([{ card, s: state() }]);
  assert.equal(t.says.length, 1);
  assert.equal(t.says[0].text, "PR 7 was reverted");
  assert.equal(t.says[0].card, card);
  assert.ok(t.logs.some((l) => /boom|refresh/.test(JSON.stringify(l))));
  now += 10 * 60_000;
  await t.hook.tick([{ card, s: state() }]);
  assert.equal(verbs(t.calls()).filter((v) => v === "scan-reverts").length, 1);
  now += 20 * 60_000;
  await t.hook.tick([{ card, s: state() }]);
  assert.equal(verbs(t.calls()).filter((v) => v === "scan-reverts").length, 2);
});

test("missing cherry-risk never merges", async () => {
  const t = setup({ cherryRisk: "/nonexistent/cherry-risk" });
  const r = await t.hook.gateAndMerge(card, state(), {});
  await t.hook.gateAndMerge(card, state(), {});
  await t.hook.tick([{ card, s: state() }]);
  assert.equal(t.merges.length, 0);
  assert.equal(r.merged, false);
  assert.equal(r.askSuffix, "\nNot eligible: cherry-risk not found");
  assert.equal(t.says.length, 0);
  assert.equal(t.logs.filter((l) => /not found/.test(JSON.stringify(l))).length, 1);
});

test("locks file lists refused repos", () => {
  const t = setup();
  const locks = JSON.parse(readFileSync(join(t.dir, "auto-merge-locks.json"), "utf8"));
  assert.deepEqual(locks, { "acme/api": "Auto-merge is limited to one repo of this owner by the dispatcher's rule" });
});

test("without autoMergeAllowed, no locks file and gate says false", async () => {
  const t = setup({ autoMergeAllowed: null, answers: { gate: answer() } });
  assert.equal(existsSync(join(t.dir, "auto-merge-locks.json")), false);
  assert.ok(t.logs.length >= 1);
  await t.hook.gateAndMerge(card, state(), {});
  assert.equal(valueOf(t.calls()[0], "--allowed"), "false");
});

test("the module does not import the dispatcher's core", () => {
  const src = readFileSync(join(dirname(fileURLToPath(import.meta.url)), "../lib/riskHook.mjs"), "utf8");
  assert.equal(src.includes("core.mjs"), false);
});
