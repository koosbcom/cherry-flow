#!/usr/bin/env node
import { constants, copyFileSync, readFileSync, renameSync, rmSync, statSync, writeFileSync } from "node:fs";
import { pathToFileURL } from "node:url";

const legacyImports = `import { execFile as cloneExecFile } from "node:child_process";
import { homedir as cloneHome } from "node:os";
import { readFileSync as cloneReadFile } from "node:fs";
import { join as cloneJoin, isAbsolute as cloneIsAbsolute } from "node:path";
import { promisify as clonePromisify } from "node:util";
`;

const runImport = 'import { randomUUID as cloneRunID } from "node:crypto";\n';
const imports = runImport + legacyImports;

const failureImports = 'import { renameSync as cloneRename, rmSync as cloneRemove, writeFileSync as cloneWrite } from "node:fs";\n';
const currentImports = runImport + failureImports + legacyImports;

const readRepoHelper = String.raw`function readReposOf(desc = "", mainRepo) {
  const repos = [];
  const seen = new Set([mainRepo?.toLowerCase()]);
  let inReadSection = false;
  for (const line of desc.split(/\r?\n/)) {
    const heading = /^ {0,3}#{1,2}[ \t]+(.+?)[ \t]*#*[ \t]*$/.exec(line);
    if (heading) {
      inReadSection = /^ {0,3}##[ \t]/.test(line) && /^(Context|Scope)$/i.test(heading[1]);
      continue;
    }
    if (!inReadSection || /^Repo:/i.test(line)) continue;
    const mentions = line.matchAll(/(?<![\w./-])(?:https?:\/\/github\.com\/)?([a-z\d]+(?:-[a-z\d]+)*\/[\w.-]+)(?![\w./-])/gi);
    for (const [, mention] of mentions) {
      const repo = mention.replace(/\.+$/, "");
      const key = repo.toLowerCase();
      if (seen.has(key) || repo.endsWith("/") || repo.includes("..")) continue;
      repos.push(repo);
      seen.add(key);
      if (repos.length === 5) return repos;
    }
  }
  return repos;
}

`;

const helpers = `  const execClone = clonePromisify(cloneExecFile);
  const cloneCLI = cloneJoin(cloneHome(), "Library/Application Support/Cherry Flow/bin/cherry-flow");
  const cloneVars = (clone) => ({
    clone_path: clone?.path || "",
    read_paths: clone?.read && Object.keys(clone.read).length ? JSON.stringify(clone.read) : "",
  });

  function removedReposForTick() {
    const path = cfg.overrides || "~/Library/Application Support/Cherry Flow/dispatcher-overrides.json";
    try {
      const overrides = JSON.parse(cloneReadFile(path.startsWith("~/") ? cloneJoin(cloneHome(), path.slice(2)) : path, "utf8"));
      return new Set(Object.keys(overrides?.added?.removedRepos ?? {}).map((repo) => repo.toLowerCase()));
    } catch (error) {
      if (error.code === "ENOENT") return new Set();
      throw error;
    }
  }

  function removedRepoOf(removedRepos, card, trackedRepo) {
    const repo = repoOf(card?.desc);
    if (removedRepos.has(repo?.toLowerCase())) return repo;
    if (removedRepos.has(trackedRepo?.toLowerCase())) return trackedRepo;
  }

  function skipRemovedRepo(card, removedRepos, trackedRepo) {
    const repo = removedRepoOf(removedRepos, card, trackedRepo);
    if (!repo) return false;
    const skipped = state.repoRemovedSkips ??= {};
    if (!Object.hasOwn(skipped, card.id)) {
      log({ card: card.shortLink, repo, note: "skipped: repo removed" });
      skipped[card.id] = true;
      save();
    }
    return true;
  }

  async function cloneCommand(args) {
    let stdout;
    try { ({ stdout } = await execClone(cloneCLI, ["clone", ...args])); }
    catch (error) {
      // The CLI returns JSON on stdout even when a clone operation fails.
      if (!error.stdout) throw error;
      stdout = error.stdout;
    }
    return JSON.parse(stdout);
  }

  async function createTaskClone(card, s) {
    let result;
    const reads = readReposOf(card.desc, s.repo).flatMap((repo) => ["--read", repo]);
    try { result = await cloneCommand(["create", "--card", s.shortLink, "--repo", s.repo, ...reads]); }
    catch (error) { result = { issues: [error.message] }; }
    if (["created", "reused"].includes(result?.status) && typeof result.path === "string" && cloneIsAbsolute(result.path)) {
      s.clone = result;
      return true;
    }
    const issues = Array.isArray(result?.issues) ? result.issues.join("\\n") : "";
    await say(card, "Could not create the task clone. Retrying next tick.\\n" + (issues || "The CLI returned no clone path."));
    return false;
  }

  async function removeTaskClone(card, s) {
    if (dry || !s.clone) return;
    if (!s.clone.cleanup) {
      const result = await cloneCommand(["remove", "--card", s.shortLink]);
      if (!Array.isArray(result?.results)) {
        throw new Error("Could not remove the task clone for " + s.shortLink);
      }
      s.clone.cleanup = result;
      save();
    }
    const { note, results } = s.clone.cleanup;
    if (note != null && !s.clone.notePosted) {
      await say(card, note);
      s.clone.notePosted = true;
      save();
    }
    if (results.some((entry) => entry.status === "failed")) {
      delete s.clone.cleanup;
      throw new Error("Could not remove the task clone for " + s.shortLink);
    }
    delete s.clone;
    save();
  }

  async function sendTaskBuilder(card, s, action, template, vars = {}) {
    if (!dry && s.cloneBuilder && !s.clone && !(await createTaskClone(card, s))) {
      s.cloneTurn = { action, template, vars };
      return;
    }
    await act(action, () => t3.send(s.builder, fill(template, { ...vars, ...cloneVars(s.clone) })));
    delete s.cloneTurn;
  }
`;

