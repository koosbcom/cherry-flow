// Invented, minimal stand-in for the dispatcher's lib/engine.mjs, for the step-14 kit's tests.
// It carries the five anchors the kit patches (A1 to A5) and the names they use; nothing else is real.
// Keep A1 on line 4, and keep every anchor byte for byte as the kit's README lists it.
import { repoOf, businessOf as businessOfTitle, short, scoreRisk } from "./core.mjs";

export function createEngine({ cfg = {}, gh, say, log = () => {}, moveTo = async () => {}, state = { cards: {} } }) {
  const rcOf = (s) => cfg.repos?.[s.repo] || {};

  async function finish(card, s, text) {
    s.phase = "done";
    await say(card, text);
    await moveTo(card, "Done");
  }

  async function mergeIfGreen(card, s, pr) {
    if (!pr.ciGreen) return;
    await gh.merge(s.pr, pr.headRefOid, "--merge");
    return finish(card, s, `CI green. Merged ${s.pr} at ${short(pr.headRefOid)}.`);
  }

  async function onVerifierPass(card, s, pr) {
    const rc = rcOf(s);
    if (s.base && s.base.startsWith("feature/")) {
      if (pr.ciGreen) {
        await gh.merge(s.pr, pr.headRefOid, "--squash");
        return finish(card, s, `Verifier PASS. Merged ${s.pr} into ${s.base} at ${short(pr.headRefOid)}.`);
      }
      return;
    }
    if (s.stage) {
      await say(card, `Stage ready for ${businessOfTitle(s.title || "")}.`);
      return moveTo(card, "Stage");
    }
    if (s.promote) return moveTo(card, "Promote");
    const risk = scoreRisk(pr);
    if (risk.level === "A" && pr.ciGreen) {
      if (rc.mergeOnGreen) {
        await gh.merge(s.pr, pr.headRefOid, "--merge");
        return finish(card, s, `Verifier PASS, level A, CI green. Merged ${s.pr} at ${short(pr.headRefOid)}.`);
      }
      await say(card, `Sergio ask: approve to ship. Verifier PASS on ${short(pr.headRefOid)}, level ${risk.level}, repo ${repoOf(`[${s.repo}]`)}. If the head changes first, I re-verify.`);
      return moveTo(card, "Needs Sergio");
    }
    log({ event: "verifier-pass-waiting", card: card.id });
  }

  async function onCiGreen(card, s, pr) {
    if (s.phase === "awaiting-ci") {
      if (rcOf(s).mergeOnGreen) await mergeIfGreen(card, s, pr);
    }
  }

  async function tick() {
    for (const [id, s] of Object.entries(state.cards)) {
      const card = { id };
      if (!s.pr) continue;
      const pr = await gh.view(s.pr);
      if (s.phase === "verified") await onVerifierPass(card, s, pr);
      else if (s.phase === "awaiting-ci") await onCiGreen(card, s, pr);
    }
  }

  return { tick };
}
