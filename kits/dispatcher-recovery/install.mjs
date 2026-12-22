#!/usr/bin/env node
// Install into a dispatcher that already has the provider routing module.
import { chmodSync, copyFileSync, existsSync, mkdirSync, readFileSync, renameSync, statSync, unlinkSync, writeFileSync } from "node:fs";
import { basename, join, resolve } from "node:path";
import { spawnSync } from "node:child_process";

const hooks = {
  "providers.mjs": [
    [
      'const RAN_OUT = ',
      'import { independentReviewers, listedThreadLimit, recoveryEnabled } from "./recovery.mjs";\n\nconst RAN_OUT = ',
    ],
    [
      '    try { listed = (await t3.limits()).find((l) => l.id === tid) || null; } catch {}',
      `    try {
      const limits = await t3.limits();
      if (limits.some((l) => l.id === tid)) {
        const { instanceId } = await t3.modelSelection(tid);
        listed = listedThreadLimit(limits, tid, instanceId);
      }
    } catch {}`,
    ],
    [
      '  async function reviewer(s, rc) {',
      `  const reviewChoices = (s, rc, excluded) => independentReviewers(
    choices("verifier", rc), excluded, recoveryEnabled(fb, s.repo) ? cfg.configJson?.fallback?.verifier || [] : [],
  );
  async function reviewer(s, rc) {`,
    ],
    [
      '    return pick("verifier", rc, await authors(s));',
      '    return reviewChoices(s, rc, await authors(s)).find((c) => !isOut(c.provider)) || null;',
    ],
    [
      '    return choices("builder", rc).find((c) => c.provider !== current && !isOut(c.provider) && choices("verifier", rc).some((v) => v.provider !== c.provider && !wrote.includes(v.provider))) || null;',
      '    return choices("builder", rc).find((c) => c.provider !== current && !isOut(c.provider) && reviewChoices(s, rc, [...wrote, c.provider]).length) || null;',
    ],
    [
      '  return { on: !!fb, isOut, pick, ranOut, mark, soon, authors, reviewer, nextBuilder };',
      `  async function hasIndependentReviewer(s, rc, provider) {
    return reviewChoices(s, rc, [...await authors(s), provider]).length > 0;
  }
  return { on: !!fb, isOut, pick, ranOut, mark, soon, authors, reviewer, nextBuilder, hasIndependentReviewer };`,
    ],
  ],
  "engine.mjs": [
    [
      'import { makeProviders } from "./providers.mjs";',
      'import { makeProviders } from "./providers.mjs";\nimport { freshBuilderArgs, needsFreshBuilder, recoveryEnabled } from "./recovery.mjs";',
    ],
    [
      'import { freshBuilderArgs, needsFreshBuilder, recoveryEnabled } from "./recovery.mjs";',
      'import { freshBuilderArgs, needsFreshBuilder, recoveryEnabled } from "./recovery.mjs";\nimport { verdictRetryPrompt } from "./verdict-retry.mjs";',
    ],
    [
      '      const next = providers.pick("verifier", rc, await providers.authors(s));',
      '      const next = await providers.reviewer(s, rc);',
    ],
    [
      '  async function threadTrouble(card, s, tid, st, role) {',
      `  async function recoverBuilder(card, s, status) {
    const rc = rcOf(s);
    const worktree = s.worktree || (rc.localPath && worktreeOf(rc, s.shortLink));
    if (dry || !recoveryEnabled(cfg.fallback, s.repo) || !needsFreshBuilder(status, s, worktree, exists)) return false;
    const oldThread = s.builder;
    const selection = await t3.modelSelection(oldThread);
    if (providers.isOut(selection.instanceId) || !(await providers.hasIndependentReviewer(s, rc, selection.instanceId))) return false;
    const open = openOf(s);
    const review = open.length && prompts.findingsLedger
      ? fill(prompts.findingsLedger, { findings: findingsText(open), pr_url: s.pr, line: ledgerLine(s.ledger, s.reviews || 1) })
      : "";
    const pr = s.pr || existingPr(card.desc);
    const builder = withRules(rc, fill(prompts.builder, {
      card_url: card.shortUrl, card_title: card.name, card_desc: card.desc, repo: s.repo, base: s.base || rc.baseBranch,
      local_path: rc.localPath || "", card_id: s.shortLink,
      existing_pr: pr ? fill(prompts.existingPr, { pr_url: pr, local_path: rc.localPath || "", card_id: s.shortLink }) : "",
      step8: vaultLine(s.business) + graphifyBuild(worktree, graphifyOn(s)),
    }));
    const args = freshBuilderArgs({
      card, repo: rc, worktree, selection, decisions: await decisionsOf(card), builder, review,
    });
    s.builderRecovery = { from: oldThread };
    save(); // A launch timeout could already have started a replacement.
    let replacement;
    try {
      await act(\`settle old builder \${oldThread}\`, () => t3.settle(oldThread));
      replacement = await act(\`start recovery builder \${s.shortLink}\`, () => t3.start(args));
    }
    catch (error) { log({ card: s.shortLink, warn: \`builder recovery launch failed: \${error.message}\` }); return false; }
    s.builder = replacement;
    s.authors = [...new Set([...await providers.authors(s), selection.instanceId])];
    s.blocked = 0;
    s.nudges = 0;
    enter(s, "building");
    save();
    await say(card, \`Recovered the builder in a fresh T3 session using the existing worktree: \${replacement}.\`);
    return true;
  }

  async function threadTrouble(card, s, tid, st, role) {`,
    ],
    [
      '      else await blocked(card, s, "agent-error", st.lastError || "run failed");',
      '      else if (!(await recoverBuilder(card, s, st))) await blocked(card, s, "agent-error", st.lastError || "run failed");',
    ],
    [
      '    if (r.to === "building" && !r.requestId) s.blocked = 0;',
      '    if (r.to === "building" && !r.requestId) { s.blocked = 0; delete s.builderRecovery; } // an answer allows one more fresh session',
    ],
    [
      '      const full = await t3.read(s.verifier), v = parseVerdict(full);',
      `      const full = await t3.read(s.verifier), v = parseVerdict(full);
      const retry = !dry && recoveryEnabled(cfg.fallback, s.repo) && verdictRetryPrompt(v.kind, s, pr0.headRefOid);
      if (retry) {
        s.verdictRetried = s.verifier;
        enter(s, "verifying");
        save(); // A timed-out send may already have reached T3.
        await act(\`request corrected verdict for \${s.shortLink}\`, () => t3.send(s.verifier, retry));
        return;
      }`,
    ],
  ],
};