const edits = [];
const edit = (name, before, after) => edits.push({ name, before, after });
const prepend = (name, anchor, prefix) => edit(name, anchor, prefix + anchor);
const append = (name, anchor, suffix) => edit(name, anchor, anchor + suffix);

prepend("read-only repo parser", "export function makeEngine(ctx) {\n", readRepoHelper);
append("engine factory", "export function makeEngine(ctx) {\n", helpers);
prepend("initial prompt", "    const prompt = stage\n",
  `    const round = { shortLink: card.shortLink, repo };
    if (!dry && !(await createTaskClone(card, round))) return;
`);
edit("stage variables", "card_desc: card.desc, stage, feature:", "card_desc: card.desc, ...cloneVars(round.clone), stage, feature:");
edit("builder variables", "card_desc: card.desc, repo, base,", "card_desc: card.desc, ...cloneVars(round.clone), repo, base,");
edit("initial T3 launch",
  'project: rc.t3Project, worktree: rc.worktree === undefined ? rc.baseBranch : rc.worktree, title: `DSP ${card.shortLink} ${stage ? "stage" : "build"}`',
  'project: rc.t3Project, worktree: null, title: `DSP ${card.shortLink} ${stage ? "stage" : "build"}`');
edit("initial state",
  "state.cards[card.id] = { shortLink: card.shortLink, business, repo, startedAt:",
  "state.cards[card.id] = { ...round, cloneBuilder: true, business, startedAt:");
append("stage result", "      if (s.stage && stageReady(reply)) {\n", "        await removeTaskClone(card, s);\n");
edit("builder result", "      const r = parseResult(reply);",
  "      const r = parseResult(reply);\n      if (r.kind !== \"none\" && r.kind !== \"pr\" && s.cloneBuilder) await removeTaskClone(card, s);");
// Legacy graphify checks run before cleanup when the old prompt still uses a worktree.
prepend("builder result after graphify", "        s.pr = r.url;\n",
  "        if (s.cloneBuilder) await removeTaskClone(card, s);\n");
prepend("verifier variables", "        const vars = { card_url: card.shortUrl, card_title: card.name, card_desc: card.desc, pr_url: s.pr,",
  "        if (!dry && !(await createTaskClone(card, s))) return;\n");
