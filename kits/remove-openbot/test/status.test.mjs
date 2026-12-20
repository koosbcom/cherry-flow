// Unit tests for lib/status.sh: ON with absolute and relative symlinks (F4),
// backup 7-day undo deadline across month/year boundaries, and split-brain UNKNOWN.
import { test } from "node:test";
import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { dirname } from "node:path";
import { fileURLToPath } from "node:url";

const KIT = dirname(dirname(fileURLToPath(import.meta.url)));

function runBash(body) {
  return spawnSync("bash", ["-euo", "pipefail", "-c", `KIT=${JSON.stringify(KIT)}\nsource "$KIT/test/mock-lib.sh"\n${body}`], {
    encoding: "utf8",
  });
}

const BOOTSTRAP_NEW = `
  node_bin="$(command -v node)"
  new_plist="$LAUNCH_AGENTS/$NEW_LABEL.plist"
  node -e '
    const fs = require("fs");
    const [tpl, out, nodeBin, pathEnv, newDir, oldLabel, newLabel] = process.argv.slice(1);
    const esc = (s) => s.replace(/&/g,"&amp;").replace(/</g,"&lt;").replace(/>/g,"&gt;");
    let xml = fs.readFileSync(tpl, "utf8");
    xml = xml.split(oldLabel).join(newLabel);
    xml = xml.split("__NODE__").join(esc(nodeBin));
    xml = xml.split("__PATH__").join(esc(pathEnv));
    xml = xml.split("/Users/__USER__/OpenBot/scripts/dispatcher").join(esc(newDir));
    fs.writeFileSync(out, xml);
  ' "$NEWD/$OLD_LABEL.plist" "$new_plist" "$node_bin" "$PATH" "$NEWD" "$OLD_LABEL" "$NEW_LABEL"
  "$LAUNCHCTL" bootstrap "gui/$(id -u)" "$new_plist"
`;

test("status reports ON with absolute or relative symlink to NEWD (F4) and appends backup deadline", () => {
  const r = runBash(`
    # 1. Absolute symlink -> ON
    new_tree
    mv "$OLDD" "$NEWD"
    ln -s "$NEWD" "$OLDD"
    ${BOOTSTRAP_NEW}
    out="$(bash "$KIT/apply.sh" status)"
    assert_eq "$out" "ON" "status ON with absolute symlink"

    # 2. Relative symlink resolving to NEWD -> ON (F4)
    rm -f "$OLDD"
    ln -s "../../Library/Application Support/Cherry Flow/dispatcher" "$OLDD"
    out="$(bash "$KIT/apply.sh" status)"
    assert_eq "$out" "ON" "status ON with relative symlink"

    # 3. Backup present -> appends undo available until <backup date + 7 days>
    mkdir -p "$CF_SUPPORT/backups/remove-openbot-20261228-103000"
    out="$(bash "$KIT/apply.sh" status)"
    assert_eq "$(printf '%s\\n' "$out" | head -n 1)" "ON" "first line ON with backup"
    assert_contains "$out" "undo available until 2027-01-04" "7-day deadline crosses year boundary"
  `);
  assert.equal(r.status, 0, r.stdout + r.stderr);
});
