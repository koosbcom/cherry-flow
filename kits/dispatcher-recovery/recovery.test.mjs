import test from "node:test";
import assert from "node:assert/strict";
import { freshBuilderArgs, independentReviewers, listedThreadLimit, needsFreshBuilder, recoveryEnabled } from "./recovery.mjs";

const antigravity = { provider: "antigravity", model: "gemini-test" };
const codex = { provider: "codex", model: "gpt-test" };
const claude = { provider: "claudeAgent", model: "claude-test" };

test("Codex can take over from Antigravity when Claude remains an independent reviewer", () => {
  const choices = independentReviewers([codex, antigravity], [antigravity.provider, codex.provider], [claude, antigravity]);
  assert.deepEqual(choices, [claude]);
  assert.deepEqual(independentReviewers([codex, antigravity], [antigravity.provider, codex.provider]), []);
});

test("the ordinary reviewer stays ahead of the reserve and repeated providers appear once", () => {
  const choices = independentReviewers([codex, antigravity], [antigravity.provider], [claude, codex]);
  assert.deepEqual(choices, [codex, claude]);
});

test("a quota report for the previous provider is stale after a switch", () => {
  const oldLimit = { id: "thread-1", provider: antigravity.provider, resetAt: "2026-12-27T03:41:00Z" };
  const newLimit = { id: "thread-1", provider: codex.provider, resetAt: "2026-12-22T16:00:00Z" };
  assert.equal(listedThreadLimit([oldLimit], "thread-1", codex.provider), null);
  assert.equal(listedThreadLimit([oldLimit, newLimit], "thread-1", codex.provider), newLimit);
  const legacy = { id: "thread-2", resetAt: "2026-12-22T16:00:00Z" };
  assert.equal(listedThreadLimit([legacy], "thread-2", codex.provider), legacy);
});

test("generic builder failure can recover once in an existing worktree", () => {
  const path = "/example/alpha-dsp-23";
  const status = { state: "error", lastError: "error", queued: 0 };
  const exists = (candidate) => candidate === path;
  assert.ok(needsFreshBuilder(status, {}, path, exists));
  assert.ok(!needsFreshBuilder(status, { builderRecovery: { from: "old" } }, path, exists));
  assert.ok(!needsFreshBuilder(status, { stage: "prod" }, path, exists));
  assert.ok(!needsFreshBuilder(status, { promote: "feature" }, path, exists));
  assert.ok(!needsFreshBuilder(status, {}, "/missing", exists));
  assert.ok(!needsFreshBuilder({ ...status, queued: 1 }, {}, path, exists));
  assert.ok(!needsFreshBuilder({ ...status, lastError: "context window limit exceeded" }, {}, path, exists));
});

test("the replacement gets the worktree, original instructions, decisions, and open review findings", () => {
  const args = freshBuilderArgs({
    card: { shortLink: "T-23" },
    repo: { t3Project: "project-1" },
    worktree: "/example/Alpha project-dsp-23",
    selection: { instanceId: codex.provider, model: codex.model, options: [{ id: "reasoningEffort", value: "medium" }] },
    decisions: "- Keep the existing API.",
    builder: "Continue the existing pull request.",
    review: "F1: Add a regression test.",
  });
  assert.deepEqual(
    { ...args, prompt: undefined },
    { title: "DSP T-23 build recovery", project: "project-1", provider: codex.provider, model: codex.model, effort: "medium", prompt: undefined },
  );
  assert.match(args.prompt, /"\/example\/Alpha project-dsp-23"/);
  assert.match(args.prompt, /Continue the existing pull request/);
  assert.match(args.prompt, /Keep the existing API/);
  assert.match(args.prompt, /F1: Add a regression test/);
});

test("a scoped rollout leaves other repos on their existing recovery policy", () => {
  assert.ok(recoveryEnabled({}, "example/alpha"));
  assert.ok(recoveryEnabled({ recoveryRepos: ["example/alpha"] }, "example/alpha"));
  assert.ok(!recoveryEnabled({ recoveryRepos: ["example/alpha"] }, "example/beta"));
  assert.ok(!recoveryEnabled(undefined, "example/alpha"));
});
