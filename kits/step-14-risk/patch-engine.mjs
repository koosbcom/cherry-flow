#!/usr/bin/env node
// Patches the dispatcher's lib/engine.mjs for the step-14 risk hook, by exact anchors only.
//   patch-engine.mjs check <engine.mjs>            checks A1 to A5, writes nothing
//   patch-engine.mjs apply <engine.mjs>            applies all five or nothing
//   patch-engine.mjs undo  <engine.mjs> [backup]   puts the backed-up bytes back
// check and apply print one stderr line per failure and exit 1; the dispatcher reads those lines, so they stay English.
import { chmodSync, copyFileSync, existsSync, readdirSync, readFileSync, renameSync, statSync, writeFileSync } from "node:fs";
import { basename, dirname, join } from "node:path";

const A1 = `import { repoOf, businessOf as businessOfTitle,`;
const A2 = `  async function tick() {`;
const A3_START = `      if (rc.mergeOnGreen) {`;
const A3_END = "        return finish(card, s, `Verifier PASS, level A, CI green. Merged ${s.pr} at ${short(pr.headRefOid)}.`);";
const A3_CLOSE = `      }`;
const A4_START = "      await say(card, `Sergio ask: approve to ship. Verifier PASS on";
const A4_END = "If the head changes first, I re-verify.`);";
const A5 = `      if (rcOf(s).mergeOnGreen) await mergeIfGreen(card, s, pr);`;

// The engine's own folder is lib/; the hook's files (auto-merge-locks.json) live one level up.
// Aliased names, so the patch cannot collide with what the engine already imports or declares.
const A1_BEFORE = [
  `import { createRiskHook } from "./riskHook.mjs";`,
  `import * as riskCore from "./core.mjs";`,
  `import { fileURLToPath as riskFileURLToPath } from "node:url";`,
  `const RISK_DISPATCHER_DIR = riskFileURLToPath(new URL("..", import.meta.url)).replace(/\\/$/, "");`,
];
const A2_BEFORE = `  const riskHook = createRiskHook({ cfg, gh, say, log, rcOf, dir: RISK_DISPATCHER_DIR, autoMergeAllowed: riskCore.autoMergeAllowed });`;
const A2_AFTER = `    await riskHook.tick(state.cards);`;
const A3_NEW = [
  `      const g = await riskHook.gateAndMerge(card, s, pr);`,
  `      if (g.merged) return finish(card, s, g.cardText);`,
  `      if (g.waiting) return;`,
];
const A4_NEW_END = "If the head changes first, I re-verify.${g.askSuffix || \"\"}`);";
const A5_NEW = `      { const g = await riskHook.gateAndMerge(card, s, pr); if (g.merged) return finish(card, s, g.cardText); }`;

const prefix = (anchor) => anchor.trim().slice(0, 60);

/// Finds A1 to A5 in the engine's lines. Returns {failures, at} where at holds each anchor's line index.
function findAnchors(text) {
  const lines = text.split("\n");
  const failures = [];
  const at = {};
  const where = (pred) => lines.reduce((acc, l, i) => (pred(l) ? [...acc, i] : acc), []);
  const one = (name, anchor, hits) => {
    if (hits.length === 1) { at[name] = hits[0]; return true; }
    failures.push(hits.length === 0 ? `${name} missing: ${prefix(anchor)}` : `${name} found ${hits.length} times, expected 1`);
    return false;
  };

  if (text.includes("createRiskHook")) failures.push("already patched (createRiskHook present)");
  one("A1", A1, where((l) => l.startsWith(A1)));
  one("A2", A2, where((l) => l === A2));

  const starts = where((l) => l === A3_START);
  if (one("A3", A3_START, starts)) {
    const ends = where((l) => l === A3_END);
    if (ends.length !== 1) {
      failures.push(ends.length === 0 ? `A3 missing: ${prefix(A3_END)}` : `A3 found ${ends.length} times, expected 1`);
    } else if (ends[0] <= starts[0] || lines[ends[0] + 1] !== A3_CLOSE) {
      failures.push(`A3 missing: ${prefix(A3_END)} followed by its closing brace`);
    } else {
      at.A3end = ends[0] + 1;
    }
  }

  one("A4", A4_START, where((l) => l.startsWith(A4_START) && l.endsWith(A4_END)));
  one("A5", A5, where((l) => l === A5));
  if (at.A3 !== undefined && at.A4 !== undefined && at.A4 < at.A3) failures.push("A4 found before A3, expected after");
  return { failures, at, lines };
}

/// The patched text, or {failures} when any anchor does not match.
function patchText(text) {
  const { failures, at, lines } = findAnchors(text);
  if (failures.length) return { failures };
  const out = [];
  lines.forEach((l, i) => {
    if (i === at.A1) out.push(...A1_BEFORE, l);
    else if (i === at.A2) out.push(A2_BEFORE, l, A2_AFTER);
    else if (i === at.A3) out.push(...A3_NEW);
    else if (i > at.A3 && i <= at.A3end) { /* the old block goes */ }
    else if (i === at.A4) out.push(l.slice(0, l.length - A4_END.length) + A4_NEW_END);
    else if (i === at.A5) out.push(A5_NEW);
    else out.push(l);
  });
  return { text: out.join("\n") };
}

/// The newest backup-step14-*/lib/engine.mjs in the dispatcher folder above lib/.
function newestBackup(engine) {
  const root = dirname(dirname(engine));
  const dirs = readdirSync(root).filter((n) => n.startsWith("backup-step14-")).sort();
  for (const d of dirs.reverse()) {
    const p = join(root, d, "lib", basename(engine));
    if (existsSync(p)) return p;
  }
  return undefined;
}

function fail(lines) {
  for (const l of lines) process.stderr.write(l + "\n");
  process.exit(1);
}

function main([verb, engine, backup]) {
  if (!["check", "apply", "undo"].includes(verb) || !engine) {
    fail(["usage: patch-engine.mjs check|apply|undo <engine.mjs> [backup]"]);
  }
  if (verb === "undo") {
    const from = backup || newestBackup(engine);
    if (!from || !existsSync(from)) fail([`no backup found for ${engine}`]);
    copyFileSync(from, engine);
    console.log(`restored ${engine} from ${from}`);
    return;
  }
  if (!existsSync(engine)) fail([`engine not found: ${engine}`]);
  const text = readFileSync(engine, "utf8");
  const { failures, text: patched } = patchText(text);
  if (failures) fail(failures);
  if (verb === "check") {
    console.log(`A1-A5 found once each in ${engine}`);
    return;
  }
  // Write beside the engine, then rename: the engine is either whole and old or whole and patched.
  const tmp = `${engine}.step14-tmp`;
  writeFileSync(tmp, patched);
  chmodSync(tmp, statSync(engine).mode & 0o7777);
  renameSync(tmp, engine);
  console.log(`patched ${engine}`);
}

main(process.argv.slice(2));
