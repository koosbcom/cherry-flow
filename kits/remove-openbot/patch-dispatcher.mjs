#!/usr/bin/env node
// Points the dispatcher's graphify and slot-run paths at the Cherry Flow folder, by exact anchors only (spec R5).
//   patch-dispatcher.mjs check <dir>   checks every anchor, writes nothing
//   patch-dispatcher.mjs apply <dir>   checks, then writes each changed file through a temp file and a rename
// Failures go to stderr, one line each (`<file>: anchor <n> missing|found <k> times`), and exit 1. A folder that is
// already patched prints `already patched` and exits 1. The dispatcher reads these lines, so they stay English.
import { chmodSync, existsSync, readFileSync, renameSync, statSync, writeFileSync } from "node:fs";
import { join } from "node:path";

const NEW_HOME = "Library/Application Support/Cherry Flow/dispatcher/bin";
const OLD_GRAPHIFY = "~/OpenBot/scripts/graphify-card.sh";
const NEW_GRAPHIFY = `~/${NEW_HOME}/graphify-card.sh`;
const OLD_SLOT_RUN = "~/OpenBot/scripts/slot-run.sh";
const NEW_SLOT_RUN = `"$HOME/${NEW_HOME}/slot-run.sh"`;

// lib/engine.mjs: the core.mjs import that brings expandHome, then the two graphify lines.
const E_IMPORT = /^import \{[^}]*\bexpandHome\b[^}]*\} from "\.\/core\.mjs";$/;
const E_BUILD = "  const graphifyBuild = (worktree, on) => on ? ";
const E_VERIFY = "  const graphifyVerify = (worktree, on) => on ? ";
const E_OLD_CMD = "${cfg.graphify.script} ${worktree}";
const E_NEW_CMD = "${graphifyCmd()} ${worktree}";
const E_HELPERS = [
  "  // Spaced paths (Application Support, Cherry Flow) reach the model as one shell word: expanded first, since ~ does not expand inside quotes.",
  "  const shq = (s) => `'${String(s).replace(/'/g, `'\\\\''`)}'`;",
  "  const graphifyCmd = () => shq(expandHome(cfg.graphify.script));",
];

const CONFIG_OLD = `"script": "${OLD_GRAPHIFY}"`;
const CONFIG_NEW = `"script": "${NEW_GRAPHIFY}"`;
const STAGES_OLD = "/~\\/OpenBot\\/scripts\\/graphify-card\\.sh /";
const STAGES_NEW = "/'\\/[^']*graphify-card\\.sh' /";

const count = (text, needle) => text.split(needle).length - 1;
const exactlyOnce = (file, n, k, bad) => { if (k !== 1) bad.push(`${file}: anchor ${n} ${k === 0 ? "missing" : `found ${k} times`}`); return k === 1; };

// Each patcher takes the file's text and returns {patched: true} when the change is already there,
// {failures} when an anchor does not match, or {text} with the new content.
function patchEngine(text, file) {
  if (text.includes("const graphifyCmd = ")) return { patched: true };
  const lines = text.split("\n");
  const bad = [];
  const hits = (pred) => lines.reduce((acc, l, i) => (pred(l) ? [...acc, i] : acc), []);
  exactlyOnce(file, 1, hits((l) => E_IMPORT.test(l)).length, bad);
  const build = hits((l) => l.startsWith(E_BUILD) && count(l, E_OLD_CMD) === 1);
  const verify = hits((l) => l.startsWith(E_VERIFY) && count(l, E_OLD_CMD) === 1);
  exactlyOnce(file, 2, build.length, bad);
  exactlyOnce(file, 3, verify.length, bad);
  if (bad.length) return { failures: bad };
  const out = [];
  lines.forEach((l, i) => {
    if (i === build[0]) out.push(...E_HELPERS, l.replace(E_OLD_CMD, E_NEW_CMD));
    else if (i === verify[0]) out.push(l.replace(E_OLD_CMD, E_NEW_CMD));
    else out.push(l);
  });
  return { text: out.join("\n") };
}

function patchPrompt(text, file) {
  if (!text.includes(OLD_SLOT_RUN)) return text.includes(NEW_SLOT_RUN) ? { patched: true } : { failures: [`${file}: anchor 1 missing`] };
  return { text: text.split(OLD_SLOT_RUN).join(NEW_SLOT_RUN) };
}

// Only graphify.script changes; the rest of the JSON keeps its bytes, so key order and indent stay as they were.
function patchConfig(text, file) {
  let json;
  try { json = JSON.parse(text); } catch { return { failures: [`${file}: anchor 1 missing (not JSON)`] }; }
  if (json.graphify?.script === NEW_GRAPHIFY) return { patched: true };
  const bad = [];
  if (json.graphify?.script !== OLD_GRAPHIFY) bad.push(`${file}: anchor 1 missing`);
  else exactlyOnce(file, 1, count(text, CONFIG_OLD), bad);
  if (bad.length) return { failures: bad };
  return { text: text.replace(CONFIG_OLD, CONFIG_NEW) };
}

function patchStages(text, file) {
  if (!text.includes(STAGES_OLD)) return text.includes(STAGES_NEW) ? { patched: true } : { failures: [`${file}: anchor 1 missing`] };
  return { text: text.split(STAGES_OLD).join(STAGES_NEW) };
}

const FILES = [
  ["lib/engine.mjs", patchEngine],
  ["prompts/builder.md", patchPrompt],
  ["prompts/verifier.md", patchPrompt],
  ["prompts/verifierRecheck.md", patchPrompt],
  ["config.json", patchConfig],
  ["test/stages.test.mjs", patchStages],
];

/// {failures} or {already} or {writes: [[path, text]]}; reads only.
function plan(dir) {
  const failures = [], writes = [];
  for (const [file, patch] of FILES) {
    const path = join(dir, file);
    if (!existsSync(path)) { failures.push(`${file}: missing file`); continue; }
    const r = patch(readFileSync(path, "utf8"), file);
    if (r.failures) failures.push(...r.failures);
    else if (r.text !== undefined) writes.push([path, r.text]);
  }
  if (failures.length) return { failures };
  return writes.length ? { writes } : { already: true };
}

function fail(lines) {
  for (const l of lines) process.stderr.write(l + "\n");
  process.exit(1);
}

function main([verb, dir]) {
  if (!["check", "apply"].includes(verb) || !dir) fail(["usage: patch-dispatcher.mjs check|apply <dir>"]);
  const p = plan(dir);
  if (p.failures) fail(p.failures);
  if (p.already) fail(["already patched"]);
  if (verb === "check") {
    console.log(`anchors found, ${p.writes.length} files to patch in ${dir}`);
    return;
  }
  // Every file is checked before the first write; each one is then whole and old or whole and patched.
  for (const [path, text] of p.writes) {
    const tmp = `${path}.remove-openbot-tmp`;
    writeFileSync(tmp, text);
    chmodSync(tmp, statSync(path).mode & 0o7777);
    renameSync(tmp, path);
    console.log(`patched ${path}`);
  }
}

main(process.argv.slice(2));
