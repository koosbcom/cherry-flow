import { independentReviewers, listedThreadLimit, recoveryEnabled } from "./recovery.mjs";

export function makeProviders({ cfg, state, t3, now }) {
  const fb = cfg.fallback;
  const isOut = (p) => (state.depleted?.[p] || 0) > now();
  const choices = (role, rc) => [rc[role], ...((rc.fallbacks || fb)?.[role] || [])].filter((c, i, a) => a.findIndex((x) => x.provider === c.provider) === i);
  const pick = (role, rc, banned = []) => choices(role, rc).find((c) => !isOut(c.provider) && !banned.includes(c.provider)) || null;

  async function authors(s) {
    if (!s.authors) s.authors = [(await t3.modelSelection(s.builder)).instanceId];
    return s.authors;
  }
  // A provider never reviews code it wrote. A card that was never switched keeps the repo's reviewer while that one can work.
  const reviewChoices = (s, rc, excluded) => independentReviewers(
    choices("verifier", rc), excluded, recoveryEnabled(fb, s.repo) ? cfg.configJson?.fallback?.verifier || [] : [],
  );
  async function reviewer(s, rc) {
    if (!fb || (!s.authors && !isOut(rc.verifier.provider))) return rc.verifier;
    return reviewChoices(s, rc, await authors(s)).find((c) => !isOut(c.provider)) || null;
  }
  return { on: !!fb, isOut, pick, ranOut, mark, soon, authors, reviewer, nextBuilder, hasIndependentReviewer };
  function ranOut() {}
  function mark() {}
  function soon() {}
  function nextBuilder() {}
  function hasIndependentReviewer() {}
}
