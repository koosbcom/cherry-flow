#!/usr/bin/env node
// Builds the dispatcher's bin/ helpers from the live OpenBot ones, by exact anchors only.
//   patch-helpers.mjs check <scripts dir> <bin dir>   checks every anchor, writes nothing
//   patch-helpers.mjs apply <scripts dir> <bin dir>   writes slot-run.sh, graphify-card.sh (755) and slots.conf, or nothing
// The patched helpers use absolute $HOME paths, so they act the same when called through a symlink.
// check and apply print one stderr line per failure and exit 1; the dispatcher kit reads those lines, so they stay English.
import { chmodSync, existsSync, mkdirSync, readFileSync, renameSync, writeFileSync } from "node:fs";
import { join } from "node:path";

const CF = "Library/Application Support/Cherry Flow";
const OLD_RUN = "~/OpenBot/scripts/slot-run.sh";
const NEW_RUN = `"$HOME/${CF}/dispatcher/bin/slot-run.sh"`;
const SLOTS_COMMENT = "# Cherry Flow slot cap: one line SLOTS=<n>, set from measurement";

// Each anchor: how a line matches (whole line or line start) and what it becomes.
const ANCHORS = {
  "slot-run.sh": [
    { line: `# Usage: ${OLD_RUN} <command> [args...]`, to: `# Usage: ${NEW_RUN} <command> [args...]` },
    { line: `#   e.g. ${OLD_RUN} mvn -o verify`, to: `#   e.g. ${NEW_RUN} mvn -o verify` },
    { line: `# Status: ${OLD_RUN} --status`, to: `# Status: ${NEW_RUN} --status` },
    { line: `BASE="\${HOME}/.openbot-slots"`, to: `BASE="\${HOME}/${CF}/slots"` },
    // The live line carries a trailing comment; it is kept. Only blanks and a comment may follow the assignment.
    { start: `CONF="\${HOME}/OpenBot/scripts/slots.conf"`, rest: /^(?:[ \t]+(?:#.*)?)?$/, to: `CONF="\${HOME}/${CF}/dispatcher/bin/slots.conf"` },
  ],
  "graphify-card.sh": [
    { line: `cfg="$HOME/OpenBot/scripts/dispatcher/config.json"`, to: `cfg="$HOME/${CF}/dispatcher/config.json"` },
  ],
};

function readOrFail(dir, name, failures) {
  const p = join(dir, name);
  if (!existsSync(p)) { failures.push(`${name}: not found in ${dir}`); return null; }
  // latin1 maps each byte to one char and back, so bytes outside the anchors (all ASCII) are kept as they are.
  return readFileSync(p, "latin1");
}

/// The patched text of one script, with failures for every anchor not found exactly once.
function patchScript(name, text, failures) {
  const lines = text.split("\n");
  for (const a of ANCHORS[name]) {
    const anchor = a.line ?? a.start;
    const hits = lines.flatMap((l, i) => ((a.line !== undefined ? l === a.line : l.startsWith(a.start) && a.rest.test(l.slice(a.start.length))) ? [i] : []));
    if (hits.length !== 1) {
      failures.push(hits.length === 0 ? `${name}: missing: ${anchor}` : `${name}: found ${hits.length} times, expected 1: ${anchor}`);
      continue;
    }
    lines[hits[0]] = a.to + lines[hits[0]].slice(anchor.length);
  }
  const out = lines.join("\n");
  lines.forEach((l, i) => { if (/openbot/i.test(l) && !failures.some((f) => f.startsWith(`${name}:`))) failures.push(`${name}: line ${i + 1} still names OpenBot after the patch`); });
  return out;
}

/// slots.conf: the SLOTS= line (trailing blanks and comment allowed) byte for byte; a comment line, indented or not, naming OpenBot becomes Cherry Flow's comment.
function patchSlots(text, failures) {
  const lines = text.split("\n");
  const slots = lines.filter((l) => /^SLOTS=\d+(?:[ \t]+(?:#.*)?)?$/.test(l));
  if (slots.length !== 1) failures.push(slots.length === 0 ? "slots.conf: missing: SLOTS=<n>" : `slots.conf: found ${slots.length} times, expected 1: SLOTS=<n>`);
  const out = lines.map((l) => (/^[ \t]*#/.test(l) && /openbot/i.test(l) ? SLOTS_COMMENT : l));
  out.forEach((l, i) => { if (/openbot/i.test(l)) failures.push(`slots.conf: line ${i + 1} still names OpenBot after the patch`); });
  return out.join("\n");
}

function build(scripts) {
  const failures = [];
  const files = {};
  for (const name of Object.keys(ANCHORS)) {
    const text = readOrFail(scripts, name, failures);
    if (text !== null) files[name] = patchScript(name, text, failures);
  }
  const conf = readOrFail(scripts, "slots.conf", failures);
  if (conf !== null) files["slots.conf"] = patchSlots(conf, failures);
  return { failures, files };
}

// Temp file beside the target, then rename, so a reader never sees half a file.
function writeAtomic(path, text, mode) {
  const tmp = `${path}.tmp-${process.pid}`;
  writeFileSync(tmp, text, "latin1");
  chmodSync(tmp, mode);
  renameSync(tmp, path);
}

const [verb, scripts, bin] = process.argv.slice(2);
if (!["check", "apply"].includes(verb) || !scripts || !bin) {
  console.error("usage: patch-helpers.mjs check|apply <scripts dir> <bin dir>");
  process.exit(2);
}
const { failures, files } = build(scripts);
if (failures.length) {
  for (const f of failures) console.error(f);
  process.exit(1);
}
if (verb === "apply") {
  mkdirSync(bin, { recursive: true });
  writeAtomic(join(bin, "slot-run.sh"), files["slot-run.sh"], 0o755);
  writeAtomic(join(bin, "graphify-card.sh"), files["graphify-card.sh"], 0o755);
  writeAtomic(join(bin, "slots.conf"), files["slots.conf"], 0o644);
  console.log(`patched slot-run.sh, graphify-card.sh and slots.conf into ${bin}`);
} else {
  console.log("all anchors found once");
}
