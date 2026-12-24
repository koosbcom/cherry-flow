// Dispatcher merge and wait branches with a small board loop and fakeable adapters.
export function makeEngine({ cfg, state, gh, trello, t3, now, log }) {
  const L = cfg.lists;
  const dry = !!cfg.dryRun;
  const act = async (what, fn) => { log({ act: what }); if (!dry) return fn(); };
  const say = (card, text) => act(`comment ${card.shortLink}: ${text}`, () => trello.comment(card.id, text));
  const enter = (s, phase) => { s.phase = phase; };
  const moveTo = (card, phase) => trello.move(card.id, phase);
  const ownMerge = (s, w) => w.needs === "merged" && (!!s.promote || w.pr === s.pr);
  const sendTaskBuilder = (_card, s, _action, _template, { answer }) => t3.send(s.builder, answer);
  const businessDaysBetween = () => 0;
  const needSergio = () => { throw new Error("Unexpected ask"); };
  const askMerge = needSergio, mergeBase = needSergio;
  const prGuard = () => true, autoMergeAllowed = () => false;
  const rcOf = () => ({}), reverify = needSergio;
  const short = (sha) => sha.slice(0, 7);
  const ciState = () => "none";
  const scoreRisk = () => ({ level: "C", reasons: [] });
  const riskHook = { gateAndMerge: () => ({ merged: false }) };
  const prompts = { answer: "" };

  async function checkMerge(card, s) {
    const w = s.wait;
    if (now() - (w.checkedAt || 0) < (cfg.waitCheckMinutes ?? 30) * 60e3) return false;
    w.checkedAt = now();
    const pr = await gh.reviews(w.pr);
    if (pr.state === "MERGED") {
      delete s.wait;
      if (s.promote) { s.pr = s.pr || w.pr; await finish(card, s, `${w.pr} merged by Sergio.`); return true; }
      await sendTaskBuilder(card, s, `send answer ${s.shortLink}`, prompts.answer, { answer: `The dependency is met: ${w.pr} is merged. Continue the card from where you stopped.`, who: "the dispatcher" });
      s.blocked = 0; enter(s, "building"); await moveTo(card, L.building); await say(card, `${w.pr} merged by Sergio; builder resumed.`);
      return true;
    }
    if (pr.mergeable === "CONFLICTING" && s.promote) { await mergeBase(card, s, `${w.pr} conflicts with ${rcOf(s).baseBranch || "the base"}`); return true; }
    return false;
  }
  async function waitMet(w) {
    const pr = await gh.reviews(w.pr);
    if (w.needs === "mergeable") return pr.state === "MERGED" || pr.mergeable === "MERGEABLE";
    if (w.needs === "merged") return pr.state === "MERGED";
    if (pr.state === "MERGED") return true;
    return (pr.reviews || []).some((r) => r.state === "APPROVED" && (r.author?.login || "").toLowerCase() === w.by.toLowerCase() && (!r.commit?.oid || r.commit.oid === pr.headRefOid));
  }

  async function finish(card, s, how) {
    await moveTo(card, L.done);
    await say(card, how);
    for (const t of [s.builder, s.verifier]) if (t) await act(`settle ${t}`, () => t3.settle(t));
    s.doneAt = now(); enter(s, "done");
  }

  async function prClosed(card, s, pr) {
    if (pr.state === "MERGED") { await finish(card, s, `PR merged: ${s.pr}.`); return true; }
    if (pr.state === "CLOSED") { await say(card, `PR closed without merge: ${s.pr}. Stopping.`); enter(s, "stopped"); return true; }
    return false;
  }

  async function mergeIfGreen(card, s, pr) {
    const rc = rcOf(s);
    if (!autoMergeAllowed(s.repo, rc) || pr.isDraft || pr.headRefOid !== s.verifiedHead) return false;
    const checks = await gh.allChecks(s.pr);
    if (ciState(checks) !== "pass" || (rc.mergeGate && !checks.some((c) => c.name === rc.mergeGate && c.bucket === "pass"))) return false;
    await act(`MERGE ${s.pr} @ ${short(pr.headRefOid)}`, () => gh.merge(s.pr, pr.headRefOid, "--merge"));
    await finish(card, s, `Verifier PASS and every check green. Merged ${s.pr} at ${short(pr.headRefOid)} (merge commit).`);
    return true;
  }

  // After a verifier PASS (or Sergio dropping every open finding on the reviewed head): merge gate or approval.
  async function passed(card, s) {
      const pr = await gh.pr(s.pr);
      if (await prClosed(card, s, pr)) return;
      if (!(await prGuard(card, s, pr))) return;
      if (pr.headRefOid !== s.verifiedHead) return reverify(card, s, `Head moved after verification (${short(s.verifiedHead)} -> ${short(pr.headRefOid)})`);
      const rc = rcOf(s);
      // Step 8: a PR into a feature branch merges once reviewed and green, whatever the repo's level; the base is still guarded by
      // the promote PR, which goes through the repo's own gate after Sergio approved the feature on his Mac.
      if (s.base && s.base.startsWith("feature/")) {
        const c = ciState(await (gh.allChecks || gh.checks)(s.pr));
        if (c === "pass" || c === "none") {
          await act(`MERGE ${s.pr} @ ${short(pr.headRefOid)} into ${s.base}`, () => gh.merge(s.pr, pr.headRefOid, "--merge"));
          return finish(card, s, `Verifier PASS. Merged ${s.pr} into ${s.base} at ${short(pr.headRefOid)} (merge commit).`);
        }
      }
      const risk = scoreRisk(pr, rc, cfg, s.repo);
      s.level = risk.level;
      const g = await riskHook.gateAndMerge(card, s, pr);
      if (g.merged) return finish(card, s, g.cardText);
      if (g.waiting) return;
      await moveTo(card, L.needsSergio);
      await say(card, `Sergio ask: approve to ship. Verifier PASS on ${short(pr.headRefOid)}; all checks: ${ciState(await (gh.allChecks || gh.checks)(s.pr))}. Level ${risk.level}${risk.reasons.length ? ` (${risk.reasons.join("; ")})` : ""}.\nTo ship: merge ${s.pr} yourself on GitHub. I close the card when it merges. If the head changes first, I re-verify.${g.askSuffix || ""}`);
      s.askAt = now(); s.head = pr.headRefOid; enter(s, "approval");
  }

  const steps = {
    async ci(card, s) { await prClosed(card, s, await gh.pr(s.pr)); },
    async verifying(card, s) { await passed(card, s); },
    async building() {},
    async asking(card, s) {
      if (s.wait && await checkMerge(card, s)) return;
      const watch = s.resume?.baseWatch;
      if (watch) {
        const pr = await gh.pr(watch);
        if (pr.state === "MERGED") return finish(card, s, `PR merged: ${watch} (into ${pr.baseRefName}). Merged outside the dispatcher; closing the card.`);
      }
    },
    async waiting(card, s) {
      const w = s.wait;
      if (ownMerge(s, w)) return askMerge(card, s); // a wait parked before step 13c, or by step 13b
      if (now() - (w.checkedAt || 0) < (cfg.waitCheckMinutes ?? 30) * 60e3) return;
      w.checkedAt = now();
      if (await waitMet(w)) {
        if (w.own && s.promote) { s.pr = s.pr || w.pr; delete s.wait; return finish(card, s, `${w.pr} merged by Sergio.`); }
        if (w.needs === "mergeable") {
          await sendTaskBuilder(card, s, `send answer ${s.shortLink}`, prompts.answer, { answer: `The conflicts are resolved: ${w.pr} is mergeable now. Continue the card: report the PR and end with the RESULT line as usual.`, who: "the dispatcher" });
          delete s.wait; s.blocked = 0;
          enter(s, "building"); await moveTo(card, L.building);
          return say(card, `${w.pr} is mergeable; builder resumed.`);
        }
        await sendTaskBuilder(card, s, `send answer ${s.shortLink}`, prompts.answer, { answer: `The dependency is met: ${w.pr} is ${w.needs === "approved" ? `approved by ${w.by}` : "merged"}. Continue the card from where you stopped.`, who: "the dispatcher" });
        delete s.wait; s.blocked = 0;
        enter(s, "building"); await moveTo(card, L.building);
        return say(card, `Dependency met (${w.pr}); builder resumed.`);
      }
      if (!w.own && !w.nudged && businessDaysBetween(w.since, now()) >= (cfg.staleWaitBusinessDays ?? 3)) {
        w.nudged = true;
        return needSergio(card, s, `Still waiting after ${cfg.staleWaitBusinessDays ?? 3} business days: ${w.pr} is not ${w.needs === "approved" ? `approved by ${w.by}` : "merged"}. Nudge them? Reply anything and I keep waiting.`, { to: "waiting" });
      }
    },

    async approval(card, s) {
      const pr = await gh.pr(s.pr);
      if (await prClosed(card, s, pr)) return;
      if (pr.headRefOid !== s.head) return reverify(card, s, `Head changed to ${short(pr.headRefOid)} while waiting for approval`);
      { const g = await riskHook.gateAndMerge(card, s, pr); if (g.merged) return finish(card, s, g.cardText); }
    },
  };

  async function tick() {
    const cards = (await trello.lists()).flatMap(list => list.cards);
    for (const card of cards) {
      const s = state.cards[card.id];
      await steps[s.phase]?.(card, s);
    }
  }
  return { tick };
}
