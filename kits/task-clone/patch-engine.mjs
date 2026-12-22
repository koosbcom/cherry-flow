#!/usr/bin/env node
import { constants, copyFileSync, readFileSync, renameSync, rmSync, statSync, writeFileSync } from "node:fs";
import { pathToFileURL } from "node:url";

const imports = `import { execFile as cloneExecFile } from "node:child_process";
import { homedir as cloneHome } from "node:os";
import { join as cloneJoin, isAbsolute as cloneIsAbsolute } from "node:path";
import { promisify as clonePromisify } from "node:util";
`;

const helpers = `  const execClone = clonePromisify(cloneExecFile);
  const cloneCLI = cloneJoin(cloneHome(), "Library/Application Support/Cherry Flow/bin/cherry-flow");
  const cloneVars = (clone) => ({ clone_path: clone?.path || "", read_paths: [] });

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
    try { result = await cloneCommand(["create", "--card", s.shortLink, "--repo", s.repo]); }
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

export function patchEngine(source) {
  const installed = source.startsWith(imports);
  const engine = installed ? source.slice(imports.length) : source;
  const anchors = engine.startsWith("// Reduced from the dispatcher engine.") ? edits : [...edits, ...fullEngineEdits];
  const patched = replaceAnchors(engine, anchors, installed);
  return installed ? source : imports + patched;
}

function main([mode, engine, extra]) {
  if (!["check", "apply"].includes(mode) || !engine || extra) {
    throw new Error("usage: node patch-engine.mjs check|apply <dispatcher/lib/engine.mjs>");
  }
  const source = readFileSync(engine, "utf8");
  const patched = patchEngine(source);
  if (mode === "check" || source === patched) return;

  const backup = engine + ".before-task-clone";
  try { copyFileSync(engine, backup, constants.COPYFILE_EXCL); }
  catch (error) {
    if (error.code !== "EEXIST" || readFileSync(backup, "utf8") !== source) throw error;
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
