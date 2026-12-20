#!/usr/bin/env bash
# Repoints the remove-t3 specs B and C at Cherry Flow's dispatcher folder, its new launchd label and bin/slot-run.sh.
#   repoint-remove-t3.sh <specs dir>    the folder holding B-dispatcher.md and C-openbot-cutover-uninstall.md
# Lines that start with "> history:" stay as written. Running it twice changes nothing.
# Only its owner runs it on the real specs; the tests run it on invented copies.
set -euo pipefail
[[ $# -eq 1 && -d "$1" ]] || { echo "usage: repoint-remove-t3.sh <specs dir>" >&2; exit 1; }
for f in B-dispatcher.md C-openbot-cutover-uninstall.md; do
  [[ -f "$1/$f" ]] || { echo "$f not found in $1" >&2; exit 1; }
done

node - "$1" <<'JS'
const { readFileSync, renameSync, writeFileSync } = require("node:fs");
const { join } = require("node:path");

const dir = process.argv[2];
const NEWD = "Library/Application Support/Cherry Flow/dispatcher";
// The old folder or slot-run.sh, with the rest of the path up to a space, quote, backtick, glob or brace.
const OLD_PATH = /(~|\$HOME)\/OpenBot\/scripts\/(dispatcher|slot-run\.sh)([^\s`'"{}*$]*)/g;
// OpenBot's own docs also name the helper relative to ~/OpenBot, as scripts/slot-run.sh.
const BARE_SLOT_RUN = /(?<![\w./~$-])scripts\/slot-run\.sh()/g;
const OLD_LABEL = /com\.([A-Za-z0-9_-]+)\.openbot-dispatcher/g;

const target = (what, tail) => (what === "dispatcher" ? NEWD : `${NEWD}/bin/slot-run.sh`) + tail;

// Inside a code span that holds more than the path, the path is shell: "$HOME/..." in double quotes, because the
// new folder has spaces and ~ does not expand inside quotes. A bare path, in prose or alone in a span, is a name: ~/...
function repointPaths(line) {
  const parts = line.split("`");
  return parts.map((part, i) => {
    const code = i % 2 === 1 && i < parts.length - 1;
    const swap = (m, what, tail, at, whole) => {
      const shell = code && whole.trim() !== m;
      if (!shell) return `~/${target(what, tail)}`;
      if (whole[at - 1] === '"') return `$HOME/${target(what, tail)}`;
      return `"$HOME/${target(what, tail)}"`;
    };
    return part
      .replace(OLD_PATH, (m, _home, what, tail, at, whole) => swap(m, what, tail, at, whole))
      .replace(BARE_SLOT_RUN, (m, _none, at, whole) => swap(m, "slot-run.sh", "", at, whole));
  }).join("`");
}

// C §9's runbook steps 7 and 13 name install.sh bare; they get the full, quoted command.
function runbookStep(line) {
  return line.replace(/`install\.sh (check|dry|live|stop)`/g, (_m, verb) => `\`bash "$HOME/${NEWD}/install.sh" ${verb}\``);
}

for (const file of ["B-dispatcher.md", "C-openbot-cutover-uninstall.md"]) {
  const path = join(dir, file);
  const before = readFileSync(path, "utf8");
  let section = "";
  let changed = 0;
  const after = before.split("\n").map((line) => {
    if (/^## /.test(line)) section = line;
    if (line.startsWith("> history:")) return line;
    let out = repointPaths(line).replace(OLD_LABEL, "com.$1.cherry-flow-dispatcher");
    if (file.startsWith("C-") && /^## 9\b/.test(section) && /^(7|13)\. /.test(line)) out = runbookStep(out);
    if (out !== line) changed++;
    return out;
  }).join("\n");
  if (after !== before) {
    writeFileSync(`${path}.repoint-tmp`, after);
    renameSync(`${path}.repoint-tmp`, path);
  }
  console.log(`${file}: ${changed} line(s) repointed`);
}
JS
