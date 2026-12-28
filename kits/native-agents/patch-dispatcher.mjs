import { createHash } from "node:crypto";
import { constants, copyFileSync, readFileSync, renameSync, rmSync, statSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { fileURLToPath } from "node:url";

// Adapters an earlier kit installed. Such a file is replaced; any other is left alone.
const previousAdapterHashes = [
  "308c430c97d0347b55416e45a43cf03ecade6718bd81caebaae22ff1cf66c853",
  "3b1863ebe2bfc7a9b88b1bbf07e0fd8d8a2ac669455b4eeeb7d3aae51e470608",
];

const dispatcher = [
  ['import { makeEngine } from "./lib/engine.mjs";',
    'import { makeEngine } from "./lib/engine.mjs";\nimport { agentCli, routedAgents } from "./lib/agents.mjs";'],
  ["t3: t3Cli({ t3ctl: cfg.t3ctl })",
    "t3: routedAgents({ native: agentCli(), legacy: t3Cli({ t3ctl: cfg.t3ctl }) })"],
  ['    if (rc.builder.provider === rc.verifier.provider) throw new Error(`${r}: builder and verifier must use different providers`);',
    '    // The reviewer selector enforces independence when multiple providers can review.'],
];

const overrides = [
  // The number set in Settings, for a project Add project… registered: up to 20, as for the projects in config.json.
  ["    if (own(out.fromFile.addedBusinesses, b) && !isAddedWip(v)) return warn(`wip.${b}: an added business's WIP must be 1 to 5; ignored`);",
    "    if (own(out.fromFile.addedBusinesses, b) && !(v >= 1 && v <= 20)) return warn(`wip.${b}: an added business's WIP must be 1 to 20; ignored`);"],
  ["  const out = structuredClone(cfg);",
    "  const out = structuredClone(cfg);\n  if (Array.isArray(o.connectedProviders) && o.connectedProviders.length === 1 && PROVIDERS.includes(o.connectedProviders[0])) {\n    out.soleProvider = o.connectedProviders[0];\n  }"],
  ["    if (g.builder && g.verifier && g.builder.provider === g.verifier.provider) { warn(`models: builder and verifier would both be ${g.builder.provider}; their picks are ignored`); delete g.builder; delete g.verifier; }",
    "    if (g.builder && g.verifier && g.builder.provider === g.verifier.provider && g.builder.provider !== out.soleProvider) { warn(`models: builder and verifier would both be ${g.builder.provider}; their picks are ignored`); delete g.builder; delete g.verifier; }"],
  ["    if (rc.builder && rc.verifier && rc.builder.provider === rc.verifier.provider) {",
    "    if (rc.builder && rc.verifier && rc.builder.provider === rc.verifier.provider && rc.builder.provider !== out.soleProvider) {"],
  ["  if (r.builder.provider === r.verifier.provider) return `builder and verifier are both ${r.builder.provider}`;",
    "  if (r.builder.provider === r.verifier.provider && r.builder.provider !== out.soleProvider) return `builder and verifier are both ${r.builder.provider}`;"],
  ["  for (const layers of tries) { b = pickOf(\"builder\", layers); v = pickOf(\"verifier\", layers); used = layers; if (!(b[0] && v[0] && b[0].provider === v[0].provider)) break; }",
    "  for (const layers of tries) { b = pickOf(\"builder\", layers); v = pickOf(\"verifier\", layers); used = layers; if (!(b[0] && v[0] && b[0].provider === v[0].provider && b[0].provider !== cfg.soleProvider)) break; }"],
  ["  if (rc.builder && rc.verifier && rc.builder.provider === rc.verifier.provider) { rc.builder = base[repo].builder; rc.verifier = base[repo].verifier; }",
    "  if (rc.builder && rc.verifier && rc.builder.provider === rc.verifier.provider && rc.builder.provider !== cfg.soleProvider) { rc.builder = base[repo].builder; rc.verifier = base[repo].verifier; }"],
];

const providers = [
  [`  const choices = (role, rc) => [rc[role], ...((rc.fallbacks || fb)?.[role] || [])].filter((c, i, a) => a.findIndex((x) => x.provider === c.provider) === i);`,
    `  function choices(role, rc) {
    if (!rc[role]) return [];
    const picks = [rc[role], ...((rc.fallbacks || fb)?.[role] || [])];
    if (!cfg.soleProvider) return independentReviewers(picks, []);
    const provider = cfg.soleProvider;
    const selected = picks.find((pick) => pick.provider === provider) || cfg.globalModels?.[role];
    return [selected?.provider === provider ? selected : { provider, model: "default" }];
  }`],
  ["  const isOut = (p) => (state.depleted?.[p] || 0) > now();", `  let reported = new Map();
  async function refreshLimits() {
    const limits = await t3.limits();
    const deadlines = new Map();
    for (const { provider, resetAt } of limits) {
      const until = Date.parse(resetAt);
      if (provider && Number.isFinite(until)) deadlines.set(provider, Math.max(deadlines.get(provider) || 0, until));
    }
    reported = deadlines;
  }
  const deadline = (p) => Math.max(state.depleted?.[p] || 0, reported.get(p) || 0);
  const isOut = (p) => deadline(p) > now();
  function allOutUntil(picks) {
    const deadlines = picks.map(({ provider }) => deadline(provider));
    const first = Math.min(...deadlines);
    return deadlines.length && first > now() ? first : null;
  }
  const quotaUntil = (role, rc) => allOutUntil(choices(role, rc));`],
  [`  // A provider never reviews code it wrote. A card that was never switched keeps the repo's reviewer while that one can work.
  const reviewChoices = (s, rc, excluded) => independentReviewers(
    choices("verifier", rc), excluded, recoveryEnabled(fb, s.repo) ? cfg.configJson?.fallback?.verifier || [] : [],
  );
  async function reviewer(s, rc) {
    if (!fb || (!s.authors && !isOut(rc.verifier.provider))) return rc.verifier;
    return reviewChoices(s, rc, await authors(s)).find((c) => !isOut(c.provider)) || null;
  }`, `  function reviewChoices(s, rc, excluded) {
    const picks = independentReviewers(
      choices("verifier", rc), [], recoveryEnabled(fb, s.repo) ? cfg.configJson?.fallback?.verifier || [] : [],
    );
    const eligible = cfg.soleProvider ? picks.filter(({ provider }) => provider === cfg.soleProvider) : picks;
    return eligible.length === 1 ? eligible : independentReviewers(eligible, excluded);
  }
  async function eligibleReviewers(s, rc) {
    const picks = reviewChoices(s, rc, []);
    return picks.length <= 1 ? picks : independentReviewers(picks, await authors(s));
  }
  async function reviewer(s, rc) {
    return (await eligibleReviewers(s, rc)).find((c) => !isOut(c.provider)) || null;
  }
  async function reviewQuotaUntil(s, rc) {
    return allOutUntil(await eligibleReviewers(s, rc));
  }`],
  ["return { on: !!fb, isOut, pick, ranOut, mark, soon, authors, reviewer, nextBuilder, hasIndependentReviewer };",
    "return { on: !!fb, isOut, pick, ranOut, mark, soon, authors, reviewer, nextBuilder, hasIndependentReviewer, refreshLimits, quotaUntil, reviewQuotaUntil };"],
];

const engine = [
  ["  async function startCard(card) {", `  async function waitForQuota(card, role, until) {
    if (until == null || dry) return;
    const waits = state.quotaWaits ??= {};
    if (Object.hasOwn(waits[card.id] ?? {}, role)) return;
    await say(card, \`Waiting for quota until \${new Date(until).toISOString()}\`);
    (waits[card.id] ??= {})[role] = until;
  }

  function clearQuotaWait(card, role) {
    const waits = state.quotaWaits;
    if (!waits?.[card.id]) return;
    delete waits[card.id][role];
    if (Object.keys(waits[card.id]).length === 0) delete waits[card.id];
  }

  async function startCard(card) {`],
  ["    if (!builder) return; // every provider ran out: the card stays in Ready",
    `    if (!builder) return waitForQuota(card, "builder", providers.quotaUntil("builder", rc));
    clearQuotaWait(card, "builder");`],
  ['title: `DSP ${card.shortLink} ${stage ? "stage" : "build"}`, ...builder, prompt };',
    'title: `DSP ${card.shortLink} ${stage ? "stage" : "build"}`, ...builder, prompt,\n      workspaceProject: business, clone: round.clone, card: card.shortLink, role: "builder", access: "full" };'],
  ["    await riskHook.tick(state.cards);", `    await riskHook.tick(state.cards);
    if (!dry) {
      try { await providers.refreshLimits(); }
      catch (error) { log({ warn: \`agent limits: \${error.message}\` }); }
    }`],
];

const additionalEngine = [
  ['    await act(action, () => t3.send(s.builder, checkout + prompt));',
    '    await act(action, () => t3.send(s.builder, checkout + prompt, { cwd: s.cloneBuilder ? s.clone?.path : undefined }));'],
  ['  async function decide(card, s, ask, resume, kind = "question", findings = "") {\n    const rc = rcOf(s), who = rc.decider && (providers.pick("decider", rc) || rc.decider);',
    '  async function decide(card, s, ask, resume, kind = "question", findings = "") {\n    const rc = rcOf(s);'],
  ['    const decisions = await decisionsOf(card);\n    const tid = await act(`start decider ${s.shortLink}`,',
    `    const who = providers.pick("decider", rc);
    if (!who) {
      s.quotaDecision = { ask, resume, kind, findings };
      return waitForQuota(card, "decider", providers.quotaUntil("decider", rc));
    }
    clearQuotaWait(card, "decider");
    delete s.quotaDecision;
    const decisions = await decisionsOf(card);
    const tid = await act(\`start decider \${s.shortLink}\`,`],
  ['title: `DSP ${s.shortLink} decide`, provider:', 'title: `DSP ${s.shortLink} decide`,\n      workspaceProject: s.business, clone: s.clone, card: s.shortLink, role: "decider", provider:'],
  ['    const who = providers.pick("decider", rc) || rc.decider;\n    const decisions = await decisionsOf(c);',
    '    const who = providers.pick("decider", rc);\n    if (!who) return waitForQuota(c, "decider", providers.quotaUntil("decider", rc));\n    clearQuotaWait(c, "decider");\n    const decisions = await decisionsOf(c);'],
  ['title: `DSP ${c.shortLink} groom`, provider:', 'title: `DSP ${c.shortLink} groom`,\n      workspaceProject: businessOf(c.name), card: c.shortLink, role: "decider", provider:'],
  ['t3.start(s.cloneBuilder ? { ...args, worktree: null } : args)',
    't3.start({ ...args, ...(s.cloneBuilder ? { worktree: null } : {}),\n        workspaceProject: s.business, clone: s.clone, card: s.shortLink, role: "builder", access: "full" })'],
  [`        if (!reviewer) { if (!s.reviewerNoted) { s.reviewerNoted = true; await say(card, "The review waits: every provider that did not write this code ran out of usage. It starts by itself after a reset."); } s.phaseAt = now(); return; }
        s.reviewerNoted = false;`, `        if (!reviewer) {
          const until = await providers.reviewQuotaUntil(s, rc);
          if (until != null) await waitForQuota(card, "verifier", until);
          else if (!s.reviewerNoted) {
            s.reviewerNoted = true;
            await say(card, "The review waits for an independent provider.");
          }
          s.phaseAt = now();
          return;
        }
        clearQuotaWait(card, "verifier");
        s.reviewerNoted = false;`],
  ['title: `DSP ${s.shortLink} verify`, ...reviewer, prompt,',
    'title: `DSP ${s.shortLink} verify`, ...reviewer, prompt,\n          workspaceProject: s.business, clone: s.clone, card: s.shortLink, role: "verifier", access: "full",'],
  ['title: `DSP ${s.shortLink} verify`,\n        provider: provider',
    'title: `DSP ${s.shortLink} verify`,\n        workspaceProject: s.business, clone: s.clone, card: s.shortLink, role: "verifier", access: "full",\n        provider: provider'],
  ['        } else if (!(await pi34Gate(card, s, cards)) && !(await override(card, s))) await steps[s.phase](card, s);',
    `        } else if (!(await pi34Gate(card, s, cards)) && !(await override(card, s))) {
          if (s.quotaDecision) {
            const { ask, resume, kind, findings } = s.quotaDecision;
            await decide(card, s, ask, resume, kind, findings);
          } else await steps[s.phase](card, s);
        }`],
  ['    for (const l of lists) for (const c of l.cards || []) cards[c.id] = { ...c, list: l.name };',
    `    for (const l of lists) for (const c of l.cards || []) cards[c.id] = { ...c, list: l.name };
    for (const id of Object.keys(state.quotaWaits || {})) {
      if (!cards[id] || [L.done, L.discarded].includes(cards[id].list)) delete state.quotaWaits[id];
    }`],
  ['Builder started: T3 thread ${tid}', 'Builder started: thread ${tid}'],
  ['Verifier started: T3 thread ${tid}', 'Verifier started: thread ${tid}'],
];

// A verifier or decider session that CherryAgent no longer has is replaced once per step (CF-597).
export const lostSessionEngine = [
  ["  async function threadTrouble(card, s, tid, st, role) {", `  // A verifier or decider session that CherryAgent no longer has (lost in a power cut) is replaced once per step. A step
  // is a commit and a review round; its one swap record is saved before the new session starts, so a restart never
  // opens a second one. A replacement that is lost too fails as before.
  const stepOf = (s, role) => ({ commit: (role === "verifier" ? s.verifiedHead : null) || s.head || null, round: s.reviews || 0 });

  // The swap record of this step. A record of another commit or round is removed: that step gets its own swap.
  function swapOf(s, role, step = stepOf(s, role)) {
    const swap = s.sessionSwaps?.[role];
    if (!swap) return null;
    if (swap.commit === step.commit && swap.round === step.round) return swap;
    delete s.sessionSwaps[role];
    return null;
  }

  async function liveSession(card, s, role, thread) {
    try { return await t3.status(thread); }
    catch (error) {
      if (dry || !/\\bagent session not found\\b/i.test(error.message)) throw error;
      const d = s.decision, step = stepOf(s, role), swap = swapOf(s, role, step);
      if (swap?.oldSessionId === thread && swap.starting) {
        await replacementInterrupted(card, s, role, role === "decider" ? d?.resume : { to: "ci" });
        return null;
      }
      if (swap || (role === "decider" && !d)) throw error; // this step had its replacement
      (s.sessionSwaps ??= {})[role] = { step: role, ...step, oldSessionId: thread, newSessionId: null, ...(role === "decider" ? { ask: d.ask } : {}) };
      log({ card: s.shortLink, note: \`\${role} session not found; replacing it\`, role, lost: thread, commit: step.commit, round: step.round });
      save();
      if (role === "decider") {
        await decide(card, s, d.ask, d.resume, d.kind, d.findings || "");
        return null;
      }
      const launch = s.verifierStart?.thread === thread ? s.verifierStart : null;
      if (launch) {
        const tid = await act(\`restart verifier \${s.shortLink}\`, () => replacementLaunch(s, "verifier") && t3.start(launch.args));
        if (!tid) return null;
        replacedSession(s, "verifier", tid);
        s.verifier = tid;
        s.verifierStart = { thread: tid, args: launch.args, ...step };
        s.phaseAt = now();
        save();
        await say(card, \`The verifier session \${thread} was gone. Started a new verifier on the same commit: thread \${tid}.\`);
        return null;
      }
      // A verifier started before this kit saved no launch: CI (or the scoped gate) starts it again for the
      // commit and round in the swap record.
      delete s.verifier;
      if (pi34Scoped(s)) { delete s.pi34Attempted; delete s.pi34Route; }
      await removeTaskClone(card, s);
      enter(s, "ci");
      save();
      return null;
    }
  }

  // The swap record still waiting for its new session.
  function pendingSwap(s, role, step) {
    const swap = swapOf(s, role, step);
    return swap?.newSessionId === null ? swap : null;
  }

  // Saved right before the replacement starts. Found again after a restart, the start may have happened: Sergio checks.
  function replacementLaunch(s, role, step) {
    const swap = pendingSwap(s, role, step);
    if (swap) { swap.starting = true; save(); }
    return true;
  }

  async function replacementInterrupted(card, s, role, resume) {
    const swap = s.sessionSwaps[role];
    swap.newSessionId = "unknown"; // the step keeps its one replacement
    delete swap.starting;
    log({ card: s.shortLink, note: \`\${role} replacement interrupted by a restart\`, role, lost: swap.oldSessionId });
    return needSergio(card, s, \`The \${role} session \${swap.oldSessionId} was gone, and the dispatcher stopped while it started a new one. Check for an orphan "DSP \${s.shortLink} \${role === "decider" ? "decide" : "verify"}" thread, then reply anything to continue.\`, resume);
  }

  // Ties the swap record to its new session as soon as that session exists.
  function replacedSession(s, role, tid, step) {
    const swap = pendingSwap(s, role, step);
    if (!swap) return false;
    swap.newSessionId = tid;
    delete swap.starting;
    log({ card: s.shortLink, note: \`\${role} session not found; started a new one\`, role, lost: swap.oldSessionId, thread: tid });
    return true;
  }

  async function threadTrouble(card, s, tid, st, role) {`],
  ["        const tid = await act(`start verifier ${s.shortLink}`, () => t3.start({",
    "        let verifierArgs;\n        const tid = await act(`start verifier ${s.shortLink}`, () => replacementLaunch(s, \"verifier\", step) && t3.start(verifierArgs = {"],
  ["        s.verifier = tid; s.verifiedHead = s.head;",
    "        s.verifier = tid; s.verifierStart = { thread: tid, args: verifierArgs, ...step }; replacedSession(s, \"verifier\", tid, step); s.verifiedHead = s.head;"],
  ["        const prev = s.verifiedHead, recheck = rc.converge && (s.ledger || []).length > 0, confirm = recheck && (!!s.confirm || prev === s.head);",
    "        // A new commit drops the swap record of the last one here; the same commit and round restarts a lost verifier.\n        const step = { commit: s.head, round: s.reviews || 0 }, relaunch = pendingSwap(s, \"verifier\", step);\n        if (relaunch?.starting) return replacementInterrupted(card, s, \"verifier\", { to: \"ci\" });\n        const prev = relaunch && !s.confirmRun ? null : s.verifiedHead, recheck = rc.converge && (s.ledger || []).length > 0, confirm = recheck && (relaunch ? !!s.confirmRun : (!!s.confirm || prev === s.head));"],
  ["            scope: confirm ?",
    "            scope: !prev && !confirm ? \"New findings are allowed only for defects in lines this PR changed since the previous review. Anything you notice elsewhere goes under Follow-ups, even if it is real.\"\n              : confirm ?"],
  ["      const thread = await act(`start scoped verifier ${s.shortLink}`, () => t3.start({",
    "      const step = { commit: head, round: s.reviews || 0 };\n      let verifierArgs;\n      const thread = await act(`start scoped verifier ${s.shortLink}`, () => replacementLaunch(s, \"verifier\", step) && t3.start(verifierArgs = {"],
  ["      s.verifier = thread;\n      s.verifiedHead = head;",
    "      s.verifier = thread;\n      s.verifierStart = { thread, args: verifierArgs, ...step };\n      replacedSession(s, \"verifier\", thread, step);\n      s.verifiedHead = head;"],
  ["      reviewer = await t3.status(s.verifier);",
    '      reviewer = await liveSession(card, s, "verifier", s.verifier);\n      if (!reviewer) return true;'],
  ["      const status = await t3.status(s.verifier);",
    '      const status = await liveSession(card, s, "verifier", s.verifier);\n      if (!status) return true;'],
  ['      const st = await t3.status(s.verifier);\n      if (await threadTrouble(card, s, s.verifier, st, "Verifier")) return;',
    '      const st = await liveSession(card, s, "verifier", s.verifier);\n      if (!st) return;\n      if (await threadTrouble(card, s, s.verifier, st, "Verifier")) return;'],
  ["      const d = s.decision;\n      const st = await t3.status(d.thread);",
    '      const d = s.decision;\n      const st = await liveSession(card, s, "decider", d.thread);\n      if (!st) return;'],
  ["    if (!rc.decider || (ruling ? (s.rulings || 0) >= rc.maxRulings : (s.decisions || 0) >= cfg.maxDecisions)) return needSergio(card, s, ask, resume);",
    "    const replacing = pendingSwap(s, \"decider\")?.ask === ask; // the same question again\n    if (replacing && s.sessionSwaps.decider.starting) return replacementInterrupted(card, s, \"decider\", resume);\n    if (!rc.decider || (!replacing && (ruling ? (s.rulings || 0) >= rc.maxRulings : (s.decisions || 0) >= cfg.maxDecisions))) return needSergio(card, s, ask, resume);"],
  ["`start decider ${s.shortLink}`, () => t3.start({",
    "`start decider ${s.shortLink}`, () => (!replacing || replacementLaunch(s, \"decider\")) && t3.start({"],
  ["    if (ruling) s.rulings = (s.rulings || 0) + 1; else s.decisions = (s.decisions || 0) + 1;",
    "    // A new question ends the last question's swap record; the replacement of the active question keeps it.\n    if (!replacing || !replacedSession(s, \"decider\", tid)) { if (s.sessionSwaps) delete s.sessionSwaps.decider; if (ruling) s.rulings = (s.rulings || 0) + 1; else s.decisions = (s.decisions || 0) + 1; }"],
];

// The decider and the groomer run the commands their prompts ask for (`gh pr diff`, reading code), so they start with
// full access, as the verifier does; the prompts forbid editing files, pushing and commenting. Every decider run ends in
// DECISION or ESCALATE: any other reply is escalated (CF-638). These pairs are anchored on text the kit already
// installs, so a dispatcher with an earlier kit receives only them.
export const deciderEngine = [
  ['card: s.shortLink, role: "decider", provider: who.provider,',
    'card: s.shortLink, role: "decider", provider: who.provider, access: "full",'],
  ['card: c.shortLink, role: "decider", provider: who.provider,',
    'card: c.shortLink, role: "decider", provider: who.provider, access: "full",'],
  // Defined in the step itself: other kits anchor on the lines around makeEngine and the imports. The third element lists
  // what earlier versions of this card installed, so a dispatcher that has one gets this version in its place.
  ["      const out = parseDecision(await t3.read(d.thread));", `      // The decider's closed format: the last non-empty line is "DECISION: …" or "ESCALATE: …". Anything else (no reply,
      // neither word, both words anywhere in the reply, a marker with no text) escalates with the whole reply. A word
      // counts only when no letter, mark, digit or _ in any script comes before it: MUST_ESCALATE: and ÉESCALATE: are not verdicts.
      function deciderVerdict(text) {
        const reply = String(text ?? "").trim();
        const last = reply.split("\\n").map((line) => line.trim()).filter(Boolean).at(-1) || "";
        const marker = /^\\**(DECISION|ESCALATE):\\**\\s*(.*)$/.exec(last);
        const both = /(?<![\\p{L}\\p{M}\\p{N}_])DECISION:/u.test(reply) && /(?<![\\p{L}\\p{M}\\p{N}_])ESCALATE:/u.test(reply);
        if (marker && marker[2].trim() && !both) return { kind: marker[1] === "DECISION" ? "decision" : "escalate", text: marker[2].trim() };
        return { kind: "escalate", text: reply || "the decider gave no reply" };
      }
      const out = deciderVerdict(await t3.read(d.thread));`, [`      // The decider's closed format: the last non-empty line is "DECISION: …" or "ESCALATE: …". Anything else (no reply,
      // neither word, both words anywhere in the reply, a marker with no text) escalates with the whole reply. A word
      // counts only when no letter, digit or _ comes before it: MUST_ESCALATE: is not a verdict.
      function deciderVerdict(text) {
        const reply = String(text ?? "").trim();
        const last = reply.split("\\n").map((line) => line.trim()).filter(Boolean).at(-1) || "";
        const marker = /^\\**(DECISION|ESCALATE):\\**\\s*(.*)$/.exec(last);
        const both = /(?<![A-Za-z0-9_])DECISION:/.test(reply) && /(?<![A-Za-z0-9_])ESCALATE:/.test(reply);
        if (marker && marker[2].trim() && !both) return { kind: marker[1] === "DECISION" ? "decision" : "escalate", text: marker[2].trim() };
        return { kind: "escalate", text: reply || "the decider gave no reply" };
      }
      const out = deciderVerdict(await t3.read(d.thread));`, `      // The decider's closed format: the last non-empty line is "DECISION: …" or "ESCALATE: …". Anything else (no reply,
      // neither word, both words anywhere in the reply, a marker with no text) escalates with the whole reply.
      function deciderVerdict(text) {
        const reply = String(text ?? "").trim();
        const last = reply.split("\\n").map((line) => line.trim()).filter(Boolean).at(-1) || "";
        const marker = /^\\**(DECISION|ESCALATE):\\**\\s*(.*)$/.exec(last);
        const both = reply.includes("DECISION:") && reply.includes("ESCALATE:");
        if (marker && marker[2].trim() && !both) return { kind: marker[1] === "DECISION" ? "decision" : "escalate", text: marker[2].trim() };
        return { kind: "escalate", text: reply || "the decider gave no reply" };
      }
      const out = deciderVerdict(await t3.read(d.thread));`, `      // The decider's closed format: the last non-empty line is "DECISION: …" or "ESCALATE: …". Anything else (no reply,
      // neither word, both on that line, a marker with no text) escalates with the whole reply, so Sergio reads what it said.
      function deciderVerdict(text) {
        const reply = String(text ?? "").trim();
        const last = reply.split("\\n").map((line) => line.trim()).filter(Boolean).at(-1) || "";
        const marker = /^\\**(DECISION|ESCALATE):\\**\\s*(.*)$/.exec(last);
        const both = last.includes("DECISION:") && last.includes("ESCALATE:");
        if (marker && marker[2].trim() && !both) return { kind: marker[1] === "DECISION" ? "decision" : "escalate", text: marker[2].trim() };
        return { kind: "escalate", text: reply || "the decider gave no reply" };
      }
      const out = deciderVerdict(await t3.read(d.thread));`, `      // The decider's closed format: the last non-empty line is "DECISION: …" or "ESCALATE: …". Anything else (no reply,
      // neither word, both words in the reply, a marker with no text) escalates with the whole reply, so Sergio reads it.
      function deciderVerdict(text) {
        const reply = String(text ?? "").trim();
        const last = reply.split("\\n").map((line) => line.trim()).filter(Boolean).at(-1) || "";
        const marker = /^\\**(DECISION|ESCALATE):\\**\\s*(.*)$/.exec(last);
        const both = /^\\s*\\**DECISION:/m.test(reply) && /^\\s*\\**ESCALATE:/m.test(reply) || (last.includes("DECISION:") && last.includes("ESCALATE:"));
        if (marker && marker[2].trim() && !both) return { kind: marker[1] === "DECISION" ? "decision" : "escalate", text: marker[2].trim() };
        return { kind: "escalate", text: reply || "the decider gave no reply" };
      }
      const out = deciderVerdict(await t3.read(d.thread));`]],
  // The whole reply reaches Decisions through CherryAgent; the whole Trello comment stays within its limit.
  [`      const why = out.kind === "escalate" ? out.text : "decider gave no DECISION or ESCALATE line";
      return needSergio(card, s, \`\${d.ask}\\nDecider escalated: \${why.slice(0, 800)}\`, d.resume);`,
  `      // CherryAgent takes the whole reply. A Trello comment holds 16,384 characters, and needSergio adds fewer than 200
      // around the text ("Dispatcher | Sergio ask: …\\nReply with a comment …"). On Trello, a text too long has its middle
      // cut: the reply keeps its start and end, the ask too when it alone would fill the comment, and a note names the thread.
      let ask = d.ask, why = out.text;
      if (cfg.store?.kind !== "cherry") {
        const budget = 16384 - 200 - "\\nDecider escalated: ".length;
        const cut = (text, room) => {
          if (text.length <= room) return text;
          const note = \`\\n[… \${text.length} characters, cut here. The whole text is in thread \${d.thread}. …]\\n\`;
          const keep = Math.max(0, room - note.length), start = Math.ceil(keep / 2);
          // Never cut between the two halves of a surrogate pair, so an emoji stays whole on both sides of the note.
          const pairHalf = (i, high) => (text.charCodeAt(i) & 0xfc00) === (high ? 0xd800 : 0xdc00);
          const head = pairHalf(start - 1, true) ? start - 1 : start;
          const tail = text.length - (keep - start), from = pairHalf(tail, false) ? tail + 1 : tail;
          return text.slice(0, head) + note + text.slice(from);
        };
        if (ask.length + why.length > budget) {
          const half = Math.floor(budget / 2);
          ask = cut(ask, ask.length <= half ? ask.length : Math.max(half, budget - why.length));
          why = cut(why, budget - ask.length);
        }
      }
      return needSergio(card, s, \`\${ask}\\nDecider escalated: \${why}\`, d.resume);`, [`      // CherryAgent takes the whole reply. A Trello comment holds 16,384 characters, so on Trello the middle of a longer
      // reply is cut: the ask and the reply's start and end stay, and the note names the thread that has it whole.
      let why = out.text;
      if (cfg.store?.kind !== "cherry") {
        const room = 16384 - 300 - d.ask.length, cut = (n) => \`\\n[… \${n} characters cut here. The whole reply is in thread \${d.thread}. …]\\n\`;
        if (why.length > room) {
          const keep = Math.max(0, room - cut(why.length).length), start = Math.ceil(keep / 2);
          why = why.slice(0, start) + cut(why.length - keep) + why.slice(why.length - (keep - start));
        }
      }
      return needSergio(card, s, \`\${d.ask}\\nDecider escalated: \${why}\`, d.resume);`, "      return needSergio(card, s, `${d.ask}\\nDecider escalated: ${out.text}`, d.resume);", `      const room = Math.max(1000, 15000 - d.ask.length);
      const why = out.text.length > room ? "…" + out.text.slice(-room) : out.text;
      return needSergio(card, s, \`\${d.ask}\\nDecider escalated: \${why}\`, d.resume);`, `      // CherryAgent takes the whole reply. A Trello comment holds 16,384 characters, and needSergio adds fewer than 200
      // around the text ("Dispatcher | Sergio ask: …\\nReply with a comment …"). On Trello, a text too long has its middle
      // cut: the reply keeps its start and end, the ask too when it alone would fill the comment, and a note names the thread.
      let ask = d.ask, why = out.text;
      if (cfg.store?.kind !== "cherry") {
        const budget = 16384 - 200 - "\\nDecider escalated: ".length;
        const cut = (text, room) => {
          if (text.length <= room) return text;
          const note = \`\\n[… \${text.length} characters, cut here. The whole text is in thread \${d.thread}. …]\\n\`;
          const keep = Math.max(0, room - note.length), start = Math.ceil(keep / 2);
          return text.slice(0, start) + note + text.slice(text.length - (keep - start));
        };
        if (ask.length + why.length > budget) {
          const half = Math.floor(budget / 2);
          ask = cut(ask, ask.length <= half ? ask.length : Math.max(half, budget - why.length));
          why = cut(why, budget - ask.length);
        }
      }
      return needSergio(card, s, \`\${ask}\\nDecider escalated: \${why}\`, d.resume);`]],
];

// The Operator (CF-645): with the project's `operator` rule on, a question for the decider goes to the Operator in the
// decider's slot, with the same counters, quota wait and session swap, its own prompt and a quiet window of 60 minutes
// saved in s.operator. With the rule off, decide() and the deciding step run as before. Every pair is anchored on text
// this kit already installs (CF-638 included) and inserts next to it, so the pairs before them still read as installed.
export const operatorEngine = [
  ['  async function decide(card, s, ask, resume, kind = "question", findings = "") {\n    const rc = rcOf(s);',
    `  // ---- Operator (CF-645) ----
  const operatorKit = () => import("./operator.mjs");
  const operatorAgents = t3;
  const OPERATOR_QUIET_MS = 60 * 60 * 1000;
  async function operatorSupport() {
    if (cfg.supportDir) return cfg.supportDir;
    const { homedir } = await import("node:os");
    return \`\${homedir()}/Library/Application Support/Cherry Flow\`;
  }
  // The dispatcher's "- line" lists (decisions, findings) as items, without the "none" placeholder.
  const operatorLines = (text) => String(text ?? "").split("\\n").map((line) => line.replace(/^\\s*-\\s+/, "").trim())
    .filter((line) => line && line !== "none");

  // The quiet window of this question: the saved one when the same question starts again (a session swap or a quota
  // retry), a new one when the rule is on, otherwise none. A window a question left without an end is recorded as failed.
  async function operatorFor(card, s, ask) {
    if (s.operator && s.decision?.ask === ask) return s.operator;
    if (s.operator) await operatorEnd(card, s, s.decision || {}, "failed", { reason: "The question ended before the Operator finished." });
    const { operatorOn } = await operatorKit();
    if (!operatorOn({ support: await operatorSupport(), repo: s.repo, business: s.business })) return null;
    const at = now();
    return { until: new Date(at + OPERATOR_QUIET_MS).toISOString(), startedAt: new Date(at).toISOString() };
  }

  // The agents with one change: the session starts with the card's context and the Operator's prompt, not the decider's.
  function operatorAgent(card, s, ask, kind, findings) {
    return Object.create(operatorAgents, { start: { value: async (args) => {
      const { operatorPrompt } = await operatorKit();
      const prompt = operatorPrompt({ ask, kind, findings: operatorLines(findings), decisions: operatorLines(await decisionsOf(card)) });
      const context = [\`Card: \${card.name || s.shortLink}\${card.shortUrl ? \` (\${card.shortUrl})\` : ""}\`, \`Repo: \${s.repo || "unknown"}\`, \`PR: \${s.pr || "none yet"}\`];
      return operatorAgents.start({ ...args, prompt: \`\${context.join("\\n")}\\n\\n\${prompt}\` });
    } } });
  }

  // One line in operator/runs.jsonl per run that ended, written after the card moved on, then the window is gone. A
  // session swap is not an end, so a swapped run still writes one line.
  async function operatorEnd(card, s, d, outcome, fields = {}) {
    const window = s.operator;
    delete s.operator;
    if (!window) return;
    const record = { v: 1, id: \`op-\${s.shortLink}-\${Date.parse(window.startedAt)}\`, card: s.shortLink, project: s.business ?? null,
      repo: s.repo ?? null, at: window.startedAt, endedAt: new Date(now()).toISOString(), question: d.ask ?? null, outcome,
      category: null, reason: null, evidence: [], answer: null, recommendation: null, options: [], split: null,
      thread: d.thread ?? null, ...fields };
    if (typeof card.idBoard === "string" && card.idBoard) record.board = card.idBoard;
    try { (await operatorKit()).appendRun(await operatorSupport(), record); }
    catch (error) { log({ card: s.shortLink, warn: \`operator runs: \${error.message}\` }); }
  }

  // Past the window (an unreadable time counts as past), the session stops and the question reaches Decisions as before.
  async function operatorTimedOut(card, s, d) {
    const until = Date.parse(s.operator.until);
    if (Number.isFinite(until) && now() <= until) return false;
    for (const verb of ["stop", "settle"]) {
      try { await act(\`\${verb} operator \${d.thread}\`, () => t3[verb]?.(d.thread)); }
      catch (error) { log({ card: s.shortLink, warn: \`operator \${verb}: \${error.message}\` }); }
    }
    await needSergio(card, s, d.ask, d.resume);
    await operatorEnd(card, s, d, "timedOut", { reason: "The Operator did not finish within 60 minutes." });
    return true;
  }

  // The Operator's run ended: an answer is posted and resumes the waiting agent as a DECISION does; an escalation goes
  // to Decisions in the contract format.
  async function operatorDone(card, s, d, text) {
    const { parseOperator, formatAnswer, formatEscalation } = await operatorKit();
    const r = parseOperator(text, d.ask);
    await act(\`settle operator \${d.thread}\`, () => t3.settle(d.thread));
    if (r.kind === "answer") {
      await say(card, formatAnswer(r));
      await deliver(card, s, r.answer, d.resume, "the Operator");
      return operatorEnd(card, s, d, "answered", { answer: r.answer, evidence: r.evidence });
    }
    await needSergio(card, s, formatEscalation(r), d.resume);
    return operatorEnd(card, s, d, "escalated", { category: r.category, reason: r.reason ?? null, evidence: r.evidence,
      recommendation: r.recommendation, options: r.options, split: r.split });
  }

  async function decide(card, s, ask, resume, kind = "question", findings = "") {
    const rc = rcOf(s);
    const operatorWindow = await operatorFor(card, s, ask);
    const t3 = operatorWindow ? operatorAgent(card, s, ask, kind, findings) : operatorAgents;`],
  ["    s.decision = { thread: tid, ask, resume, kind, findings };",
    "    s.decision = { thread: tid, ask, resume, kind, findings };\n    if (operatorWindow) { s.operator = operatorWindow; save(); }"],
  ["    async deciding(card, s) {",
    "    async deciding(card, s) {\n      if (s.operator && (await operatorTimedOut(card, s, s.decision))) return;"],
  ["      // The decider's closed format: the last non-empty line is \"DECISION: …\" or \"ESCALATE: …\". Anything else (no reply,",
    "      if (s.operator) return operatorDone(card, s, d, await t3.read(d.thread));\n      // The decider's closed format: the last non-empty line is \"DECISION: …\" or \"ESCALATE: …\". Anything else (no reply,"],
  ["return needSergio(card, s, `${d.ask} (decider could not run: ${st.lastError || st.state})`, d.resume);",
    "{\n        await needSergio(card, s, `${d.ask} (decider could not run: ${st.lastError || st.state})`, d.resume);\n        return operatorEnd(card, s, d, \"failed\", { reason: `The Operator could not run: ${st.lastError || st.state}` });\n      }"],
  ["      catch (error) { log({ warn: `agent limits: ${error.message}` }); }\n    }",
    `      catch (error) { log({ warn: \`agent limits: \${error.message}\` }); }
    }
    // Runs older than 90 days leave operator/runs.jsonl, at most once a day (CF-645).
    if (!dry) {
      try { (await operatorKit()).pruneRuns(await operatorSupport(), new Date(now())); }
      catch (error) { log({ warn: \`operator runs: \${error.message}\` }); }
    }`],
];

export function patch(source, file, edits) {
  const installedEdits = [];
  for (const [before, after, earlier = []] of edits) {
    const occurrences = (value) => source.split(value).length - 1;
    const installed = occurrences(after);
    if (installed === 1 && occurrences(before) === Number(after.includes(before))) { installedEdits.push([before, after]); continue; }
    // An earlier version of this edit is installed: it is replaced, and counts as installed for the backup check.
    const old = installed ? undefined : earlier.find((text) => occurrences(text) === 1 && occurrences(before) === Number(text.includes(before)));
    if (old !== undefined) { installedEdits.push([before, old]); source = source.replace(old, () => after); continue; }
    if (installed || occurrences(before) !== 1) {
      throw new Error(`${file}: expected one anchor for ${before.trim().split("\n")[0]}`);
    }
    source = source.replace(before, () => after);
  }
  return { output: source, installedEdits };
}

// The task-clone kit bundled next to this one. It upgrades lib/engine.mjs in place, after this kit was installed.
const taskClone = await import(new URL("../task-clone/patch-engine.mjs", import.meta.url).href).catch(() => null);
const taskCloneUpgrade = (source) => taskClone ? taskClone.patchEngine(source) : source;

// A backup from an earlier kit has none of the kit's edits, and the edits that kit installed, applied to it, give the
// current file exactly. In lib/engine.mjs, they may give it after task-clone's own upgrade and nothing else (CF-638).
function earlierInstall(backup, file, edits, source, installedEdits, upgrade) {
  if (edits.some(([, after]) => backup.includes(after))) return false;
  try {
    const earlier = patch(backup, file, installedEdits).output;
    return earlier === source || (file === "lib/engine.mjs" && upgrade(earlier) === source);
  } catch { return false; }
}

function readIfPresent(path) {
  try { return readFileSync(path, "utf8"); }
  catch (error) { if (error.code !== "ENOENT") throw error; }
}

export const patches = [
  ["lib/overrides.mjs", overrides],
  ["lib/providers.mjs", providers],
  ["lib/engine.mjs", [...engine, ...additionalEngine, ...lostSessionEngine, ...deciderEngine, ...operatorEngine]],
  ["dispatcher.mjs", dispatcher],
];

export function run([mode, dir, extra], files = patches, { upgrade = taskCloneUpgrade } = {}) {
  if (!["check", "apply"].includes(mode) || !dir || extra) {
    throw new Error("usage: node patch-dispatcher.mjs check|apply <dispatcher>");
  }
  const adapter = join(dir, "lib/agents.mjs");
  const adapterSource = readFileSync(new URL("agents.mjs", import.meta.url), "utf8");
  const existingAdapter = readIfPresent(adapter);
  const earlierAdapter = existingAdapter !== undefined &&
    previousAdapterHashes.includes(createHash("sha256").update(existingAdapter).digest("hex"));
  if (existingAdapter !== undefined && existingAdapter !== adapterSource && !earlierAdapter) {
    throw new Error("lib/agents.mjs already exists with different contents");
  }

  // The Operator's module (CF-645) is installed whole, next to the adapter; a different file there is never replaced.
  const operatorModule = join(dir, "lib/operator.mjs");
  const operatorSource = readFileSync(new URL("operator.mjs", import.meta.url), "utf8");
  const existingOperator = readIfPresent(operatorModule);
  if (existingOperator !== undefined && existingOperator !== operatorSource) {
    throw new Error("lib/operator.mjs already exists with different contents");
  }

  const changes = [];
  if (existingAdapter === undefined || earlierAdapter) changes.push({ path: adapter, output: adapterSource, mode: 0o644 });
  if (existingOperator === undefined) changes.push({ path: operatorModule, output: operatorSource, mode: 0o644 });
  for (const [file, edits] of files) {
    const path = join(dir, file);
    const source = readFileSync(path, "utf8");
    const { output, installedEdits } = patch(source, file, edits);
    if (source === output) continue;
    const backup = path + ".before-native-agents";
    const existing = readIfPresent(backup);
    if (installedEdits.length) {
      // An earlier kit installed part of these edits. Its backup stays only if it is the file from before that kit.
      if (existing === undefined) throw new Error(`${file}: an earlier kit is installed but its backup is missing`);
      if (!earlierInstall(existing, file, edits, source, installedEdits, upgrade)) {
        throw new Error(`${file}: the existing backup differs from the current file`);
      }
    } else if (existing !== undefined && existing !== source) {
      throw new Error(`${file}: the existing backup differs from the current file`);
    }
    changes.push({ path, backup, output, mode: statSync(path).mode & 0o777 });
  }
  if (mode === "check") return;

  const staged = [];
  try {
    for (const { path, backup, output, mode } of changes) {
      if (backup && readIfPresent(backup) === undefined) copyFileSync(path, backup, constants.COPYFILE_EXCL);
      const temporary = path + ".native-agents." + process.pid + ".tmp";
      writeFileSync(temporary, output, { mode, flag: "wx" });
      staged.push({ temporary, path });
    }
    for (const { temporary, path } of staged) renameSync(temporary, path);
  } finally {
    for (const { temporary } of staged) rmSync(temporary, { force: true });
  }
}

if (process.argv[1] === fileURLToPath(import.meta.url)) {
  try { run(process.argv.slice(2)); }
  catch (error) {
    console.error(error.message);
    process.exitCode = 1;
  }
}