edit("verifier prompt variables", "decisions, repo_rules: rc.verifierRules || \"none\",",
  "decisions, ...cloneVars(s.clone), repo_rules: rc.verifierRules || \"none\",");
edit("verifier T3 launch",
  'worktree: rc.worktree === undefined ? rc.baseBranch : rc.worktree, title: `DSP ${s.shortLink} verify`, ...reviewer',
  'worktree: null, title: `DSP ${s.shortLink} verify`, ...reviewer');
edit("verifier cleanup", '      if (v.kind === "fail" && conv(s)) return convergeFail(card, s, v, full);',
  '      await removeTaskClone(card, s);\n      if (v.kind === "fail" && conv(s)) return convergeFail(card, s, v, full);');
edit("CI correction", 'await act(`ci fix ${s.shortLink}`, () => t3.send(s.builder, fill(prompts.ciFix, { pr_url: s.pr, head: s.head })));',
  'await sendTaskBuilder(card, s, `ci fix ${s.shortLink}`, prompts.ciFix, { pr_url: s.pr, head: s.head });');
edit("review correction", 'await act(`send findings ${s.shortLink}`, () => t3.send(s.builder, fill(prompts.findings, { findings: v.findings, pr_url: s.pr })));',
  'await sendTaskBuilder(card, s, `send findings ${s.shortLink}`, prompts.findings, { findings: v.findings, pr_url: s.pr });');
edit("retry on next tick", 'try { if (!(await pi34Gate(card, s, cards)) && !(await override(card, s))) await steps[s.phase](card, s); s.errors = 0; }',
  `try {
        if (s.cloneTurn) {
          const { action, template, vars } = s.cloneTurn;
          await sendTaskBuilder(card, s, action, template, vars);
          s.phaseAt = now();
        } else if (!(await pi34Gate(card, s, cards)) && !(await override(card, s))) await steps[s.phase](card, s);
        s.errors = 0;
      }`);

// The reduced fixture omits dispatcher features outside the standard round.
const fullEngineEdits = [];
const fullEdit = (name, before, after) => fullEngineEdits.push({ name, before, after });

fullEdit("ledger correction",
  "await act(`send findings ${s.shortLink}`, () => t3.send(s.builder, fill(prompts.findingsLedger, { findings: findingsText(open), pr_url: s.pr, line })));",
  "await sendTaskBuilder(card, s, `send findings ${s.shortLink}`, prompts.findingsLedger, { findings: findingsText(open), pr_url: s.pr, line });");

fullEdit("push correction",
  "await act(`nudge builder ${s.shortLink} to push`, () => t3.send(s.builder, fill(prompts.nudgePush, { head: short(s.verifiedHead), findings: findingsText(openOf(s)) })));",
  "await sendTaskBuilder(card, s, `nudge builder ${s.shortLink} to push`, prompts.nudgePush, { head: short(s.verifiedHead), findings: findingsText(openOf(s)) });");

fullEdit("decision answer",
  "else if (r.to === \"building\") await act(`send answer ${s.shortLink}`, () => t3.send(s.builder, fill(prompts.answer, { answer: ans, who })));",
  "else if (r.to === \"building\") await sendTaskBuilder(card, s, `send answer ${s.shortLink}`, prompts.answer, { answer: ans, who });");

fullEdit("builder retry",
  "await act(`retry builder ${s.shortLink}`, () => t3.send(s.builder, fill(prompts.retry, { reason, text })));",
  "await sendTaskBuilder(card, s, `retry builder ${s.shortLink}`, prompts.retry, { reason, text });");

fullEdit("merge answer",
  "await act(`send answer ${s.shortLink}`, () => t3.send(s.builder, fill(prompts.answer, { answer: `The dependency is met: ${w.pr} is merged. Continue the card from where you stopped.`, who: \"the dispatcher\" })));",
  "await sendTaskBuilder(card, s, `send answer ${s.shortLink}`, prompts.answer, { answer: `The dependency is met: ${w.pr} is merged. Continue the card from where you stopped.`, who: \"the dispatcher\" });");

