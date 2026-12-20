// Invented stand-in for the dispatcher's lib/engine.mjs: enough of makeEngine for one card to get a builder, report a PR and get
// a verifier. The import of expandHome and the graphifyBuild / graphifyVerify lines are the live anchors, byte for byte.
import { repoOf, businessOf, fill, parseResult, expandHome } from "./core.mjs";
import { existsSync } from "node:fs";

export function makeEngine(ctx) {
  const { trello, t3, gh, cfg, state, prompts, log } = ctx;
  const now = ctx.now || (() => Date.now());
  const L = cfg.lists;
  const exists = ctx.exists || ((p) => existsSync(expandHome(p)));
  const rcOf = (s) => cfg.repos[s.repo];
  const graphifyOn = (s) => !!cfg.graphify && !!rcOf(s).graphify; // as live: the repo must turn it on
  const withRules = (rc, text) => (rc.repoRules ? `${text}\n\nRules for this repo:\n${rc.repoRules}\n` : text);
  const graphifyBuild = (worktree, on) => on ? `\nCode graph: right after the worktree exists, and again after your last commit, run \`${cfg.graphify.script} ${worktree}\` (it builds a local graph of the code, with no model calls). Before grepping or reading files to find your way, ask the graph: \`graphify explain <name>\`, \`graphify callers <name>\`, \`graphify callees <name>\`, \`graphify tests <name>\`, \`graphify path <a> <b>\`, run in the worktree. Use it, never install it: never run \`graphify claude install\`, \`graphify codex install\`, \`graphify hook install\` or the hosted graphify MCP, and never commit \`graphify-out/\`. If the script says graphify is missing or not version ${cfg.graphify.version}, end with \`RESULT: BLOCKED access: graphify ${cfg.graphify.version}\`.\n` : "";
  const graphifyVerify = (worktree, on) => on ? `\nCode graph: once the PR is checked out, run \`${cfg.graphify.script} ${worktree}\`, then use \`graphify callers <name>\` and \`graphify tests <name>\` on what the diff changes to find what it can break. Never install graphify hooks or skills.\n` : "";
  const worktreeOf = (rc, sl) => `${rc.localPath || ""}-dsp-${sl}`;
  const act = async (what, fn) => { log({ act: what }); return fn(); };

  async function startCard(card, listIds) {
    const repo = repoOf(card.desc), business = businessOf(card.name, Object.keys(cfg.wip || {})), rc = cfg.repos[repo];
    if (!rc || !business) return;
    const worktree = worktreeOf(rc, card.shortLink);
    const s = state.cards[card.id] = { shortLink: card.shortLink, business, repo, card, worktree, phase: "building", phaseAt: now() };
    const prompt = withRules(rc, fill(prompts.builder, { card_url: card.shortUrl, card_title: card.name, card_desc: card.desc, repo, base: rc.baseBranch,
      local_path: rc.localPath || "", card_id: card.shortLink, existing_pr: "", step8: graphifyBuild(worktree, graphifyOn(s)) }));
    s.builder = await t3.start({ project: rc.t3Project, worktree: rc.baseBranch, title: `DSP ${card.shortLink} build`, ...rc.builder, prompt });
    await trello.move(card.id, listIds[L.building]);
  }

  // A reply the engine has not read yet, or null.
  async function newReply(s, thread) {
    const st = await t3.status(thread);
    if (st.state !== "idle" || !st.lastReplyAt || st.lastReplyAt === s.seenAt) return null;
    s.seenAt = st.lastReplyAt;
    return t3.read(thread);
  }

  const phases = {
    async building(s) {
      const text = await newReply(s, s.builder);
      if (text == null) return;
      const r = parseResult(text);
      if (r.kind !== "pr") return;
      s.pr = r.url;
      if (r.kind === "pr" && graphifyOn(s) && s.worktree) {
        const ok = exists(`${s.worktree}/graphify-out/.cherry-graphify.json`);
        log({ card: s.shortLink, graphify: ok ? "ok" : "missing" });
        if (!ok && !s.graphifyNudged) {
          s.graphifyNudged = true; s.phaseAt = now();
          return act(`nudge graphify ${s.shortLink}`, () => t3.send(s.builder, fill(prompts.nudgeGraphify || "", { script: cfg.graphify.script, worktree: s.worktree })));
        }
      }
      s.phase = "ci"; s.phaseAt = now();
    },

    async ci(s) {
      const rc = rcOf(s), card = s.card;
      const pr = await gh.pr(s.pr);
      s.head = pr.headRefOid;
      if (!(await gh.checks(s.pr)).every((c) => c.bucket === "pass")) return;
      const vars = { card_url: card.shortUrl, card_title: card.name, card_desc: card.desc, pr_url: s.pr, head: s.head, repo: s.repo, base: rc.baseBranch,
        local_path: rc.localPath || "", card_id: s.shortLink, decisions: "none", repo_rules: rc.verifierRules || "none",
        step8: graphifyVerify(`${rc.localPath || ""}-verify-${s.shortLink}`, graphifyOn(s)) };
      s.verifier = await t3.start({ project: rc.t3Project, worktree: rc.baseBranch, title: `DSP ${s.shortLink} verify`, ...rc.verifier, prompt: fill(prompts.verifier, vars) });
      s.phase = "verifying"; s.phaseAt = now();
    },

    async verifying() {},
  };

  async function tick() {
    const lists = await trello.lists();
    const listIds = Object.fromEntries(lists.map((l) => [l.name, l.id]));
    for (const s of Object.values(state.cards)) await phases[s.phase](s);
    for (const card of lists.find((l) => l.name === L.ready)?.cards || []) if (!state.cards[card.id]) await startCard(card, listIds);
  }

  return { tick };
}

// The card asked for a createEngine; the live dispatcher calls it makeEngine, and quote.test.mjs uses that name.
export const createEngine = makeEngine;
