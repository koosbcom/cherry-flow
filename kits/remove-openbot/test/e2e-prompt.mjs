// S3 helper for test/e2e.sh: drives the patched dispatcher's own makeEngine with its live config.json and prompts and prints
// the builder's first prompt as JSON. Usage: node test/e2e-prompt.mjs <dispatcher dir>. With no argument it does nothing,
// so `node --test kits/remove-openbot/test/` can load it.
import { readdirSync, readFileSync } from "node:fs";
import { join } from "node:path";
import { pathToFileURL } from "node:url";

const dir = process.argv[2];
if (dir) {
  const { makeEngine } = await import(pathToFileURL(join(dir, "lib/engine.mjs")).href);
  const live = JSON.parse(readFileSync(join(dir, "config.json"), "utf8"));
  const promptDir = join(dir, "prompts");
  const prompts = Object.fromEntries(readdirSync(promptDir).filter((f) => f.endsWith(".md")).map((f) => [f.slice(0, -3), readFileSync(join(promptDir, f), "utf8")]));
  const REPO = "acme/widgets";
  const cfg = structuredClone({ ...live, dryRun: false });
  delete cfg.overrides; delete cfg.vaults;
  cfg.repos = { [REPO]: { t3Project: "widgets", baseBranch: "main", level: "A", autoMerge: false, localPath: "/work/widgets", graphify: true,
    builder: { provider: "claudeAgent", model: "model-x" }, verifier: { provider: "codex", model: "model-y" } } };
  cfg.wip = { acme: 1 };
  const names = Object.values(cfg.lists);
  const card = { id: "c1", shortLink: "c1", shortUrl: "https://trello.com/c/c1", name: "[Acme] End to end", desc: `Type: build\nRepo: ${REPO} · Path: src\n## Goal\nx`, pos: 0 };
  let where = cfg.lists.ready;
  const trello = {
    lists: async () => names.map((n, i) => ({ id: "L" + i, name: n, cards: where === n ? [card] : [] })),
    move: async (id, idList) => { where = names[Number(idList.slice(1))]; },
    comment: async () => {}, comments: async () => [], label: async () => {}, setDesc: async () => {},
    card: async () => ({ list: { name: "unknown" } }), createCard: async () => ({}),
  };
  const starts = [];
  const t3 = {
    start: async (args) => { starts.push(args); return "T" + starts.length; },
    send: async () => {}, status: async () => ({ state: "running", queued: 0, lastReplyAt: null }), read: async () => "",
    pending: async () => [], answer: async () => {}, settle: async () => {},
  };
  const gh = { pr: async () => ({}), checks: async () => [], allChecks: async () => [], merge: async () => {}, reviews: async () => ({}), rerunFailed: async () => 0 };
  const state = { cards: {} };
  const eng = makeEngine({ trello, t3, gh, cfg, state, prompts, log: () => {}, now: () => Date.parse("2026-12-20T12:00:00Z"), exists: () => false });
  await eng.tick();
  const build = starts.find((t) => t.title === "DSP c1 build");
  if (!build) { console.error("the builder thread did not start"); process.exit(1); }
  process.stdout.write(JSON.stringify({ builder: build.prompt, worktree: state.cards.c1.worktree }));
}
