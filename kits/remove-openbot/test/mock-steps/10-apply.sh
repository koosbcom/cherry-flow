#!/usr/bin/env bash
# Mock integration tests for apply.sh apply:
#   B8   apply moves, links, swaps the job (with FAKE_SLOW_BOOTOUT=3)
#   B10  a job that never starts is rolled back
#   B10b rollback failure stops without retrying and exits 2
set -euo pipefail
# shellcheck source=../mock-lib.sh
source "$KIT/test/mock-lib.sh"

DOMAIN="gui/$(id -u)"

# --- B8: apply moves, links, swaps the job ---
new_tree
start_old_job

# Seed a legacy cap-kills.log to verify it is copied and ~/.openbot-slots is left intact (R4.e).
mkdir -p "$HOME/.openbot-slots"
printf '2026-12-19 killed pid 12345 after cap\n' > "$HOME/.openbot-slots/cap-kills.log"

old_pid="$(tr -d '[:space:]' < "$OLDD/dispatcher.lock")"
kill -0 "$old_pid"
pre_events_lines="$(wc -l < "$OLDD/events.jsonl" | tr -d ' ')"
pre_state_ns="$(node -e 'const fs=require("fs"); process.stdout.write(String(fs.statSync(process.argv[1], {bigint:true}).mtimeNs));' "$OLDD/state.json")"

b8_start_ms="$(node -e 'process.stdout.write(String(Date.now()))')"
b8_rc=0
b8_out="$(FAKE_SLOW_BOOTOUT=3 APPLY_WAIT=15 bash "$KIT/apply.sh" apply 2>&1)" || b8_rc=$?
b8_elapsed_ms="$(node -e 'process.stdout.write(String(Date.now() - Number(process.argv[1])))' "$b8_start_ms")"

assert_eq "$b8_rc" "0" "B8 apply exit code: $b8_out"
cp "$FAKE_LAUNCHCTL_LOG" "$MOCK_ROOT/b8-apply.log"
if [ "$b8_elapsed_ms" -lt 2500 ]; then
  echo "FAIL: B8 apply finished too fast (${b8_elapsed_ms}ms) for FAKE_SLOW_BOOTOUT=3" >&2
  exit 1
fi

# Old job is unloaded (print exits 113) and new job is running.
b8_old_prc=0
"$LAUNCHCTL" print "$DOMAIN/$OLD_LABEL" >/dev/null 2>&1 || b8_old_prc=$?
assert_eq "$b8_old_prc" "113" "B8 old job print exit code after apply"

# Status reports ON (first line) and a 7-day undo deadline.
status_out="$(bash "$KIT/apply.sh" status)"
assert_eq "$(printf '%s\n' "$status_out" | head -n 1)" "ON" "B8 status first line"
assert_contains "$status_out" "undo available until " "B8 status undo deadline"

# Layout: NEWD is a real directory, OLDD is a symlink to NEWD.
[ -d "$NEWD" ] && [ ! -L "$NEWD" ] || { echo "FAIL: NEWD is not a real directory: $NEWD" >&2; exit 1; }
[ -L "$OLDD" ] || { echo "FAIL: OLDD is not a symlink: $OLDD" >&2; exit 1; }
assert_eq "$(readlink "$OLDD")" "$NEWD" "B8 OLDD symlink target"

# state.json bytes are identical through both paths and mtime advanced after bootstrap.
cmp -s "$OLDD/state.json" "$NEWD/state.json" || { echo "FAIL: state.json differs between OLDD and NEWD" >&2; exit 1; }
post_state_ns="$(node -e 'const fs=require("fs"); process.stdout.write(String(fs.statSync(process.argv[1], {bigint:true}).mtimeNs));' "$NEWD/state.json")"
node -e 'if (BigInt(process.argv[1]) <= BigInt(process.argv[2])) { console.error("FAIL: state.json mtime did not advance"); process.exit(1); }' "$post_state_ns" "$pre_state_ns"

# Old dispatcher PID is gone; new dispatcher PID is alive and different.
if kill -0 "$old_pid" 2>/dev/null; then
  echo "FAIL: old dispatcher PID $old_pid still alive after apply" >&2
  exit 1
fi
new_pid="$(tr -d '[:space:]' < "$NEWD/dispatcher.lock")"
kill -0 "$new_pid" || { echo "FAIL: new dispatcher PID $new_pid not running" >&2; exit 1; }
[ "$new_pid" != "$old_pid" ] || { echo "FAIL: new PID equals old PID $old_pid" >&2; exit 1; }

