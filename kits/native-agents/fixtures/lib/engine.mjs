import { parseDecision } from "./core.mjs";
import { makeProviders } from "./providers.mjs";

export function makeEngine({ cfg, state, t3, trello, now = Date.now, log = () => {}, save = () => {} }) {
  const providers = makeProviders({ cfg, state, t3, now });
  const dry = false;
  const riskHook = { tick: async () => {} };
  const removedReposForTick = () => [];
  const say = (_, text) => trello.comment(text);
  const act = (_, work) => work();
  const repoOf = () => "example/garden";
  const businessOf = () => "Garden Office";
  const freeze = () => ({});
  const cardRc = () => cfg.repo;
  const rcOf = () => cfg.repo;
  const decisionsOf = async () => "none";
  // Like the real engine's fill(prompts.decider, { kind, ask, findings, decisions }): the decider is given the question.
  const deciderPrompt = ({ kind, ask, findings, decisions }) =>
    `A card's agent asked a question (${kind}):\n${ask}\n\nReview findings:\n${findings || "none"}\n\nDecisions already made:\n${decisions}`;
  const enter = (s, phase) => { log({ card: s.shortLink, from: s.phase, to: phase }); s.phase = phase; s.phaseAt = now(); };
  const pi34Scoped = (s) => s.pi34 === true;
  async function removeTaskClone(card, s) { if (s.clone) s.removedClones = [...(s.removedClones || []), s.clone]; delete s.clone; }
  async function needSergio(card, s, ask, resume) { s.ask = ask; s.resume = resume; enter(s, "asking"); await say(card, `Sergio ask: ${ask}\nReply with a comment on this card; I pass it on and resume.`); }

  async function deliver(card, s, ans, r, who) {
    if (r.to === "building") await sendTaskBuilder(s, `send answer ${s.shortLink}`, `Answer from ${who}: ${ans}`);
    enter(s, r.to);
  }

  async function sendTaskBuilder(s, action, prompt) {
    const checkout = "";
    await act(action, () => t3.send(s.builder, checkout + prompt));
  }

  async function startCard(card) {
    const repo = repoOf(card.desc), business = businessOf(card.name), settings = freeze(cfg, repo, business), rc = cardRc(cfg, repo, settings), builder = providers.pick("builder", rc);
    if (!builder) return; // every provider ran out: the card stays in Ready
    const stage = false;
    const round = { clone: card.clone };
    const prompt = "Plant thyme";
    const args = { project: rc.t3Project, worktree: null, title: `DSP ${card.shortLink} ${stage ? "stage" : "build"}`, ...builder, prompt };
    const s = state.cards[card.id] = { ...round };
    let tid;
    try { tid = await act(`start builder ${card.shortLink} on ${repo}`, () => t3.start(args)); }
    catch (error) { delete state.cards[card.id]; throw error; }
    s.builder = tid;
    await say(card, `Builder started: T3 thread ${tid}`);
  }

  async function tick() {
    const removedRepos = removedReposForTick();
    await riskHook.tick(state.cards);
    const lists = [
      { name: "Ready", cards: trello.ready },
      { name: "Building", cards: trello.building },
      { name: "Done", cards: trello.done },
    ], cards = {}, L = { done: "Done", discarded: "Discarded" };
    for (const l of lists) for (const c of l.cards || []) cards[c.id] = { ...c, list: l.name };
    for (const card of trello.building || []) {
      const thread = state.cards[card.id]?.builder;
      if (thread && (await t3.status(thread)).state === "idle") await t3.read(thread);
    }
    for (const card of trello.ready) {
      if (!state.cards[card.id]) await startCard(card);
    }
  }

  async function decide(card, s, ask, resume, kind = "question", findings = "") {
    const rc = rcOf(s), who = rc.decider && (providers.pick("decider", rc) || rc.decider);
    const ruling = !!rc.converge && (kind === "dispute" || kind === "drift");
    if (!rc.decider || (ruling ? (s.rulings || 0) >= rc.maxRulings : (s.decisions || 0) >= cfg.maxDecisions)) return needSergio(card, s, ask, resume);
    const decisions = await decisionsOf(card);
    const tid = await act(`start decider ${s.shortLink}`, () => t3.start({
      project: rc.t3Project, title: `DSP ${s.shortLink} decide`, provider: who.provider,
      prompt: deciderPrompt({ kind, ask, findings, decisions }),
    }));
    if (!tid) return; // dry-run
    if (ruling) s.rulings = (s.rulings || 0) + 1; else s.decisions = (s.decisions || 0) + 1;
    s.decision = { thread: tid, ask, resume, kind, findings };
    enter(s, "deciding");
    await say(card, `Decider started on: ${ask.slice(0, 300)} (T3 thread ${tid}).`);
  }

  async function groomStart(c, rc) {
    const who = providers.pick("decider", rc) || rc.decider;
    const decisions = await decisionsOf(c);
    return t3.start({
      project: rc.t3Project, title: `DSP ${c.shortLink} groom`, provider: who.provider, prompt: decisions,
    });
  }

  async function recoverBuilder(s, args) {
    return t3.start(s.cloneBuilder ? { ...args, worktree: null } : args);
  }

  async function review(card, s, rc, prompt) {
    if (rc) {
        const reviewer = await providers.reviewer(s, rc);
        if (!reviewer) { if (!s.reviewerNoted) { s.reviewerNoted = true; await say(card, "The review waits: every provider that did not write this code ran out of usage. It starts by itself after a reset."); } s.phaseAt = now(); return; }
        s.reviewerNoted = false;
        if (!s.clone) s.clone = { path: `/clones/${s.shortLink}-${s.head}` };
        const prev = s.verifiedHead, recheck = rc.converge && (s.ledger || []).length > 0, confirm = recheck && (!!s.confirm || prev === s.head);
        prompt = !recheck ? prompt : `${prompt}\n${JSON.stringify({ prev_head: prev || "unknown",
            scope: confirm ? `The head did not change since the last review: no new findings are allowed.`
              : `New findings are allowed only for defects in lines changed between ${prev} and ${s.head}.` })}`;
        const tid = await act(`start verifier ${s.shortLink}`, () => t3.start({
          project: rc.t3Project, worktree: null, title: `DSP ${s.shortLink} verify`, ...reviewer, prompt,
        }));
        if (!tid) return;
        s.verifier = tid; s.verifiedHead = s.head; if (rc.converge) { s.confirmRun = confirm; s.confirm = false; } enter(s, "verifying");
        await say(card, `Verifier started: T3 thread ${tid}`);
    }
  }

  async function threadTrouble(card, s, tid, st, role) {
    if (st.state === "error") { await needSergio(card, s, `${role} run failed: ${st.lastError || "error"}.`, { to: "ci" }); return true; }
    return false;
  }

  const steps = {
    // The phases that wait for an agent or for Sergio; the real engine does more here.
    async building() {},
    async asking() {},

    async ci(card, s) {
      return review(card, s, rcOf(s), `Review ${s.head}.`);
    },

    async verifying(card, s) {
      const st = await t3.status(s.verifier);
      if (await threadTrouble(card, s, s.verifier, st, "Verifier")) return;
      if (st.state !== "idle") return;
      s.reviews = (s.reviews || 0) + 1; s.lastVerdict = await t3.read(s.verifier);
    },

    async deciding(card, s) {
      const d = s.decision;
      const st = await t3.status(d.thread);
      if (st.state === "error") return needSergio(card, s, `${d.ask} (decider could not run: ${st.lastError || st.state})`, d.resume);
      if (st.state !== "idle") return;
      const out = parseDecision(await t3.read(d.thread));
      await act(`settle decider ${d.thread}`, () => t3.settle(d.thread));
      if (out.kind === "decision") {
        await act(`comment ${card.shortLink}: decider decision`, () => trello.comment(card.id, `Decider | ${d.ask.slice(0, 300)}\nDecision: ${out.text.slice(0, 1500)}\nSergio: comment "override: <your call>" here to change it.`));
        await deliver(card, s, out.text, d.resume, "the decider (acting under the authority Sergio gave root)");
        return;
      }
      const why = out.kind === "escalate" ? out.text : "decider gave no DECISION or ESCALATE line";
      return needSergio(card, s, `${d.ask}\nDecider escalated: ${why.slice(0, 800)}`, d.resume);
    },
  };

  async function scopedReview(card, s, rc, provider, prompt) {
      const head = s.head;
      s.pi34Attempted = true;
      save();
      const thread = await act(`start scoped verifier ${s.shortLink}`, () => t3.start({
        project: rc.t3Project, worktree: null, title: `DSP ${s.shortLink} verify`,
        provider: provider, prompt,
      }));
      if (!thread) return true;
      s.verifier = thread;
      s.verifiedHead = head;
      enter(s, "verifying");
      await say(card, `Scoped verifier started for ${head}: ${provider}, thread ${thread}.`);
      return thread;
  }

  // Sergio's override comments; none in these fixtures.
  async function override() { return false; }

  async function pi34Gate(card, s) {
    if (!pi34Scoped(s)) return false;
    let reviewer;
    if (s.phase === "verifying" && s.verifier) {
      reviewer = await t3.status(s.verifier);
      if (reviewer.state === "idle") s.pi34Review = { head: s.verifiedHead, thread: s.verifier };
    }
    if (s.rearm && s.verifier) {
      const status = await t3.status(s.verifier);
      s.priorStatus = status.state;
    }
    return true;
  }

  async function step(card, s, cards) {
    {
        if (s.cloneTurn) {
          return;
        } else if (!(await pi34Gate(card, s, cards)) && !(await override(card, s))) await steps[s.phase](card, s);
    }
  }

  return { tick, sendTaskBuilder, decide, groomStart, recoverBuilder, review, scopedReview, pi34Gate, step, steps };
}