fullEdit("override answer",
  "await act(`send override ${s.shortLink}`, () => t3.send(s.builder, fill(prompts.answer, { answer: ov.at(-1).text.replace(/^\\s*override:\\s*/i, \"\"), who: \"Sergio (override; this replaces any earlier instruction that conflicts)\" })));",
  "await sendTaskBuilder(card, s, `send override ${s.shortLink}`, prompts.answer, { answer: ov.at(-1).text.replace(/^\\s*override:\\s*/i, \"\"), who: \"Sergio (override; this replaces any earlier instruction that conflicts)\" });");

fullEdit("mergeable answer",
  "await act(`send answer ${s.shortLink}`, () => t3.send(s.builder, fill(prompts.answer, { answer: `The conflicts are resolved: ${w.pr} is mergeable now. Continue the card: report the PR and end with the RESULT line as usual.`, who: \"the dispatcher\" })));",
  "await sendTaskBuilder(card, s, `send answer ${s.shortLink}`, prompts.answer, { answer: `The conflicts are resolved: ${w.pr} is mergeable now. Continue the card: report the PR and end with the RESULT line as usual.`, who: \"the dispatcher\" });");

fullEdit("dependency answer",
  "await act(`send answer ${s.shortLink}`, () => t3.send(s.builder, fill(prompts.answer, { answer: `The dependency is met: ${w.pr} is ${w.needs === \"approved\" ? `approved by ${w.by}` : \"merged\"}. Continue the card from where you stopped.`, who: \"the dispatcher\" })));",
  "await sendTaskBuilder(card, s, `send answer ${s.shortLink}`, prompts.answer, { answer: `The dependency is met: ${w.pr} is ${w.needs === \"approved\" ? `approved by ${w.by}` : \"merged\"}. Continue the card from where you stopped.`, who: \"the dispatcher\" });");

fullEdit("builder recovery workspace",
  "    const worktree = s.worktree || (rc.localPath && worktreeOf(rc, s.shortLink));",
  "    const worktree = s.cloneBuilder ? s.clone?.path : s.worktree || (rc.localPath && worktreeOf(rc, s.shortLink));");

fullEdit("builder recovery variables",
  "    const builder = withRules(rc, fill(prompts.builder, {\n      card_url:",
  "    if (s.cloneBuilder && !(await createTaskClone(card, s))) return true;\n    const builder = withRules(rc, fill(prompts.builder, {\n      ...cloneVars(s.clone), card_url:");

fullEdit("builder recovery launch",
  "      replacement = await act(`start recovery builder ${s.shortLink}`, () => t3.start(args));",
  "      replacement = await act(`start recovery builder ${s.shortLink}`, () => t3.start(s.cloneBuilder ? { ...args, worktree: null } : args));");

fullEdit("scoped verifier preparation",
  "      s.pi34Attempted = true;",
  "      if (!(await createTaskClone(card, s))) return true;\n      s.pi34Attempted = true;");

fullEdit("scoped verifier launch",
  "worktree: rc.worktree === undefined ? rc.baseBranch : rc.worktree, title: `DSP ${s.shortLink} verify`,\n        provider: provider",
  "worktree: null, title: `DSP ${s.shortLink} verify`,\n        provider: provider");

fullEdit("scoped verifier variables",
  "decisions: decisions.join(\"\\n\"), repo_rules: rc.verifierRules || \"none\"",
  "decisions: decisions.join(\"\\n\"), ...cloneVars(s.clone), repo_rules: rc.verifierRules || \"none\"");

fullEdit("scoped verifier cleanup",
  "    if (!(await settlePi34Verifier(s.verifier))) return true;",
  "    if (!(await settlePi34Verifier(s.verifier))) return true;\n    await removeTaskClone(card, s);");

fullEdit("override waits for the verifier to stop",
  "    s.overrideSeen = Date.parse(ov.at(-1).date);",
  "    if (!dry && s.phase === \"verifying\" && s.verifier && s.clone) {\n      const st = await t3.status(s.verifier);\n      if (st.state === \"running\" || st.queued > 0 || st.state === \"waiting\") {\n        await act(`stop verifier ${s.verifier}`, () => t3.stop(s.verifier));\n        return true;\n      }\n      await removeTaskClone(card, s);\n    }\n    s.overrideSeen = Date.parse(ov.at(-1).date);");