# Stand-in wrote new lines to NEWD/events.jsonl.
post_events_lines="$(wc -l < "$NEWD/events.jsonl" | tr -d ' ')"
if [ "$post_events_lines" -le "$pre_events_lines" ]; then
  echo "FAIL: expected NEWD/events.jsonl lines ($post_events_lines) > pre-apply ($pre_events_lines)" >&2
  exit 1
fi

# Three helpers in OPENBOT_SCRIPTS are symlinks to NEWD/bin.
for h in slot-run.sh slots.conf graphify-card.sh; do
  [ -L "$OPENBOT_SCRIPTS/$h" ] || { echo "FAIL: $OPENBOT_SCRIPTS/$h is not a symlink" >&2; exit 1; }
  assert_eq "$(readlink "$OPENBOT_SCRIPTS/$h")" "$NEWD/bin/$h" "B8 helper symlink $h"
  [ -f "$NEWD/bin/$h" ] || { echo "FAIL: missing $NEWD/bin/$h" >&2; exit 1; }
done
[ -x "$NEWD/bin/slot-run.sh" ] || { echo "FAIL: $NEWD/bin/slot-run.sh not executable" >&2; exit 1; }
[ -x "$NEWD/bin/graphify-card.sh" ] || { echo "FAIL: $NEWD/bin/graphify-card.sh not executable" >&2; exit 1; }

# cap-kills.log copied to CF_SUPPORT/slots and legacy ~/.openbot-slots kept.
cmp -s "$HOME/.openbot-slots/cap-kills.log" "$CF_SUPPORT/slots/cap-kills.log" || { echo "FAIL: cap-kills.log not copied cleanly" >&2; exit 1; }
[ -f "$HOME/.openbot-slots/cap-kills.log" ] || { echo "FAIL: legacy ~/.openbot-slots/cap-kills.log was removed" >&2; exit 1; }

# Old plist removed from LaunchAgents; new plist valid and points at NEWD.
[ ! -e "$LAUNCH_AGENTS/$OLD_LABEL.plist" ] || { echo "FAIL: old plist still in LaunchAgents" >&2; exit 1; }
[ -f "$LAUNCH_AGENTS/$NEW_LABEL.plist" ] || { echo "FAIL: new plist missing from LaunchAgents" >&2; exit 1; }
plutil -lint "$LAUNCH_AGENTS/$NEW_LABEL.plist" >/dev/null
new_plist_xml="$(cat "$LAUNCH_AGENTS/$NEW_LABEL.plist")"
assert_contains "$new_plist_xml" "<string>$NEWD/dispatcher.mjs</string>" "B8 plist ProgramArguments[1]"
assert_contains "$new_plist_xml" "<key>WorkingDirectory</key><string>$NEWD</string>" "B8 plist WorkingDirectory"
# Strip NEWD before scanning for openbot because MOCK_ROOT itself is named "cf remove-openbot mock.*".
new_plist_no_newd="${new_plist_xml//"$NEWD"/__NEWD__}"
case "$new_plist_no_newd" in
  *__DIR__*|*OpenBot*|*openbot*)
    echo "FAIL: rendered new plist still contains __DIR__ or OpenBot" >&2
    exit 1
    ;;
esac

# Fake launchctl log order:
#   bootout old -> print old (polled until 113) -> disable old -> enable new -> bootstrap new,
#   and never a bare bootout gui/$UID without a label.
node -e '
  const fs = require("fs");
  const [logPath, domain, oldLabel, newLabel, newPlist] = process.argv.slice(1);
  const rows = fs.readFileSync(logPath, "utf8").trim().split("\n").map((l) => JSON.parse(l));
  const eq = (a, b) => a.length === b.length && a.every((v, i) => v === b[i]);

  for (const r of rows) {
    if (r[0] === "bootout" && r.length === 2 && r[1] === domain) {
      console.error("FAIL: bare bootout without label:", r);
      process.exit(1);
    }
  }

  const idxBootoutOld = rows.findIndex((r) => eq(r, ["bootout", `${domain}/${oldLabel}`]));
  const printOldIdxs = rows.map((r, i) => (eq(r, ["print", `${domain}/${oldLabel}`]) ? i : -1)).filter((i) => i > idxBootoutOld);
  const idxDisableOld = rows.findIndex((r) => eq(r, ["disable", `${domain}/${oldLabel}`]));
  const idxEnableNew = rows.findIndex((r) => eq(r, ["enable", `${domain}/${newLabel}`]));
  const idxBootstrapNew = rows.findIndex((r) => eq(r, ["bootstrap", domain, newPlist]));

  if (idxBootoutOld < 0) { console.error("FAIL: missing bootout old"); process.exit(1); }
  if (printOldIdxs.length < 2) { console.error("FAIL: expected >=2 print polls of old job during slow bootout, got", printOldIdxs.length); process.exit(1); }
  const idxLastPrintOld = printOldIdxs[printOldIdxs.length - 1];
  if (idxDisableOld < 0 || idxDisableOld < idxLastPrintOld) {
    console.error("FAIL: disable old must come after last print of old", { idxLastPrintOld, idxDisableOld });
    process.exit(1);
  }
  if (idxEnableNew < 0 || idxBootstrapNew < 0) {
    console.error("FAIL: missing enable or bootstrap of new job", { idxEnableNew, idxBootstrapNew });
    process.exit(1);
  }
  if (!(idxLastPrintOld < idxDisableOld && idxDisableOld < idxEnableNew && idxEnableNew < idxBootstrapNew)) {
    console.error("FAIL: wrong launchctl order", { idxBootoutOld, idxLastPrintOld, idxDisableOld, idxEnableNew, idxBootstrapNew });
    process.exit(1);
  }
