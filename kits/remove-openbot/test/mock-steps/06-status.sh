#!/usr/bin/env bash
# Status checks: OFF on a fresh tree with old job loaded, UNKNOWN when old job is down,
# ON when moved with new job running, and undo deadline line when a backup exists.
set -euo pipefail
# shellcheck source=../mock-lib.sh
source "$KIT/test/mock-lib.sh"

# 1. Fresh tree with old job loaded -> OFF.
new_tree
start_old_job
out="$(bash "$KIT/apply.sh" status)"
assert_eq "$out" "OFF" "status reads OFF on a fresh tree with old job loaded"

# 2. Fresh tree without old job loaded -> UNKNOWN <reason>.
new_tree
out="$(bash "$KIT/apply.sh" status)"
case "$out" in
  "UNKNOWN "?*) ;;
  *) echo "FAIL: expected 'UNKNOWN <reason>' without old job, got: $out" >&2; exit 1 ;;
esac

# 3. Old job booted out -> UNKNOWN <reason>.
new_tree
start_old_job
"$LAUNCHCTL" bootout "gui/$(id -u)/$OLD_LABEL"
out="$(bash "$KIT/apply.sh" status)"
case "$out" in
  "UNKNOWN "?*) ;;
  *) echo "FAIL: expected 'UNKNOWN <reason>' after bootout, got: $out" >&2; exit 1 ;;
esac

# 4. Moved tree with new job running -> ON; with backup -> adds undo available until <date + 7d>.
new_tree
mv "$OLDD" "$NEWD"
ln -s "$NEWD" "$OLDD"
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
out="$(bash "$KIT/apply.sh" status)"
assert_eq "$out" "ON" "status reads ON when symlinked to NEWD and new label is running"

mkdir -p "$CF_SUPPORT/backups/remove-openbot-20261220-103000"
out="$(bash "$KIT/apply.sh" status)"
assert_eq "$(printf '%s\n' "$out" | head -n 1)" "ON" "status first line stays ON with backup"
assert_contains "$out" "undo available until 2026-12-27" "status appends 7-day undo deadline"

step_ok "status reads OFF on a fresh tree"