const fixtureTick = "  async function tick(card) {\n    const s = state.cards[card.id];";
const fixtureEdit = {
  name: "fixture tick",
  before: fixtureTick,
  after: fixtureTick + "\n    if (skipRemovedRepo(card, removedReposForTick(), s?.repo)) return;",
};

fullEdit("reload removed repos at tick start",
  "  async function tick() {\n    await riskHook.tick(state.cards);",
  "  async function tick() {\n    const removedRepos = removedReposForTick();\n    await riskHook.tick(state.cards);");
const retiredCard = '      if ((card.list === L.done || card.list === L.discarded) && s.phase !== "done") { log({ card: s.shortLink, note: `moved to ${card.list} by hand; stop tracking` }); enter(s, "stopped"); continue; }';
fullEdit("skip ongoing card before advancing it",
  retiredCard,
  retiredCard + "\n      if (skipRemovedRepo(card, removedRepos, s.repo)) continue;");
fullEdit("pass removed repos to groom",
  "try { await groom(cards); }",
  "try { await groom(cards, removedRepos); }");
fullEdit("groom takes current removals",
  "  async function groom(cards) {",
  "  async function groom(cards, removedRepos) {");
fullEdit("skip removed repo in To Do before claimability",
  "c.list === L.todo && !state.cards[c.id] && claimable(cfg, repoOf(c.desc), businessOf(c.name))",
  "c.list === L.todo && !state.cards[c.id] && !skipRemovedRepo(c, removedRepos) && claimable(cfg, repoOf(c.desc), businessOf(c.name))");
fullEdit("skip removed repo waiting on a groom decision",
  '      const cs = humanComments(await trello.comments(id), g.askAt); if (!cs.length) continue;',
  '      if (skipRemovedRepo(c, removedRepos)) continue;\n      const cs = humanComments(await trello.comments(id), g.askAt); if (!cs.length) continue;');
fullEdit("skip removed repo in Ready before claimability",
  "c.list === L.ready && !state.cards[c.id] && claimable(cfg, repoOf(c.desc), businessOf(c.name))",
  "c.list === L.ready && !state.cards[c.id] && !skipRemovedRepo(c, removedRepos) && claimable(cfg, repoOf(c.desc), businessOf(c.name))");
fullEdit("skip removed repo on manual starts",
  '            if (!claimable(cfg, repoOf(latest.desc), businessOf(latest.name))) return "projectUnavailable";',
  '            if (skipRemovedRepo(latest, removedRepos) || !claimable(cfg, repoOf(latest.desc), businessOf(latest.name))) return "projectUnavailable";');
fullEdit("paused cards do not fill active slots",
  "    const active = (b) => Object.values(state.cards).filter((s) => s.business === b && ACTIVE.has(s.phase)).length;",
  `    const active = (b) => Object.entries(state.cards).filter(([id, s]) => {
      return s.business === b && ACTIVE.has(s.phase) && !removedRepoOf(removedRepos, cards[id], s.repo);
    }).length;`);

function replaceAnchors(source, anchors, installed) {
  for (const { name, before, after } of anchors) {
    const anchor = installed ? after : before;
    const at = source.indexOf(anchor);
    if (at < 0 || source.indexOf(anchor, at + anchor.length) >= 0) {
      throw new Error(`Expected exactly one task-clone anchor for ${name} in engine.mjs`);
    }
    if (!installed) source = source.slice(0, at) + after + source.slice(at + anchor.length);
  }
  return source;
}

