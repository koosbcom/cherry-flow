#!/usr/bin/env node
import { constants, copyFileSync, readFileSync, renameSync, rmSync, statSync, writeFileSync } from "node:fs";
import { pathToFileURL } from "node:url";

function replace(source, anchor, replacement, count = 1) {
  const matches = typeof anchor === "string"
    ? source.split(anchor).length - 1
    : [...source.matchAll(anchor)].length;
  if (matches !== count) throw new Error(`Expected ${count} dispatcher anchor(s) for ${anchor}, found ${matches}`);
  return typeof anchor === "string" ? source.replace(anchor, () => replacement) : source.replace(anchor, replacement);
}

export function patchEngine(source) {
  const finish = "  async function finish(card, s, how) {";
  const record = [
    "  async function finishMergedPR(card, s, how, pr = s.pr) {",
    "    if (!dry) s.mergedPr = pr.toLowerCase();",
    "    return finish(card, s, how);",
    "  }",
  ].join("\n");
  if (source.includes(record)) return source;

  let patched = replace(source, finish, record + "\n\n" + finish);
  patched = replace(patched,
    /^( +)(await|return) finish\(card, s, (`Verifier PASS[^\n]+`\);)$/gm,
    (_, indent, verb, args) => indent + verb + " finishMergedPR(card, s, " + args, 2);
  patched = replace(patched,
    /if \(g\.merged\) return finish\(card, s, g\.cardText\);/g,
    () => "if (g.merged) return finishMergedPR(card, s, g.cardText);", 2);
  if (patched.includes("const featureMerge = await tryFeatureMerge(s, pr);")) {
    patched = replace(patched,
      /if \(featureMerge\?\.text\) return finish\(card, s, featureMerge\.text\);/g,
      () => "if (featureMerge?.text) return finishMergedPR(card, s, featureMerge.text);", 2);
  }
  patched = replace(patched,
    'if (pr.state === "MERGED") { await finish(card, s, `PR merged: ${s.pr}.`); return true; }',
    'if (pr.state === "MERGED") { await finishMergedPR(card, s, `PR merged: ${s.pr}.`); return true; }');
  patched = replace(patched,
    'return finish(card, s, `PR merged: ${watch} (into ${pr.baseRefName}). Merged outside the dispatcher; closing the card.`);',
    'return finishMergedPR(card, s, `PR merged: ${watch} (into ${pr.baseRefName}). Merged outside the dispatcher; closing the card.`, watch);');
  patched = replace(patched,
    '    if (pr.state === "MERGED") {\n      delete s.wait;',
    '    if (pr.state === "MERGED") {\n      if (!dry) s.mergedPr = w.pr.toLowerCase();\n      delete s.wait;');

  patched = replace(patched, '  async function waitMet(w) {\n    const pr = await gh.reviews(w.pr);', [
    '  async function waitMet(w, s) {',
    '    const pr = await gh.reviews(w.pr);',
    '    if (pr.state === "MERGED") {',
    '      if (!dry) s.mergedPr = w.pr.toLowerCase();',
    '      return true;',
    '    }',
  ].join("\n"));
  patched = replace(patched, [
    '    if (w.needs === "mergeable") return pr.state === "MERGED" || pr.mergeable === "MERGEABLE";',
    '    if (w.needs === "merged") return pr.state === "MERGED";',
    '    if (pr.state === "MERGED") return true;',
  ].join("\n"), [
    '    if (w.needs === "mergeable") return pr.mergeable === "MERGEABLE";',
    '    if (w.needs === "merged") return false;',
  ].join("\n"));

  patched = replace(patched, '  async function tick() {', [
    '  let recordedMerges = new Set();',
    '  async function tick() {',
    '    // Use only confirmations from earlier ticks, regardless of card order.',
    '    recordedMerges = new Set(Object.values(state.cards).map((s) => s.mergedPr).filter(Boolean));',
  ].join("\n"));
  patched = replace(patched, [
    '      if (now() - (w.checkedAt || 0) < (cfg.waitCheckMinutes ?? 30) * 60e3) return;',
    '      w.checkedAt = now();',
    '      if (await waitMet(w)) {',
  ].join("\n"), [
    '      const prKey = w.pr.toLowerCase();',
    '      const recorded = recordedMerges.has(prKey);',
    '      if (!recorded && now() - (w.checkedAt || 0) < (cfg.waitCheckMinutes ?? 30) * 60e3) return;',
    '      w.checkedAt = now();',
    '      if (recorded || await waitMet(w, s)) {',
    '        const merged = recorded || s.mergedPr === prKey;',
  ].join("\n"));
  patched = replace(patched, '        if (w.needs === "mergeable") {', '        if (!merged && w.needs === "mergeable") {');
  patched = replace(patched,
    'is ${w.needs === "approved" ? `approved by ${w.by}` : "merged"}. Continue the card',
    'is ${!merged && w.needs === "approved" ? `approved by ${w.by}` : "merged"}. Continue the card');
  return replace(patched,
    'return say(card, `Dependency met (${w.pr}); builder resumed.`);',
    'return say(card, merged ? `Dependency met: ${w.pr} merged; builder resumed.` : `Dependency met (${w.pr}); builder resumed.`);');
}

function main([mode, engine]) {
  if (!engine || !["check", "apply"].includes(mode)) {
    throw new Error("usage: node patch-engine.mjs check|apply <dispatcher/lib/engine.mjs>");
  }
  const source = readFileSync(engine, "utf8");
  const patched = patchEngine(source);
  if (mode === "check" || patched === source) return;

  const backup = engine + ".before-dispatcher-merge-wake";
  try {
    copyFileSync(engine, backup, constants.COPYFILE_EXCL);
  } catch (error) {
    if (error.code !== "EEXIST" || readFileSync(backup, "utf8") !== source) throw error;
  }
  const staged = engine + `.dispatcher-merge-wake.${process.pid}.tmp`;
  writeFileSync(staged, patched, { mode: statSync(engine).mode & 0o777, flag: "wx" });
  try {
    renameSync(staged, engine);
  } finally {
    rmSync(staged, { force: true });
  }
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  try { main(process.argv.slice(2)); }
  catch (error) {
    console.error(error.message);
    process.exitCode = 1;
  }
}
