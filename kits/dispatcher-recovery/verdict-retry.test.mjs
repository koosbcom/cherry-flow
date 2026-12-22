import test from "node:test";
import assert from "node:assert/strict";
import { verdictRetryPrompt } from "./verdict-retry.mjs";

const review = { verifier: "thread-1", verifiedHead: "original-head" };

test("a missing or conflicting verdict gets one correction on the same commit", () => {
  for (const result of ["none", "ambiguous"]) {
    const prompt = verdictRetryPrompt(result, review, "original-head");
    assert.match(prompt, /same commit \(original-head\)/);
    assert.match(prompt, /exactly one verdict line/);
    assert.equal(verdictRetryPrompt(result, { ...review, verdictRetried: "thread-1" }, "original-head"), null);
  }
});

test("complete verdicts and reviews of a changed head are ineligible", () => {
  assert.equal(verdictRetryPrompt("pass", review, "original-head"), null);
  assert.equal(verdictRetryPrompt("fail", review, "original-head"), null);
  assert.equal(verdictRetryPrompt("none", review, "new-head"), null);
});
