import { makeProviders } from "./providers.mjs";

export function makeEngine({ cfg, state, t3, trello, now = Date.now }) {
  const providers = makeProviders({ cfg, state, t3, now });
  const dry = false;
  const log = () => {};
  const riskHook = { tick: async () => {} };
  const removedReposForTick = () => [];
  const say = (_, text) => trello.comment(text);
  const act = (_, work) => work();
  const repoOf = () => "example/garden";
  const businessOf = () => "Garden Office";
  const freeze = () => ({});
  const cardRc = () => cfg.repo;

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
    const decisions = await decisionsOf(card);
    const tid = await act(`start decider ${s.shortLink}`, () => t3.start({
      project: rc.t3Project, title: `DSP ${s.shortLink} decide`, provider: who.provider,
      prompt: decisions,
    }));
    return tid;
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
        const tid = await t3.start({
          project: rc.t3Project, worktree: null, title: `DSP ${s.shortLink} verify`, ...reviewer, prompt,
        });
        await say(card, `Verifier started: T3 thread ${tid}`);
    }
  }

  async function scopedReview(s, rc, provider, prompt) {
    return t3.start({
        project: rc.t3Project, worktree: null, title: `DSP ${s.shortLink} verify`,
        provider: provider, prompt,
    });
  }

  async function step(card, s, cards) {
    {
        if (s.cloneTurn) {
          return;
        } else if (!(await pi34Gate(card, s, cards)) && !(await override(card, s))) await steps[s.phase](card, s);
    }
  }

  return { tick, sendTaskBuilder, decide, groomStart, recoverBuilder, review, scopedReview, step };
}