' "$MOCK_ROOT/b8-apply.log" "$DOMAIN" "$OLD_LABEL" "$NEW_LABEL" "$LAUNCH_AGENTS/$NEW_LABEL.plist"

# Backup exists with ls-lR.txt, saved originals, and written-hashes.sha256 matching NEWD.
backup_dir="$(find "$CF_SUPPORT/backups" -maxdepth 1 -mindepth 1 -type d -name 'remove-openbot-*' | sort | tail -n 1)"
[ -n "$backup_dir" ] && [ -d "$backup_dir" ] || { echo "FAIL: backup dir missing" >&2; exit 1; }
[ -s "$backup_dir/ls-lR.txt" ] || { echo "FAIL: backup ls-lR.txt missing or empty" >&2; exit 1; }
[ -f "$backup_dir/launch-agents/$OLD_LABEL.plist" ] || { echo "FAIL: old plist missing from backup" >&2; exit 1; }
[ -s "$backup_dir/written-hashes.sha256" ] || { echo "FAIL: written-hashes.sha256 missing or empty" >&2; exit 1; }
node -e '
  const fs = require("fs");
  const path = require("path");
  const crypto = require("crypto");
  const [hashFile, newd] = process.argv.slice(1);
  const lines = fs.readFileSync(hashFile, "utf8").trim().split("\n");
  if (lines.length < 10) { console.error("FAIL: too few hashes:", lines.length); process.exit(1); }
  for (const line of lines) {
    const m = line.match(/^([0-9a-f]{64})  (.+)$/);
    if (!m) { console.error("FAIL: malformed hash line:", line); process.exit(1); }
    const full = path.join(newd, m[2]);
    const actual = crypto.createHash("sha256").update(fs.readFileSync(full)).digest("hex");
    if (actual !== m[1]) { console.error("FAIL: hash mismatch for", m[2], "expected", m[1], "actual", actual); process.exit(1); }
  }
' "$backup_dir/written-hashes.sha256" "$NEWD"

# B1 scan passes in NEWD.
( cd "$NEWD" && node --test test/no-openbot.test.mjs )

step_ok "B8 apply moves, links, swaps the job"

# --- B10: a job that never starts is rolled back ---
new_tree
start_old_job
snapshot

# fake-bin/launchctl applies FAKE_NEVER_RUNS to every bootstrap; scope it to the new job so B10
# exercises a successful rollback to the old job (B10b below keeps it global to test rollback failure).
b10_bin="$MOCK_ROOT/b10-bin"
mkdir -p "$b10_bin"
cat <<'WRAP' > "$b10_bin/launchctl"
#!/usr/bin/env bash
if [ "${FAKE_NEVER_RUNS:-0}" = "1" ] && [ "${1:-}" = "bootstrap" ] && [ "${3:-}" = "$LAUNCH_AGENTS/$OLD_LABEL.plist" ]; then
  FAKE_NEVER_RUNS=0 exec "$MOCK_FAKE_BIN/launchctl" "$@"
fi
exec "$MOCK_FAKE_BIN/launchctl" "$@"
WRAP
chmod 755 "$b10_bin/launchctl"