// These anchors also upgrade engines that already have the task-clone kit.
const runEdits = [
  {
    name: "clone per run",
    before: `  async function createTaskClone(card, s) {
    let result;
    const reads = readReposOf(card.desc, s.repo).flatMap((repo) => ["--read", repo]);
    try { result = await cloneCommand(["create", "--card", s.shortLink, "--repo", s.repo, ...reads]); }`,
    after: `  async function createTaskClone(card, s, { correction = false } = {}) {
    let result;
    const reads = correction ? [] : readReposOf(card.desc, s.repo).flatMap((repo) => ["--read", repo]);
    try { result = await cloneCommand(["create", "--card", s.shortLink, "--repo", s.repo, "--run", cloneRunID(), ...reads]); }`,
  },
  {
    name: "send correction to the returned clone",
    before: `    if (!dry && s.cloneBuilder && !s.clone && !(await createTaskClone(card, s))) {
      s.cloneTurn = { action, template, vars };
      return;
    }
    await act(action, () => t3.send(s.builder, fill(template, { ...vars, ...cloneVars(s.clone) })));`,
    after: String.raw`    if (!dry && s.cloneBuilder && !s.clone && !(await createTaskClone(card, s, { correction: true }))) {
      s.cloneTurn = { action, template, vars };
      return;
    }
    const prompt = fill(template, { ...vars, ...cloneVars(s.clone) });
    const checkout = s.cloneBuilder && s.clone ? "Use this checkout for the correction:\n" + s.clone.path + "\n\n" : "";
    await act(action, () => t3.send(s.builder, checkout + prompt));`,
  },
];

const failureHelpers = String.raw`  function clearCloneFailure(card) {
    if (state.cloneFailures && Object.hasOwn(state.cloneFailures, card.id)) {
      delete state.cloneFailures[card.id];
      save();
    }
  }

  function logCloneFailure(card, repo, cause, at) {
    const file = new URL("../clone-failures.jsonl", import.meta.url);
    let history = "";
    try { history = cloneReadFile(file, "utf8"); }
    catch (error) { if (error.code !== "ENOENT") throw error; }
    const entries = history.split("\n").filter(Boolean).map((line) => JSON.parse(line));
    let entry = entries.find((entry) => entry.card === card.shortLink && entry.repo === repo && entry.cause === cause);
    const lastAt = new Date(at).toISOString();
    if (entry) {
      entry.count += 1;
      entry.lastAt = lastAt;
    } else {
      entries.push({ card: card.shortLink, repo, cause, count: 1, lastAt });
    }
    const temporary = new URL(file.href + "." + cloneRunID() + ".tmp");
    try {
      cloneWrite(temporary, entries.map((entry) => JSON.stringify(entry)).join("\n") + "\n", { mode: 0o600, flag: "wx" });
      cloneRename(temporary, file);
    } finally { cloneRemove(temporary, { force: true }); }
  }

`;

const failureEdits = [
  {
    name: "record clone failures and recover",
    before: String.raw`    catch (error) { result = { issues: [error.message] }; }
    if (["created", "reused"].includes(result?.status) && typeof result.path === "string" && cloneIsAbsolute(result.path)) {
      s.clone = result;
      return true;
    }
    const issues = Array.isArray(result?.issues) ? result.issues.join("\n") : "";
    await say(card, "Could not create the task clone. Retrying next tick.\n" + (issues || "The CLI returned no clone path."));
    return false;
  }

`,
    after: String.raw`    catch {
      result = { issues: ["Could not run the clone command. Check that the Cherry Flow CLI is installed and can run."] };
    }
    if (["created", "reused"].includes(result?.status) && typeof result.path === "string" && cloneIsAbsolute(result.path)) {
      s.clone = result;
      clearCloneFailure(card);
      return true;
    }
    const issues = Array.isArray(result?.issues) ? result.issues.filter((issue) => typeof issue === "string").join("\n").trim() : "";
    const cause = issues || "The CLI returned no clone path.";
    const failures = state.cloneFailures ??= {};
    const previous = Object.hasOwn(failures, card.id) ? failures[card.id] : undefined;
    const streak = previous?.repo === s.repo ? previous : undefined;
    const at = now();
    const count = (streak?.count ?? 0) + 1;
    const since = streak?.since ?? (count >= 3 ? at : undefined);
    failures[card.id] = { repo: s.repo, count, cause, since };
    save();
    logCloneFailure(card, s.repo, cause, at);
    if (count === 1) await say(card, "Could not create the task clone. Retrying next tick.\n" + cause);
    return false;
  }

` + failureHelpers,
  },
  {
    name: "clear a removed repository's clone failure",
    before: "    if (!repo) return false;\n    const skipped = state.repoRemovedSkips",
    after: "    if (!repo) return false;\n    if (!dry) clearCloneFailure(card);\n    const skipped = state.repoRemovedSkips",
  },
];