function replaceHook(source, before, after, file) {
  if (source.includes(after)) return source;
  if (source.split(before).length !== 2) throw new Error(`Unsupported ${file}: expected one ${before.trim()}`);
  return source.replace(before, () => after);
}

const [verb, dispatcher, ...scope] = process.argv.slice(2);
if (!["check", "apply"].includes(verb) || !dispatcher
    || (scope.length && (scope.length !== 2 || scope[0] !== "--repo" || !scope[1]))) {
  console.error("Usage: node install.mjs check|apply <dispatcher folder> [--repo owner/name]");
  process.exit(2);
}
const root = resolve(dispatcher);
const lib = join(root, "lib");
try {
  const changes = new Map();
  for (const file of ["recovery.mjs", "verdict-retry.mjs"]) {
    const helper = join(lib, file);
    const source = readFileSync(new URL(`./${file}`, import.meta.url), "utf8");
    if (existsSync(helper) && readFileSync(helper, "utf8") !== source) throw new Error(`Unsupported existing ${file}`);
    if (!existsSync(helper)) changes.set(helper, source);
  }
  for (const [file, replacements] of Object.entries(hooks)) {
    const path = join(lib, file);
    const source = readFileSync(path, "utf8");
    const next = replacements.reduce((code, [before, after]) => replaceHook(code, before, after, file), source);
    if (next !== source) changes.set(path, next);
  }
  if (scope.length) {
    const path = join(root, "config.json");
    const config = JSON.parse(readFileSync(path, "utf8"));
    if (!config.fallback) throw new Error("The dispatcher must already have fallback enabled");
    const repos = config.fallback.recoveryRepos;
    if (repos && (repos.length !== 1 || repos[0] !== scope[1])) throw new Error("A different recovery repo scope is already configured");
    if (!repos) {
      config.fallback.recoveryRepos = [scope[1]];
      changes.set(path, JSON.stringify(config, null, 2) + "\n");
    }
  }
  for (const [path, code] of changes) {
    if (!path.endsWith(".mjs")) continue;
    const syntax = spawnSync(process.execPath, ["--input-type=module", "--check"], { input: code, encoding: "utf8" });
    if (syntax.status !== 0) throw new Error(`Invalid patched ${path}\n${syntax.stderr}`);
  }
  if (verb === "apply" && changes.size) {
    const backup = join(root, `backup-provider-recovery-${Date.now()}`);
    mkdirSync(backup, { mode: 0o700 });
    const staged = [];
    try {
      for (const [path, code] of changes) {
        const name = basename(path);
        const mode = existsSync(path) ? statSync(path).mode & 0o777 : 0o600;
        if (existsSync(path)) copyFileSync(path, join(backup, name));
        const temp = join(backup, `new-${name}`);
        writeFileSync(temp, code, { mode });
        chmodSync(temp, mode);
        staged.push([temp, path]);
      }
      for (const [temp, path] of staged) renameSync(temp, path);
    } catch (error) {
      for (const [temp, path] of staged) {
        if (existsSync(temp)) continue;
        const original = join(backup, basename(path));
        if (existsSync(original)) renameSync(original, path);
        else unlinkSync(path);
      }
      throw error;
    }
    console.log(`Installed dispatcher recovery. Backup: ${backup}`);
  } else {
    console.log(changes.size ? "Dispatcher supports recovery installation." : "Dispatcher recovery is already installed.");
  }
} catch (error) {
  console.error(error.message);
  process.exitCode = 1;
}
