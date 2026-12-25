// Reduced from the dispatcher engine. Keep the patch anchors verbatim.
const repoOf = (desc) => /^Repo:\s*([\w.-]+\/[\w.-]+)/m.exec(desc)?.[1];
const fill = (template, vars) => template.replace(/\{\{(\w+)\}\}/g, (_, key) => vars[key] ?? "");
const short = (s) => (s || "").slice(0, 7);
const stageOf = (desc) => /^Stage: (\w+)/m.exec(desc)?.[1];
const parseResult = (reply) => {
  const url = /^RESULT: PR (\S+)/m.exec(reply)?.[1];
  if (url) return { kind: "pr", url };
  if (reply.includes("RESULT: STAGE READY")) return { kind: "none" };
  const blocked = /^RESULT: BLOCKED ([a-z-]+): (.*)$/m.exec(reply);
  if (blocked) return { kind: "blocked", reason: blocked[1], text: blocked[2] };
  return { kind: "none" };
};
const parseVerdict = (reply) => ({ kind: reply.includes("FAIL") ? "fail" : "pass", findings: "Fix the test." });

export function makeEngine(ctx) {
  const { trello, t3, gh, cfg, state, prompts, log } = ctx;
  const now = ctx.now || (() => Date.now());
  const save = ctx.save || (() => {});
  const dry = !!cfg.dryRun;
  const L = cfg.lists;
  const businessOf = () => "example";
  const freeze = () => ({});
  const cardRc = (cfg, repo) => cfg.repos[repo];
  const rcOf = (s) => cardRc(cfg, s.repo);
  const providers = { pick: () => ({ provider: "builder" }), reviewer: async () => ({ provider: "verifier" }) };
  const baseOf = () => null, promoteOf = () => null, topicOf = () => "Example";
  const existingPr = () => null, vaultLine = () => "", graphifyBuild = () => "", graphifyVerify = () => "";
  const approvedPinsFor = async () => [];
  const withRules = (_, prompt) => prompt;
  const act = async (_, fn) => { if (!dry) return fn(); };
  const say = (card, text) => act("comment", () => trello.comment(card.id, `Dispatcher | ${text}`));
  const moveTo = async (card, list) => { if (!dry) card.list = list; };
  const enter = (s, phase) => { s.phase = phase; s.phaseAt = now(); s.nudges = 0; };
  const needSergio = async (card, s, ask) => { enter(s, "asking"); await say(card, ask); };
  const blocked = async (_, s, reason, text) => { s.blockedOn = `${reason}: ${text}`; enter(s, "waiting"); };
  const stageReady = (reply) => reply.includes("RESULT: STAGE READY");
  const cardNote = () => "";
  const prRepo = (url) => new URL(url).pathname.split("/").slice(1, 3).join("/");
  const graphifyOn = () => false, conv = () => false;
  const threadTrouble = async () => false, threadFinished = (st) => st.state === "idle";
  const aged = () => {};
  const prClosed = async () => false, prGuard = async () => true;
  const ciState = (checks) => checks, decisionsOf = async () => "";
  const recoveryEnabled = () => false;
  const passed = async (_, s) => enter(s, "approval");

  const worktreeOf = (rc, sl) => `${rc.localPath || ""}-dsp-${sl}`;
  async function startCard(card) {
    const repo = repoOf(card.desc), business = businessOf(card.name), settings = freeze(cfg, repo, business), rc = cardRc(cfg, repo, settings), builder = providers.pick("builder", rc);
    if (!builder) return; // every provider ran out: the card stays in Ready
    const stage = stageOf(card.desc), feature = baseOf(card.desc), promote = promoteOf(card.desc), base = feature || rc.baseBranch;
    const worktree = worktreeOf(rc, card.shortLink);
    const baseNote = feature ? `\nThis card's pull request goes into the feature branch \`${feature}\`, not \`${rc.baseBranch}\`: build on it and open the PR with \`--base ${feature}\`. If \`origin/${feature}\` does not exist yet, create it first from the base: \`git -C ${rc.localPath || ""} fetch origin && git -C ${rc.localPath || ""} push origin origin/${rc.baseBranch}:refs/heads/${feature}\`.\n` : "";
    const promoteNote = promote ? `\nThis card promotes \`${promote}\` into \`${rc.baseBranch}\`: change no code. Open one PR from \`${promote}\` with \`gh pr create --repo ${repo} --base ${rc.baseBranch} --head ${promote}\`, with the feature's cards listed in its body, and report it. If the branch holds nothing that is not in \`${rc.baseBranch}\`, end with \`RESULT: BLOCKED spec-gap: nothing to promote\`. If the PR conflicts with \`${rc.baseBranch}\`, change nothing (no merge, no rebase) and end with \`RESULT: BLOCKED dependency: <PR url> conflicts with ${rc.baseBranch}\`: the dispatcher has the conflicts resolved on the feature branch by another card.\n` : "";
    const pins = stage === "prod" ? await approvedPinsFor(card.desc) : [];
    if (pins === null) return; // GitHub could not be read: the card stays in Ready
    const prompt = stage
      ? withRules(rc, fill(prompts.stage, { card_url: card.shortUrl, card_title: card.name, card_desc: card.desc, stage, feature: topicOf(card.desc), local_path: rc.localPath || "", card_id: card.shortLink,
        approved_pins: stage === "prod" ? (pins.join("\n") || "none found: end with RESULT: BLOCKED decision: no approved pins") : "not needed for this stage", step8: vaultLine(business) }))
      : withRules(rc, fill(prompts.builder, { card_url: card.shortUrl, card_title: card.name, card_desc: card.desc, repo, base, local_path: rc.localPath || "", card_id: card.shortLink,
        existing_pr: existingPr(card.desc) ? fill(prompts.existingPr, { pr_url: existingPr(card.desc), local_path: rc.localPath || "", card_id: card.shortLink }) : "",
        step8: baseNote + promoteNote + vaultLine(business) + graphifyBuild(worktree, !!cfg.graphify && rc.graphify) }));
    const args = { project: rc.t3Project, worktree: rc.worktree === undefined ? rc.baseBranch : rc.worktree, title: `DSP ${card.shortLink} ${stage ? "stage" : "build"}`, ...builder, prompt };
    if (dry) { log({ act: `start builder ${card.shortLink} on ${repo}`, dry }); return; }
    // Record the start before launching, so a crash or timeout can never launch a second builder for the same card.
    const s = state.cards[card.id] = { shortLink: card.shortLink, business, repo, startedAt: now(), sendBacks: 0, blocked: 0, ciFixes: 0, ...(providers.on ? { authors: [builder.provider] } : {}),
      ...(feature ? { base: feature } : {}), ...(stage ? { stage } : {}), ...(stage === "prod" ? { givenPins: pins } : {}), ...(promote ? { promote } : {}), ...(cfg.graphify && rc.graphify && !stage ? { worktree } : {}), settings };
    enter(s, "starting"); save();
    let tid;
    try { tid = await act(`start builder ${card.shortLink} on ${repo}`, () => t3.start(args)); }
    catch (e) { return needSergio(card, s, `Could not start the builder: ${e.message.slice(0, 300)}. Check T3 for an orphan "DSP ${card.shortLink} build" thread, then reply "retry".`, { to: "starting" }); }
    s.builder = tid; enter(s, "building"); save();
    await moveTo(card, L.building);
    await say(card, `Builder started: T3 thread ${tid} (${builder.model || "default model"}).`);
  }

  const steps = {
    async starting(card, s) {
      // Only reached after a crash between recording the start and getting a thread id.
      return needSergio(card, s, `The dispatcher stopped while starting this card. Check T3 for an orphan "DSP ${s.shortLink} build" thread, then reply "retry".`, { to: "starting" });
    },

    async building(card, s) {
      const st = await t3.status(s.builder);
      if (await threadTrouble(card, s, s.builder, st, "Builder")) return;
      if (!threadFinished(st, s.phaseAt)) return aged(card, s);
      const reply = await t3.read(s.builder);
      const note = cardNote(reply);
      if (note) await act(`comment ${card.shortLink}: builder note`, () => trello.comment(card.id, `Builder | ${note.slice(0, 3000)}`));
      if (s.stage && stageReady(reply)) {
        // Step 13: a prod note pinning other commits than it was given never reaches his approval as if nothing happened.
        if (s.stage === "prod" && (s.givenPins || []).length && !samePins(pinnedIn(note || ""), s.givenPins)) return pinsDiffer(card, s, pinnedIn(note || ""), false);
        await moveTo(card, L.needsSergio);
        const what = topicOf(card.desc) || "this feature";
        await say(card, s.stage === "prod"
          ? `Sergio ask: Approve the prod stage of ${what}? Test and approve it in Cherry Flow ▸ Deliverables: the note above has the link, steps, pins and evidence, and the approval there records which commits you approved. A bare \`approve\` on this card is not taken for prod; \`reject: <what is wrong>\` is.`
          : `Sergio ask: Approve the ${s.stage} stage of ${what}? Test and approve it in Cherry Flow ▸ Deliverables: the note above has the link, steps, pins and evidence.\nOr reply \`approve\` or \`reject: <what is wrong>\` here.`);
        s.resume = { to: "stage" }; s.askAt = now(); enter(s, "asking");
        return;
      }
      const r = parseResult(reply);
      if (s.stage === "prod" && r.kind === "blocked" && (wouldShip(reply).length || /pins?\b[^\n]*\bdiffer/i.test(r.text || ""))) return pinsDiffer(card, s, wouldShip(reply), true);
      if (s.stage && r.kind === "pr") return needSergio(card, s, `A stage card opens no PR, but the stage agent reported ${r.url}. Reply anything to run the stage again.`);
      if (r.kind === "pr" && graphifyOn(s) && s.worktree) {
        const ok = exists(`${s.worktree}/graphify-out/.cherry-graphify.json`);
        log({ card: s.shortLink, graphify: ok ? "ok" : "missing" });
        if (!ok && !s.graphifyNudged) {
          s.graphifyNudged = true; s.phaseAt = now();
          return act(`nudge graphify ${s.shortLink}`, () => t3.send(s.builder, fill(prompts.nudgeGraphify || "", { script: cfg.graphify.script, worktree: s.worktree })));
        }
      }
      if (r.kind === "pr") {
        s.pr = r.url;
        if (prRepo(s.pr) !== s.repo.toLowerCase()) return needSergio(card, s, `Builder reported ${s.pr}, which is not in ${s.repo}. Not reviewing or merging it.`);
        if (conv(s) && (await convergeReturn(card, s, reply))) return;
        enter(s, "ci");
        await moveTo(card, L.verifying);
        return say(card, `PR ready: ${r.url}. Waiting for required CI.`);
      }
      // Step 13b: a promote PR that conflicts with the base gets a card that merges the base into the feature branch.
      if (s.promote && r.kind === "blocked" && /conflict/i.test(r.text || "")) return mergeBase(card, s, r.text);
      if (r.kind === "blocked") return blocked(card, s, r.reason, r.text);
      if (r.kind === "question") return decide(card, s, `Builder asks: ${r.text}`, { to: "building" });
      if (s.nudges >= 1) return blocked(card, s, "no-result", "builder ended twice without a RESULT line");
      s.nudges = (s.nudges || 0) + 1; s.phaseAt = now();
      return act(`nudge builder ${s.shortLink}`, () => t3.send(s.builder, prompts.nudge));
    },

    async ci(card, s) {
      const pr = await gh.pr(s.pr);
      if (await prClosed(card, s, pr)) return;
      if (!(await prGuard(card, s, pr))) return;
      s.head = pr.headRefOid;
      const rc = rcOf(s);
      const c = ciState(await gh.checks(s.pr));
      if (c === "pass" || (c === "none" && rc.requireCi === false)) {
        const reviewer = await providers.reviewer(s, rc);
        if (!reviewer) { if (!s.reviewerNoted) { s.reviewerNoted = true; await say(card, "The review waits: every provider that did not write this code ran out of usage. It starts by itself after a reset."); } s.phaseAt = now(); return; }
        s.reviewerNoted = false;
        const decisions = await decisionsOf(card);
        const vars = { card_url: card.shortUrl, card_title: card.name, card_desc: card.desc, pr_url: s.pr, head: s.head, repo: s.repo, base: s.base || rc.baseBranch, local_path: rc.localPath || "", card_id: s.shortLink, decisions, repo_rules: rc.verifierRules || "none",
          step8: vaultLine(s.business) + graphifyVerify(`${rc.localPath || ""}-verify-${s.shortLink}`, graphifyOn(s)) };
        const prev = s.verifiedHead, recheck = rc.converge && (s.ledger || []).length > 0, confirm = recheck && (!!s.confirm || prev === s.head);
        const prompt = !rc.converge ? fill(prompts.verifier, vars)
          : !recheck ? fill(prompts.verifier, vars) + ONE_PASS
          : fill(prompts.verifierRecheck, { ...vars, prev_head: prev || "unknown", ledger: ledgerForReviewer(s), replies: s.replies || "none", sergio: s.sergioAnswer || "none",
            scope: confirm ? `The head did not change since the last review (${short(prev)}): no new findings are allowed. FAIL only if an earlier finding above is still OPEN; put anything else under Follow-ups.`
              : `New findings are allowed only for defects in lines changed between ${prev} and ${s.head} (\`git diff ${prev}..${s.head}\`). Anything you notice elsewhere goes under Follow-ups, even if it is real.` });
        const tid = await act(`start verifier ${s.shortLink}`, () => t3.start({
          project: rc.t3Project, worktree: rc.worktree === undefined ? rc.baseBranch : rc.worktree, title: `DSP ${s.shortLink} verify`, ...reviewer, prompt,
        }));
        if (!tid) return;
        s.verifier = tid; s.verifiedHead = s.head; if (rc.converge) { s.confirmRun = confirm; s.confirm = false; } enter(s, "verifying");
        return say(card, `${c === "pass" ? "Required CI green" : "No required CI check"} on ${short(s.head)}. Verifier started: T3 thread ${tid} (${reviewer.model || "default model"}).`);
      }
      if (c === "fail") {
        if ((s.ciFixes || 0) >= cfg.maxCiFixes) {
          // CI stuck: the decider reruns, re-scopes, discards or gives one last fix (2026-12-03). Sergio only after that.
          if (s.ciAction === "rerun") return toBacklog(card, s, `CI still red on ${s.pr} after a rerun of the failed jobs: treated as a broken check, not this card. Parked in Backlog; move it back to Ready when the check is fixed.`);
          if (rc.decider && !s.ciAction) return decide(card, s, `CI still red after ${cfg.maxCiFixes} fix rounds on ${s.pr}.`, { to: "building", ci: true }, "ci-stuck");
          return needSergio(card, s, `CI still red after ${cfg.maxCiFixes} fix rounds and a decider round on ${s.pr}.`);
        }
        await act(`ci fix ${s.shortLink}`, () => t3.send(s.builder, fill(prompts.ciFix, { pr_url: s.pr, head: s.head })));
        s.ciFixes = (s.ciFixes || 0) + 1;
        enter(s, "building"); await moveTo(card, L.building);
        return say(card, `Required CI red on ${short(s.head)}; sent back to builder (fix ${s.ciFixes}/${cfg.maxCiFixes}).`);
      }
      if (now() - s.phaseAt > cfg.ciWaitMinutes * 60e3) return needSergio(card, s, `No green required CI on ${s.pr} after ${cfg.ciWaitMinutes} min (state: ${c}).`, { to: "ci" });
    },

    async verifying(card, s) {
      const pr0 = await gh.pr(s.pr);
      if (await prClosed(card, s, pr0)) return;
      const st = await t3.status(s.verifier);
      if (await threadTrouble(card, s, s.verifier, st, "Verifier")) return;
      if (!threadFinished(st, s.phaseAt)) return aged(card, s);
      const full = await t3.read(s.verifier), v = parseVerdict(full);
      const retry = !dry && recoveryEnabled(cfg.fallback, s.repo) && verdictRetryPrompt(v.kind, s, pr0.headRefOid);
      if (retry) {
        s.verdictRetried = s.verifier;
        enter(s, "verifying");
        save(); // A timed-out send may already have reached T3.
        await act(`request corrected verdict for ${s.shortLink}`, () => t3.send(s.verifier, retry));
        return;
      }
      await act(`settle verifier ${s.verifier}`, () => t3.settle(s.verifier));
      if (v.kind === "fail" && conv(s)) return convergeFail(card, s, v, full);
      if (v.kind === "fail") {
        if ((s.sendBacks || 0) >= cfg.maxSendBacks) {
          const ask = `Verifier failed it ${s.sendBacks + 1} times. Decide what the builder should do in one last round, or escalate.`;
          if (!s.extraRoundUsed) { s.extraRoundUsed = true; return decide(card, s, ask, { to: "building", extraRound: true }, "stuck", v.findings.slice(0, 4000)); }
          return needSergio(card, s, `Verifier failed it ${s.sendBacks + 1} times, after a decider round. Latest findings:\n${v.findings.slice(0, 1500)}`);
        }
        await act(`send findings ${s.shortLink}`, () => t3.send(s.builder, fill(prompts.findings, { findings: v.findings, pr_url: s.pr })));
        s.sendBacks = (s.sendBacks || 0) + 1;
        enter(s, "building"); await moveTo(card, L.building);
        return say(card, `Verifier: FAIL (send-back ${s.sendBacks}/${cfg.maxSendBacks}). Findings sent to builder:\n${v.findings.slice(0, 1200)}`);
      }
      if (v.kind !== "pass") return needSergio(card, s, `Verifier gave ${v.kind === "ambiguous" ? "more than one VERDICT line" : "no VERDICT line"} (thread ${s.verifier}). Reply anything to re-run verification.`, { to: "ci" });

      if (conv(s)) {
        s.lastVerdict = "pass"; s.reviews = (s.reviews || 0) + 1;
        for (const f of s.ledger || []) if (live(f)) f.status = "fixed";
        keepFollowups(s, parseRecheck(v.findings).followups);
        await postFollowups(card, s);
      }
      return passed(card, s);
    },

  };

  async function tick(card) {
    const s = state.cards[card.id];
    if (s) {
      try { if (!(await pi34Gate(card, s, cards)) && !(await override(card, s))) await steps[s.phase](card, s); s.errors = 0; }
      catch (error) { throw error; }
    } else await startCard(card);
  }
  const cards = {};
  const pi34Gate = async () => false, override = async () => false;
  steps.approval = steps.asking = async () => {};
  return { tick, steps };
}