const timeoutEdits = [
  {
    name: "limit clone removal",
    before: String.raw`    let stdout;
    try { ({ stdout } = await execClone(cloneCLI, ["clone", ...args])); }
    catch (error) {
`,
    after: String.raw`    let stdout;
    // Every card waits for this command. Create has its own limits in the CLI; a removal must not run on forever.
    const limit = args[0] === "remove" ? { timeout: cfg.cloneRemoveTimeoutMs ?? 5 * 60_000, killSignal: "SIGKILL" } : {};
    try { ({ stdout } = await execClone(cloneCLI, ["clone", ...args], limit)); }
    catch (error) {
      if (error.killed) throw new Error("cherry-flow clone " + args.join(" ") + " timed out after " + limit.timeout / 1000 + " s");
`,
  },
];

const ownPrEdits = [
  {
    name: "read a wait for the card's own PR as done",
    before: "  async function cloneCommand(args) {\n",
    after: String.raw`  // task-clone kit revision 4
  // A builder that waits for its own pull request to merge has finished: only the review gets it merged. Parked, it would wait
  // forever, or ask for a merge nobody reviewed.
  async function builderResult(s, reply) {
    const r = parseResult(reply);
    if (r.kind !== "blocked" || r.reason !== "dependency" || s.promote || s.stage || /\bapprov/i.test(r.text)) return r;
    const named = [...r.text.matchAll(/https:\/\/github\.com\/([\w.-]+\/[\w.-]+)\/pull\/(\d+)|(?:\bPR\s*#?|#)(\d+)\b/gi)]
      .map(([, repo, number, short]) => "https://github.com/" + (repo || s.repo) + "/pull/" + (number || short));
    const url = named[0];
    if (new Set(named).size !== 1 || prRepo(url).toLowerCase() !== s.repo.toLowerCase()) return r;
    if (url !== s.pr) {
      const { stdout } = await execClone("gh", ["pr", "view", url, "--json", "headRefName", "-q", ".headRefName"], { timeout: 30_000 });
      if (stdout.trim() !== "dsp/" + s.shortLink) return r;
    }
    log({ card: s.shortLink, note: "waits for its own PR; sent to review: " + url });
    return { kind: "pr", url };
  }

  async function cloneCommand(args) {
`,
  },
  {
    name: "builder result",
    before: "      const r = parseResult(reply);\n      if (r.kind !== \"none\" && r.kind !== \"pr\" && s.cloneBuilder)",
    after: "      const r = await builderResult(s, reply);\n      if (r.kind !== \"none\" && r.kind !== \"pr\" && s.cloneBuilder)",
  },
];

const createStart = "  async function createTaskClone(card, s, { correction = false } = {}) {\n";
const sweepEdits = [
  {
    name: "sweep left-over task clones",
    before: createStart,
    after: String.raw`  // Removes the task clones no round will: a card moved by hand, a PR merged or closed during review, a clone once kept for work
  // since sent. Every card waits for this, so no clone can be created while it runs.
  async function sweepTaskClones() {
    const hour = 60 * 60_000;
    if (dry || now() - (state.cloneSweepAt ?? 0) < hour) return;
    state.cloneSweepAt = now();
    save();
    const ended = (s) => s.phase === "done" || s.phase === "stopped";
    const cards = Object.values(state.cards);
    // An agent can still be at work in the clone of a card moved to Done by hand, so that clone waits a day.
    const keep = cards.filter((s) => s.shortLink && (!ended(s) || (s.clone && now() - (s.phaseAt ?? 0) < 24 * hour)));
    let results;
    try {
      const args = ["clone", "sweep", ...keep.flatMap((s) => ["--keep", s.shortLink])];
      const { stdout } = await execClone(cloneCLI, args, { timeout: 5 * 60_000, killSignal: "SIGKILL", maxBuffer: 16 * 1024 * 1024 })
        .catch((error) => { if (error.killed || !error.stdout) throw error; return error; });
      results = JSON.parse(stdout).results ?? [];
    } catch (error) {
      log({ note: "clone sweep failed: " + error.message.slice(0, 300) });
      return;
    }
    const gone = new Set(results.filter((entry) => entry.status === "removed").map((entry) => entry.path));
    for (const s of cards) if (gone.has(s.clone?.path)) delete s.clone;
    save();
    const count = (status) => results.filter((entry) => entry.status === status).length;
    if (results.length) log({ note: "clone sweep: " + gone.size + " removed, " + count("unsent") + " kept, " + count("failed") + " failed" });
  }

` + createStart,
  },
];
const sweepCall = "    await sweepTaskClones();\n";
// Another kit adds lines at the top of the real tick, so the call follows a line of this kit.
const tickStart = "    const removedRepos = removedReposForTick();\n";