b10_rc=0
b10_out="$(MOCK_FAKE_BIN="$MOCK_FAKE_BIN" FAKE_NEVER_RUNS=1 APPLY_WAIT=2 LAUNCHCTL="$b10_bin/launchctl" PATH="$b10_bin:$PATH" bash "$KIT/apply.sh" apply 2>&1)" || b10_rc=$?
assert_eq "$b10_rc" "1" "B10 apply exit code when rollback succeeds: $b10_out"

status_out="$(bash "$KIT/apply.sh" status)"
assert_eq "$(printf '%s\n' "$status_out" | head -n 1)" "OFF" "B10 status after rollback"

old_print="$("$LAUNCHCTL" print "$DOMAIN/$OLD_LABEL" 2>&1)"
assert_contains "$old_print" "state = running" "B10 old job running after rollback"

new_prc=0
"$LAUNCHCTL" print "$DOMAIN/$NEW_LABEL" >/dev/null 2>&1 || new_prc=$?
assert_eq "$new_prc" "113" "B10 new job unloaded after rollback"

same_as_snapshot

b10_backup="$(find "$CF_SUPPORT/backups" -maxdepth 1 -mindepth 1 -type d -name 'remove-openbot-*' | sort | tail -n 1)"
[ -n "$b10_backup" ] && [ -d "$b10_backup" ] || { echo "FAIL: B10 backup not kept after rollback" >&2; exit 1; }
[ -d "$CF_SUPPORT/slots" ] || { echo "FAIL: B10 CF_SUPPORT/slots not kept after rollback" >&2; exit 1; }

step_ok "B10 a job that never starts is rolled back"

# --- B10b: rollback failure stops without retrying and exits 2 ---
new_tree
start_old_job

# Clear launchctl log after start_old_job so assertions count only apply + rollback calls.
: > "$FAKE_LAUNCHCTL_LOG"

b10b_rc=0
b10b_err="$(FAKE_NEVER_RUNS=1 APPLY_WAIT=2 bash "$KIT/apply.sh" apply 2>&1 >/dev/null)" || b10b_rc=$?
assert_eq "$b10b_rc" "2" "B10b apply exit code when rollback fails: $b10b_err"

b10b_backup="$(find "$CF_SUPPORT/backups" -maxdepth 1 -mindepth 1 -type d -name 'remove-openbot-*' | sort | tail -n 1)"
[ -n "$b10b_backup" ] && [ -d "$b10b_backup" ] || { echo "FAIL: B10b backup not kept" >&2; exit 1; }
[ -d "$CF_SUPPORT/slots" ] || { echo "FAIL: B10b CF_SUPPORT/slots not kept" >&2; exit 1; }

expected_msg="rollback failed: old job ${OLD_LABEL} is not running; nothing else was changed; backup at ${b10b_backup}"
assert_contains "$b10b_err" "$expected_msg" "B10b exact rollback failure stderr message"

# Verify single rollback attempt: old label bootstrapped once, new label never restarted,
# and no launchctl calls after the old-job readiness poll.
node -e '
  const fs = require("fs");
  const [logPath, domain, oldLabel, newLabel, oldPlist, newPlist] = process.argv.slice(1);
  const rows = fs.readFileSync(logPath, "utf8").trim().split("\n").map((l) => JSON.parse(l));
  const eq = (a, b) => a.length === b.length && a.every((v, i) => v === b[i]);

  const oldBoots = rows.map((r, i) => (eq(r, ["bootstrap", domain, oldPlist]) ? i : -1)).filter((i) => i >= 0);
  const newBoots = rows.map((r, i) => (eq(r, ["bootstrap", domain, newPlist]) ? i : -1)).filter((i) => i >= 0);

  if (oldBoots.length !== 1) {
    console.error("FAIL: expected exactly 1 rollback bootstrap of old job, got", oldBoots.length);
    process.exit(1);
  }
  if (newBoots.length !== 1 || newBoots[0] > oldBoots[0]) {
    console.error("FAIL: new job was restarted during or after rollback", { newBoots, oldBoots });
    process.exit(1);
  }
  const afterOldBoot = rows.slice(oldBoots[0] + 1);
  for (const r of afterOldBoot) {
    if (!eq(r, ["print", `${domain}/${oldLabel}`])) {
      console.error("FAIL: unexpected launchctl call after rollback bootstrap:", r);
      process.exit(1);
    }
  }
' "$FAKE_LAUNCHCTL_LOG" "$DOMAIN" "$OLD_LABEL" "$NEW_LABEL" "$LAUNCH_AGENTS/$OLD_LABEL.plist" "$LAUNCH_AGENTS/$NEW_LABEL.plist"

step_ok "B10b rollback failure stops without retry and exits 2"
