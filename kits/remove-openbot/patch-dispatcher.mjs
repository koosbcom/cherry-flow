#!/usr/bin/env node
// Points the dispatcher's graphify and slot-run paths at the Cherry Flow folder, by exact anchors only (spec R5).
//   patch-dispatcher.mjs check <dir>   checks every anchor, writes nothing
//   patch-dispatcher.mjs apply <dir>   checks, then writes each changed file through a temp file and a rename
// Failures go to stderr, one line each (`<file>: anchor <n> missing|found <k> times`), and exit 1. A folder that is
// already patched prints `already patched` and exits 1. The dispatcher reads these lines, so they stay English.
import { chmodSync, existsSync, readFileSync, renameSync, statSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { randomUUID } from "node:crypto";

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
  const lines = text.split("\n");
  const hits = (pred) => lines.reduce((acc, l, i) => (pred(l) ? [...acc, i] : acc), []);
  const build = hits((l) => l.startsWith(E_BUILD));
  const verify = hits((l) => l.startsWith(E_VERIFY));
  const sum = (idx, needle) => idx.reduce((n, i) => n + count(lines[i], needle), 0);
  if (/\b(shq|graphifyCmd)\b/.test(text)) {
    // Patched only when each helper is there once and each graphify line runs graphifyCmd() once and the old command nowhere.
    const done = E_HELPERS.slice(1).every((h) => hits((l) => l === h).length === 1)
      && build.length === 1 && verify.length === 1
      && sum(build, E_OLD_CMD) + sum(verify, E_OLD_CMD) === 0 && sum(build, E_NEW_CMD) === 1 && sum(verify, E_NEW_CMD) === 1;
    return done ? { patched: true } : { failures: [`${file}: partly patched (shq, graphifyCmd and the two graphify lines do not all match the patch)`] };
  }
  const bad = [];
  exactlyOnce(file, 1, hits((l) => E_IMPORT.test(l)).length, bad);
  // Counted per occurrence, not per line, so a command pasted twice on one line is a duplicate too.
  exactlyOnce(file, 2, sum(build, E_OLD_CMD), bad);
  exactlyOnce(file, 3, sum(verify, E_OLD_CMD), bad);
  if (bad.length) return { failures: bad };
  const b = build.find((i) => lines[i].includes(E_OLD_CMD)), v = verify.find((i) => lines[i].includes(E_OLD_CMD));
  const out = [];
  lines.forEach((l, i) => {
    if (i === b) out.push(...E_HELPERS, l.replace(E_OLD_CMD, E_NEW_CMD));
    else if (i === v) out.push(l.replace(E_OLD_CMD, E_NEW_CMD));
    else out.push(l);
  });
  return { text: out.join("\n") };
}

function patchPrompt(text, file) {
  if (!text.includes(OLD_SLOT_RUN)) return text.includes(NEW_SLOT_RUN) ? { patched: true } : { failures: [`${file}: anchor 1 missing`] };
  return { text: text.split(OLD_SLOT_RUN).join(NEW_SLOT_RUN) };
}

// Only graphify.script changes; the rest of the JSON keeps its bytes, so key order and indent stay as they were.
// Each `"script": "<old>"` in the text is tried in turn; the one that counts is the one whose change leaves exactly
// graphify.script different, so a same value under another key is never touched.
function patchConfig(text, file) {
  let json;
  try { json = JSON.parse(text); } catch { return { failures: [`${file}: anchor 1 missing (not JSON)`] }; }
  if (json.graphify?.script === NEW_GRAPHIFY) return { patched: true };
  if (json.graphify?.script !== OLD_GRAPHIFY) return { failures: [`${file}: anchor 1 missing`] };
  const want = structuredClone(json);
  want.graphify.script = NEW_GRAPHIFY;
  const oldLit = JSON.stringify(OLD_GRAPHIFY), newLit = JSON.stringify(NEW_GRAPHIFY);
  const fits = [];
  for (const m of text.matchAll(/"script"\s*:\s*"~\/OpenBot\/scripts\/graphify-card\.sh"/g)) {
    const at = m.index + m[0].length - oldLit.length;
    const next = text.slice(0, at) + newLit + text.slice(at + oldLit.length);
    try { if (JSON.stringify(JSON.parse(next)) === JSON.stringify(want)) fits.push(next); } catch { /* not this one */ }
  }
  const bad = [];
  if (!exactlyOnce(file, 1, fits.length, bad)) return { failures: bad };
  return { text: fits[0] };
}

function patchStages(text, file) {
  const k = count(text, STAGES_OLD);
  if (k === 0 && text.includes(STAGES_NEW)) return { patched: true };
  const bad = [];
  if (!exactlyOnce(file, 1, k, bad)) return { failures: bad };
  return { text: text.replace(STAGES_OLD, STAGES_NEW) };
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
    // A temp name of its own beside the target (same folder, so the rename stays on one disk), created exclusively.
    const tmp = `${path}.remove-openbot-${process.pid}-${randomUUID()}.tmp`;
    writeFileSync(tmp, text, { flag: "wx" });
    chmodSync(tmp, statSync(path).mode & 0o7777);
    renameSync(tmp, path);
    console.log(`patched ${path}`);
  }
}

main(process.argv.slice(2));