// Added after the kit first shipped, so each one is put into engines that already have the rest.
// A new edit here needs a higher revision above: the app compares it to know that an installed engine is behind.
function addLater(source) {
  source = source.replace("// task-clone kit revision 3\n", "// task-clone kit revision 4\n");
  const call = source.includes("// Reduced from the dispatcher engine.")
    ? { before: fixtureTick, after: fixtureTick.replace("{\n", "{\n" + sweepCall) }
    : { before: tickStart, after: tickStart + sweepCall };
  call.name = "sweep once an hour";
  for (const edit of [...timeoutEdits, ...ownPrEdits, ...sweepEdits, call]) {
    source = replaceAnchors(source, [edit], source.includes(edit.after));
  }
  return source;
}

// The native agents kit goes in after this one and adds the clone's folder to the correction. The rest of the engine must still match.
const cloneSend = "t3.send(s.builder, checkout + prompt)";
const nativeSend = "t3.send(s.builder, checkout + prompt, { cwd: s.cloneBuilder ? s.clone?.path : undefined })";
const checkInstalled = (source, anchors) => replaceAnchors(source.replace(nativeSend, cloneSend), anchors, true);

export function patchEngine(source) {
  if (source.startsWith(currentImports)) {
    checkInstalled(source, [...runEdits, ...failureEdits]);
    return addLater(source);
  }
  if (source.startsWith(imports)) {
    checkInstalled(source, runEdits);
    return addLater(currentImports + replaceAnchors(source.slice(imports.length), failureEdits, false));
  }
  if (source.startsWith(legacyImports)) {
    return addLater(currentImports + replaceAnchors(source.slice(legacyImports.length), [...runEdits, ...failureEdits], false));
  }
  const anchors = source.startsWith("// Reduced from the dispatcher engine.") ? [...edits, fixtureEdit] : [...edits, ...fullEngineEdits];
  const patched = replaceAnchors(source, anchors, false);
  return addLater(currentImports + replaceAnchors(patched, [...runEdits, ...failureEdits], false));
}

function main([mode, engine, extra]) {
  if (!["check", "apply"].includes(mode) || !engine || extra) {
    throw new Error("usage: node patch-engine.mjs check|apply <dispatcher/lib/engine.mjs>");
  }
  const source = readFileSync(engine, "utf8");
  const patched = patchEngine(source);
  if (mode === "check" || source === patched) return;

  const backup = engine + ".before-task-clone";
  // An engine that already has the kit keeps the backup of the original.
  if (![legacyImports, imports, currentImports].some((start) => source.startsWith(start))) {
    try { copyFileSync(engine, backup, constants.COPYFILE_EXCL); }
    catch (error) {
      if (error.code !== "EEXIST" || readFileSync(backup, "utf8") !== source) throw error;
    }
  }
  const staged = engine + ".task-clone." + process.pid + ".tmp";
  writeFileSync(staged, patched, { mode: statSync(engine).mode & 0o777, flag: "wx" });
  try { renameSync(staged, engine); }
  finally { rmSync(staged, { force: true }); }
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  try { main(process.argv.slice(2)); }
  catch (error) {
    console.error(error.message);
    process.exitCode = 1;
  }
}
