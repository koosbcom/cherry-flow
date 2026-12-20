#!/usr/bin/env bash
# Mock integration tests for apply.sh apply:
#   B8   apply moves, links, swaps the job (with FAKE_SLOW_BOOTOUT=3, tracing 113 & PID exit at bootstrap)
#   B10  a job that never starts is rolled back
#   B10b rollback failure stops without retrying and exits 2
#   F1-F9 regression checks (serialization, slow-bootout recovery, SIGTERM rollback, live-PID guard,
#         monotonic deadline, bootstrap-tied mtime, old plist check, symlink/collision preservation,
#         partial artifact cleanup & rmdir failure)
set -euo pipefail
# shellcheck source=../mock-lib.sh
source "$KIT/test/mock-lib.sh"

DOMAIN="gui/$(id -u)"

# --- B8: apply moves, links, swaps the job (with F10 + F11 verification) ---
new_tree
start_old_job

# Seed a legacy cap-kills.log to verify it is copied and ~/.openbot-slots is left intact (R4.e).
mkdir -p "$HOME/.openbot-slots"
printf '2026-12-19 killed pid 12345 after cap\n' > "$HOME/.openbot-slots/cap-kills.log"

old_pid="$(tr -d '[:space:]' < "$OLDD/dispatcher.lock")"
kill -0 "$old_pid"
pre_events_lines="$(wc -l < "$OLDD/events.jsonl" | tr -d ' ')"
pre_state_ns="$(node -e 'const fs=require("fs"); process.stdout.write(String(fs.statSync(process.argv[1], {bigint:true}).mtimeNs));' "$OLDD/state.json")"

# Trace wrapper around fake-bin/launchctl that records each call's argv, exact exit code (including 113),
# and whether old_pid was still alive at the exact moment of the call (F11).
b8_bin="$MOCK_ROOT/b8-bin"
b8_trace="$MOCK_ROOT/b8-trace.jsonl"
mkdir -p "$b8_bin"
: > "$b8_trace"
cat <<'WRAP' > "$b8_bin/launchctl"
#!/usr/bin/env bash
alive_before=0
if [ -n "${B8_OLD_PID:-}" ] && kill -0 "$B8_OLD_PID" 2>/dev/null; then
  alive_before=1
fi
rc=0
"$MOCK_FAKE_BIN/launchctl" "$@" || rc=$?
node -e '
  const fs = require("fs");
  const [traceFile, rcStr, aliveStr, ...argv] = process.argv.slice(1);
  fs.appendFileSync(traceFile, JSON.stringify({ argv, rc: Number(rcStr), oldPidAlive: aliveStr === "1" }) + "\n");
' "$B8_TRACE" "$rc" "$alive_before" "$@"
exit "$rc"
WRAP
chmod 755 "$b8_bin/launchctl"

b8_start_ms="$(node -e 'process.stdout.write(String(Date.now()))')"
b8_rc=0
b8_out="$(MOCK_FAKE_BIN="$MOCK_FAKE_BIN" B8_OLD_PID="$old_pid" B8_TRACE="$b8_trace" \
  FAKE_SLOW_BOOTOUT=3 APPLY_WAIT=15 LAUNCHCTL="$b8_bin/launchctl" PATH="$b8_bin:$PATH" \
  bash "$KIT/apply.sh" apply 2>&1)" || b8_rc=$?
b8_elapsed_ms="$(node -e 'process.stdout.write(String(Date.now() - Number(process.argv[1])))' "$b8_start_ms")"

assert_eq "$b8_rc" "0" "B8 apply exit code: $b8_out"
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

# Verify trace order, print exit 113, and that old_pid had already exited BEFORE bootstrap new (F11).
node -e '
  const fs = require("fs");
  const [tracePath, domain, oldLabel, newLabel, newPlist] = process.argv.slice(1);
  const rows = fs.readFileSync(tracePath, "utf8").trim().split("\n").map((l) => JSON.parse(l));
  const eq = (a, b) => a.length === b.length && a.every((v, i) => v === b[i]);

  for (const r of rows) {
    if (r.argv[0] === "bootout" && r.argv.length === 2 && r.argv[1] === domain) {
      console.error("FAIL: bare bootout without label:", r);
      process.exit(1);
    }
  }

  const idxBootoutOld = rows.findIndex((r) => eq(r.argv, ["bootout", `${domain}/${oldLabel}`]));
  const idxPrintOldRunning = rows.findIndex((r, i) => i > idxBootoutOld && eq(r.argv, ["print", `${domain}/${oldLabel}`]) && r.rc === 0);
  const idxPrintOld113 = rows.findIndex((r, i) => i > idxBootoutOld && eq(r.argv, ["print", `${domain}/${oldLabel}`]) && r.rc === 113);
  const idxDisableOld = rows.findIndex((r) => eq(r.argv, ["disable", `${domain}/${oldLabel}`]));
  const idxEnableNew = rows.findIndex((r) => eq(r.argv, ["enable", `${domain}/${newLabel}`]));
  const idxBootstrapNew = rows.findIndex((r) => eq(r.argv, ["bootstrap", domain, newPlist]));

  if (idxBootoutOld < 0) { console.error("FAIL: missing bootout old"); process.exit(1); }
  if (idxPrintOldRunning < 0) { console.error("FAIL: expected print old rc=0 during slow bootout"); process.exit(1); }
  if (idxPrintOld113 < 0) { console.error("FAIL: missing print old rc=113 before swap"); process.exit(1); }
  if (!(idxBootoutOld < idxPrintOldRunning && idxPrintOldRunning < idxPrintOld113)) {
    console.error("FAIL: print old did not transition 0 -> 113 after bootout", { idxBootoutOld, idxPrintOldRunning, idxPrintOld113 });
    process.exit(1);
  }
  if (!(idxPrintOld113 < idxDisableOld && idxDisableOld < idxEnableNew && idxEnableNew < idxBootstrapNew)) {
    console.error("FAIL: wrong launchctl order", { idxPrintOld113, idxDisableOld, idxEnableNew, idxBootstrapNew });
    process.exit(1);
  }
  if (rows[idxBootstrapNew].oldPidAlive !== false) {
    console.error("FAIL: old dispatcher PID was still alive at the moment of bootstrap new");
    process.exit(1);
  }
' "$b8_trace" "$DOMAIN" "$OLD_LABEL" "$NEW_LABEL" "$LAUNCH_AGENTS/$NEW_LABEL.plist"

# Backup exists with ls-lR.txt, saved originals, and written-hashes.sha256 including rendered plist (F10).
backup_dir="$(find "$CF_SUPPORT/backups" -maxdepth 1 -mindepth 1 -type d -name 'remove-openbot-*' | sort | tail -n 1)"
[ -n "$backup_dir" ] && [ -d "$backup_dir" ] || { echo "FAIL: backup dir missing" >&2; exit 1; }
[ -s "$backup_dir/ls-lR.txt" ] || { echo "FAIL: backup ls-lR.txt missing or empty" >&2; exit 1; }
[ -f "$backup_dir/launch-agents/$OLD_LABEL.plist" ] || { echo "FAIL: old plist missing from backup" >&2; exit 1; }
[ -s "$backup_dir/written-hashes.sha256" ] || { echo "FAIL: written-hashes.sha256 missing or empty" >&2; exit 1; }
node -e '
  const fs = require("fs");
  const path = require("path");
  const crypto = require("crypto");
  const [hashFile, newd, newPlist] = process.argv.slice(1);
  const lines = fs.readFileSync(hashFile, "utf8").trim().split("\n");
  if (lines.length < 11) { console.error("FAIL: too few hashes:", lines.length); process.exit(1); }
  let sawInstalledPlist = false;
  for (const line of lines) {
    const m = line.match(/^([0-9a-f]{64})  (.+)$/);
    if (!m) { console.error("FAIL: malformed hash line:", line); process.exit(1); }
    const full = path.resolve(newd, m[2]);
    if (full === path.resolve(newPlist)) sawInstalledPlist = true;
    const actual = crypto.createHash("sha256").update(fs.readFileSync(full)).digest("hex");
    if (actual !== m[1]) { console.error("FAIL: hash mismatch for", m[2], "expected", m[1], "actual", actual); process.exit(1); }
  }
  if (!sawInstalledPlist) { console.error("FAIL: installed LaunchAgents plist hash missing from manifest:", newPlist); process.exit(1); }
' "$backup_dir/written-hashes.sha256" "$NEWD" "$LAUNCH_AGENTS/$NEW_LABEL.plist"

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

# --- F1: concurrent apply calls are serialized; winner reaches ON and loser fails safely ---
new_tree
start_old_job
FAKE_SLOW_BOOTOUT=1 APPLY_WAIT=10 bash "$KIT/apply.sh" apply >"$MOCK_ROOT/f1-a.out" 2>&1 &
f1_pid_a=$!
sleep 0.2
f1_rc_b=0
f1_out_b="$(APPLY_WAIT=10 bash "$KIT/apply.sh" apply 2>&1)" || f1_rc_b=$?
f1_rc_a=0
wait "$f1_pid_a" || f1_rc_a=$?
assert_eq "$f1_rc_a" "0" "F1 first apply succeeds: $(cat "$MOCK_ROOT/f1-a.out")"
[ "$f1_rc_b" -ne 0 ] || { echo "FAIL: F1 concurrent second apply should fail" >&2; exit 1; }
assert_eq "$(bash "$KIT/apply.sh" status | head -n 1)" "ON" "F1 status stays ON after concurrent apply"
step_ok "F1 concurrent apply calls are serialized"

# --- F2: timeout after accepted bootout triggers single recovery and exits 2 if old PID stays alive ---
new_tree
start_old_job
: > "$FAKE_LAUNCHCTL_LOG"
f2_rc=0
f2_err="$(FAKE_SLOW_BOOTOUT=4 APPLY_WAIT=1 bash "$KIT/apply.sh" apply 2>&1 >/dev/null)" || f2_rc=$?
assert_eq "$f2_rc" "2" "F2 slow bootout exceeding apply+recovery wait exits 2: $f2_err"
assert_contains "$f2_err" "rollback failed: old job ${OLD_LABEL} is not running; nothing else was changed; backup at none" "F2 rollback failed message"
# Confirm no bootstrap was attempted while old PID was still alive.
if grep -q '"bootstrap"' "$FAKE_LAUNCHCTL_LOG"; then
  echo "FAIL: F2 bootstrapped a job while old PID was still alive" >&2
  exit 1
fi
step_ok "F2 timeout after accepted bootout recovers safely or exits 2"

# --- F3: SIGTERM after bootout runs rollback once and exits 1 with status OFF ---
new_tree
start_old_job
snapshot
FAKE_SLOW_BOOTOUT=1 APPLY_WAIT=10 bash "$KIT/apply.sh" apply >"$MOCK_ROOT/f3.out" 2>&1 &
f3_pid=$!
# Wait until a post-bootout print of OLD_LABEL appears in FAKE_LAUNCHCTL_LOG (confirming
# fake-bin/launchctl finished scheduling the slow bootout) before sending SIGTERM.
i=0
while [ "$i" -lt 80 ]; do
  if awk '/"bootout"/{b=1; next} b && /"print"/ && index($0, lbl){found=1; exit 0} END{exit(found?0:1)}' lbl="$OLD_LABEL" "$FAKE_LAUNCHCTL_LOG" 2>/dev/null; then
    break
  fi
  sleep 0.05
  i=$((i + 1))
done
kill -TERM "$f3_pid"
f3_rc=0
wait "$f3_pid" || f3_rc=$?
assert_eq "$f3_rc" "1" "F3 SIGTERM after bootout rolls back and exits 1 (not 143): $(cat "$MOCK_ROOT/f3.out")"
assert_eq "$(bash "$KIT/apply.sh" status | head -n 1)" "OFF" "F3 status is OFF after SIGTERM rollback"
same_as_snapshot
step_ok "F3 SIGTERM after bootout triggers single rollback"

# --- F4: rollback waits for live new PID even when launchctl print already returns 113 ---
new_tree
start_old_job
f4_bin="$MOCK_ROOT/f4-bin"
mkdir -p "$f4_bin"
cat <<'WRAP' > "$f4_bin/launchctl"
#!/usr/bin/env bash
# After new job bootstraps, keep its stand-in process alive but pretend launchctl print says 113.
if [ "${1:-}" = "print" ] && [ "${2:-}" = "gui/$(id -u)/$NEW_LABEL" ] && [ -f "$NEWD/dispatcher.lock" ]; then
  if [ -f "$FAKE_LAUNCHCTL_DIR/meta/$NEW_LABEL.pid" ]; then
    echo "Could not find service \"$NEW_LABEL\" in domain" >&2
    exit 113
  fi
fi
exec "$MOCK_FAKE_BIN/launchctl" "$@"
WRAP
chmod 755 "$f4_bin/launchctl"
: > "$FAKE_LAUNCHCTL_LOG"
f4_rc=0
f4_err="$(MOCK_FAKE_BIN="$MOCK_FAKE_BIN" APPLY_WAIT=1 LAUNCHCTL="$f4_bin/launchctl" PATH="$f4_bin:$PATH" \
  bash "$KIT/apply.sh" apply 2>&1 >/dev/null)" || f4_rc=$?
assert_eq "$f4_rc" "2" "F4 rollback fails with exit 2 while new PID is still alive: $f4_err"
assert_contains "$f4_err" "rollback failed: old job ${OLD_LABEL} is not running; nothing else was changed; backup at " "F4 rollback failed message"
if grep -q "\"bootstrap\".*\"$LAUNCH_AGENTS/$OLD_LABEL.plist\"" "$FAKE_LAUNCHCTL_LOG"; then
  echo "FAIL: F4 bootstrapped old job while new PID was still alive" >&2
  exit 1
fi
step_ok "F4 rollback refuses to bootstrap old while new PID is still alive"

# --- F5: monotonic deadline cuts off slow print calls and validates huge APPLY_WAIT ---
new_tree
start_old_job
# Huge APPLY_WAIT must not overflow Bash integer comparison.
f5_wait="$(APPLY_WAIT=99999999999999999999999999 APPLY_LIB_ONLY=1 bash -c '
  OLD_LABEL=x; NEW_LABEL=y; source "$KIT/lib/apply.sh"; apply_wait_seconds
')"
assert_eq "$f5_wait" "90" "F5 huge APPLY_WAIT falls back to 90"

f5_bin="$MOCK_ROOT/f5-bin"
mkdir -p "$f5_bin"
cat <<'WRAP' > "$f5_bin/launchctl"
#!/usr/bin/env bash
# Delay print of NEW_LABEL by 3s so APPLY_WAIT=1 must cut it off instead of accepting late ON.
if [ "${1:-}" = "print" ] && [ "${2:-}" = "gui/$(id -u)/$NEW_LABEL" ] && [ -f "$LAUNCH_AGENTS/$NEW_LABEL.plist" ]; then
  sleep 3
fi
exec "$MOCK_FAKE_BIN/launchctl" "$@"
WRAP
chmod 755 "$f5_bin/launchctl"
f5_rc=0
f5_out="$(MOCK_FAKE_BIN="$MOCK_FAKE_BIN" APPLY_WAIT=1 LAUNCHCTL="$f5_bin/launchctl" PATH="$f5_bin:$PATH" \
  bash "$KIT/apply.sh" apply 2>&1)" || f5_rc=$?
[ "$f5_rc" -ne 0 ] || { echo "FAIL: F5 slow print (3s) should not succeed with APPLY_WAIT=1: $f5_out" >&2; exit 1; }
step_ok "F5 monotonic deadline rejects slow print and clamps huge APPLY_WAIT"

# --- F6: state.json mtime check is tied to the actual bootstrap, not before install.sh live ---
new_tree
start_old_job
snapshot
f6_bin="$MOCK_ROOT/f6-bin"
mkdir -p "$f6_bin"
cat <<'WRAP' > "$f6_bin/launchctl"
#!/usr/bin/env bash
# Touch NEWD/state.json right during `enable` (after install.sh live starts, BEFORE bootstrap),
# and start the new job without touching state.json after bootstrap (FAKE_NEVER_RUNS=1 for new job,
# but print reports state = running to isolate the mtime check).
if [ "${1:-}" = "enable" ] && [ "${2:-}" = "gui/$(id -u)/$NEW_LABEL" ]; then
  touch "$NEWD/state.json"
  exec "$MOCK_FAKE_BIN/launchctl" "$@"
fi
if [ "${1:-}" = "bootstrap" ] && [ "${3:-}" = "$LAUNCH_AGENTS/$NEW_LABEL.plist" ]; then
  FAKE_NEVER_RUNS=1 exec "$MOCK_FAKE_BIN/launchctl" "$@"
fi
if [ "${1:-}" = "print" ] && [ "${2:-}" = "gui/$(id -u)/$NEW_LABEL" ] && [ -f "$LAUNCH_AGENTS/$NEW_LABEL.plist" ]; then
  if grep -qxF "$NEW_LABEL" "$FAKE_LAUNCHCTL_DIR/loaded" 2>/dev/null; then
    echo "state = running"
    exit 0
  fi
fi
exec "$MOCK_FAKE_BIN/launchctl" "$@"
WRAP
chmod 755 "$f6_bin/launchctl"
f6_rc=0
f6_out="$(MOCK_FAKE_BIN="$MOCK_FAKE_BIN" APPLY_WAIT=1 LAUNCHCTL="$f6_bin/launchctl" PATH="$f6_bin:$PATH" \
  bash "$KIT/apply.sh" apply 2>&1)" || f6_rc=$?
assert_eq "$f6_rc" "1" "F6 pre-bootstrap state.json touch must not satisfy post-bootstrap mtime: $f6_out"
assert_eq "$(bash "$KIT/apply.sh" status | head -n 1)" "OFF" "F6 rolls back to OFF"
same_as_snapshot
step_ok "F6 state.json mtime check is bound to actual bootstrap"

# --- F7: missing old LaunchAgents plist is refused before bootout ---
new_tree
start_old_job
rm -f "$LAUNCH_AGENTS/$OLD_LABEL.plist"
: > "$FAKE_LAUNCHCTL_LOG"
f7_rc=0
f7_err="$(APPLY_WAIT=2 bash "$KIT/apply.sh" apply 2>&1 >/dev/null)" || f7_rc=$?
assert_eq "$f7_rc" "1" "F7 missing old plist exits 1"
assert_contains "$f7_err" "$OLD_LABEL.plist" "F7 names missing old plist"
if grep -q '"bootout"' "$FAKE_LAUNCHCTL_LOG"; then
  echo "FAIL: F7 booted out old job despite missing old plist" >&2
  exit 1
fi
step_ok "F7 missing old plist refused before bootout"

# --- F8: symlink helper preserved on rollback; pre-existing target collisions refused before bootout ---
new_tree
start_old_job
# Replace slot-run.sh with a symlink to a real file outside scripts/ and verify rollback restores the symlink.
mv "$OPENBOT_SCRIPTS/slot-run.sh" "$MOCK_ROOT/real-slot-run.sh"
ln -s "$MOCK_ROOT/real-slot-run.sh" "$OPENBOT_SCRIPTS/slot-run.sh"
snapshot
f8_bin="$MOCK_ROOT/f8-bin"
mkdir -p "$f8_bin"
cat <<'WRAP' > "$f8_bin/launchctl"
#!/usr/bin/env bash
if [ "${FAKE_NEVER_RUNS:-0}" = "1" ] && [ "${1:-}" = "bootstrap" ] && [ "${3:-}" = "$LAUNCH_AGENTS/$OLD_LABEL.plist" ]; then
  FAKE_NEVER_RUNS=0 exec "$MOCK_FAKE_BIN/launchctl" "$@"
fi
exec "$MOCK_FAKE_BIN/launchctl" "$@"
WRAP
chmod 755 "$f8_bin/launchctl"
f8_rc=0
MOCK_FAKE_BIN="$MOCK_FAKE_BIN" FAKE_NEVER_RUNS=1 APPLY_WAIT=1 LAUNCHCTL="$f8_bin/launchctl" PATH="$f8_bin:$PATH" \
  bash "$KIT/apply.sh" apply >/dev/null 2>&1 || f8_rc=$?
assert_eq "$f8_rc" "1" "F8 rollback exits 1"
[ -L "$OPENBOT_SCRIPTS/slot-run.sh" ] || { echo "FAIL: F8 symlink helper turned into regular file" >&2; exit 1; }
assert_eq "$(readlink "$OPENBOT_SCRIPTS/slot-run.sh")" "$MOCK_ROOT/real-slot-run.sh" "F8 symlink helper target restored"
same_as_snapshot

# Pre-existing collision in bin/ and LaunchAgents refused before bootout.
new_tree
start_old_job
mkdir -p "$OLDD/bin"
echo "pre-existing" > "$OLDD/bin/slot-run.sh"
echo "pre-existing" > "$LAUNCH_AGENTS/$NEW_LABEL.plist"
snapshot
: > "$FAKE_LAUNCHCTL_LOG"
f8b_rc=0
bash "$KIT/apply.sh" apply >/dev/null 2>&1 || f8b_rc=$?
assert_eq "$f8b_rc" "1" "F8 pre-existing collision refused"
if grep -q '"bootout"' "$FAKE_LAUNCHCTL_LOG"; then
  echo "FAIL: F8 booted out old job despite pre-existing destination collision" >&2
  exit 1
fi
same_as_snapshot
step_ok "F8 symlinks preserved on rollback and collisions refused before bootout"

# --- F9: rollback cleans partial patcher temps and stops with exit 2 if rmdir bin fails ---
new_tree
start_old_job
snapshot
# Create a bin/ temp artifact during apply (right when disable runs, before install.sh live) via a wrapper,
# and verify rollback cleans patcher .tmp-<pid> cleanly on B10 failure.
f9_bin="$MOCK_ROOT/f9-bin"
mkdir -p "$f9_bin"
cat <<'WRAP' > "$f9_bin/launchctl"
#!/usr/bin/env bash
if [ "${1:-}" = "bootstrap" ] && [ "${3:-}" = "$LAUNCH_AGENTS/$NEW_LABEL.plist" ]; then
  echo "leftover temp" > "$NEWD/bin/slot-run.sh.tmp-99999"
  FAKE_NEVER_RUNS=1 exec "$MOCK_FAKE_BIN/launchctl" "$@"
fi
exec "$MOCK_FAKE_BIN/launchctl" "$@"
WRAP
chmod 755 "$f9_bin/launchctl"
f9_rc=0
MOCK_FAKE_BIN="$MOCK_FAKE_BIN" APPLY_WAIT=1 LAUNCHCTL="$f9_bin/launchctl" PATH="$f9_bin:$PATH" \
  bash "$KIT/apply.sh" apply >/dev/null 2>&1 || f9_rc=$?
assert_eq "$f9_rc" "1" "F9 rollback cleans partial patcher temp and exits 1"
same_as_snapshot

# Now place an unexpected non-temp file inside created NEWD/bin so rmdir fails -> must stop with exit 2 and no old bootstrap.
new_tree
start_old_job
: > "$FAKE_LAUNCHCTL_LOG"
f9b_bin="$MOCK_ROOT/f9b-bin"
mkdir -p "$f9b_bin"
cat <<'WRAP' > "$f9b_bin/launchctl"
#!/usr/bin/env bash
if [ "${1:-}" = "bootstrap" ] && [ "${3:-}" = "$LAUNCH_AGENTS/$NEW_LABEL.plist" ]; then
  echo "unexpected" > "$NEWD/bin/stray-file.txt"
  FAKE_NEVER_RUNS=1 exec "$MOCK_FAKE_BIN/launchctl" "$@"
fi
exec "$MOCK_FAKE_BIN/launchctl" "$@"
WRAP
chmod 755 "$f9b_bin/launchctl"
f9b_rc=0
f9b_err="$(MOCK_FAKE_BIN="$MOCK_FAKE_BIN" APPLY_WAIT=1 LAUNCHCTL="$f9b_bin/launchctl" PATH="$f9b_bin:$PATH" \
  bash "$KIT/apply.sh" apply 2>&1 >/dev/null)" || f9b_rc=$?
assert_eq "$f9b_rc" "2" "F9 rmdir failure exits 2: $f9b_err"
assert_contains "$f9b_err" "rollback failed: old job ${OLD_LABEL} is not running; nothing else was changed; backup at " "F9 exact rollback failure message"
if grep -q "\"bootstrap\".*\"$LAUNCH_AGENTS/$OLD_LABEL.plist\"" "$FAKE_LAUNCHCTL_LOG"; then
  echo "FAIL: F9 continued to bootstrap old job after rmdir failure" >&2
  exit 1
fi
step_ok "F9 partial patch artifacts cleaned and rmdir failure stops with exit 2"

# --- F1 (Round 2): concurrent apply calls with different TMPDIR share the same dispatcher lock ---
new_tree
start_old_job
f1b_tmp_a="$MOCK_ROOT/f1b-tmp-a"
f1b_tmp_b="$MOCK_ROOT/f1b-tmp-b"
mkdir -p "$f1b_tmp_a" "$f1b_tmp_b"
TMPDIR="$f1b_tmp_a" FAKE_SLOW_BOOTOUT=1 APPLY_WAIT=10 bash "$KIT/apply.sh" apply >"$MOCK_ROOT/f1b-a.out" 2>&1 &
f1b_pid_a=$!
sleep 0.2
f1b_rc_b=0
f1b_out_b="$(TMPDIR="$f1b_tmp_b" APPLY_WAIT=10 bash "$KIT/apply.sh" apply 2>&1)" || f1b_rc_b=$?
f1b_rc_a=0
wait "$f1b_pid_a" || f1b_rc_a=$?
assert_eq "$f1b_rc_a" "0" "F1 (R2) first apply succeeds: $(cat "$MOCK_ROOT/f1b-a.out")"
[ "$f1b_rc_b" -ne 0 ] || { echo "FAIL: F1 (R2) second apply with different TMPDIR should fail" >&2; exit 1; }
assert_eq "$(bash "$KIT/apply.sh" status | head -n 1)" "ON" "F1 (R2) status stays ON"
step_ok "F1 (R2) concurrent apply calls with different TMPDIR share lock"

# --- F2 (Round 2): bootout unloads old job, returns error, and confirmation print times out ---
new_tree
start_old_job
snapshot
f2b_bin="$MOCK_ROOT/f2b-bin"
f2b_state="$MOCK_ROOT/f2b-state"
mkdir -p "$f2b_bin" "$f2b_state"
cat <<'WRAP' > "$f2b_bin/launchctl"
#!/usr/bin/env bash
if [ "${1:-}" = "bootout" ] && [ "${2:-}" = "gui/$(id -u)/$OLD_LABEL" ] && [ ! -f "$F2B_STATE/booted" ]; then
  "$MOCK_FAKE_BIN/launchctl" "$@" >/dev/null 2>&1 || true
  : > "$F2B_STATE/booted"
  exit 5
fi
if [ "${1:-}" = "print" ] && [ "${2:-}" = "gui/$(id -u)/$OLD_LABEL" ] && [ -f "$F2B_STATE/booted" ] && [ ! -f "$F2B_STATE/delayed" ]; then
  : > "$F2B_STATE/delayed"
  sleep 3
fi
exec "$MOCK_FAKE_BIN/launchctl" "$@"
WRAP
chmod 755 "$f2b_bin/launchctl"
f2b_rc=0
f2b_out="$(MOCK_FAKE_BIN="$MOCK_FAKE_BIN" F2B_STATE="$f2b_state" APPLY_WAIT=1 LAUNCHCTL="$f2b_bin/launchctl" PATH="$f2b_bin:$PATH" \
  bash "$KIT/apply.sh" apply 2>&1)" || f2b_rc=$?
assert_eq "$f2b_rc" "2" "F2 (R2) non-zero bootout + stalled recovery print exits 2 (not 1/UNKNOWN): $f2b_out"
assert_contains "$f2b_out" "rollback failed: old job ${OLD_LABEL} is not running; nothing else was changed; backup at none" "F2 (R2) exact rollback failure message"
step_ok "F2 (R2) non-zero bootout forwards to rollback and exits 2 on stalled print"

# --- F3 (Round 2): SIGTERM during bootout kills and reaps child launchctl before rollback ---
new_tree
start_old_job
snapshot
f3b_bin="$MOCK_ROOT/f3b-bin"
f3b_state="$MOCK_ROOT/f3b-state"
mkdir -p "$f3b_bin" "$f3b_state"
cat <<'WRAP' > "$f3b_bin/launchctl"
#!/usr/bin/env bash
if [ "${1:-}" = "bootout" ] && [ "${2:-}" = "gui/$(id -u)/$OLD_LABEL" ]; then
  : > "$F3B_STATE/in-bootout"
  sleep 1.5
  exec "$MOCK_FAKE_BIN/launchctl" "$@"
fi
exec "$MOCK_FAKE_BIN/launchctl" "$@"
WRAP
chmod 755 "$f3b_bin/launchctl"
MOCK_FAKE_BIN="$MOCK_FAKE_BIN" F3B_STATE="$f3b_state" APPLY_WAIT=1 LAUNCHCTL="$f3b_bin/launchctl" PATH="$f3b_bin:$PATH" \
  bash "$KIT/apply.sh" apply >"$MOCK_ROOT/f3b.out" 2>&1 &
f3b_pid=$!
i=0
while [ "$i" -lt 60 ] && [ ! -f "$f3b_state/in-bootout" ]; do
  sleep 0.05
  i=$((i + 1))
done
[ -f "$f3b_state/in-bootout" ] || { echo "FAIL: F3 (R2) never entered bootout" >&2; exit 1; }
kill -TERM "$f3b_pid"
f3b_rc=0
wait "$f3b_pid" || f3b_rc=$?
[ "$f3b_rc" -ne 0 ] || { echo "FAIL: F3 (R2) interrupted apply should fail" >&2; exit 1; }
# Wait past the 1.5s sleep in the bootout wrapper to verify no orphaned launchctl unloads the old job.
sleep 2
assert_eq "$(bash "$KIT/apply.sh" status | head -n 1)" "OFF" "F3 (R2) old job stays OFF after bootout child is killed"
same_as_snapshot
step_ok "F3 (R2) SIGTERM during bootout kills and reaps launchctl child"

# --- F5 (Round 2): monotonic deadline starts at bootstrap and rejects late state.json update ---
new_tree
start_old_job
snapshot
f5b_bin="$MOCK_ROOT/f5b-bin"
mkdir -p "$f5b_bin"
cat <<'WRAP' > "$f5b_bin/launchctl"
#!/usr/bin/env bash
if [ "${1:-}" = "bootstrap" ] && [ "${3:-}" = "$LAUNCH_AGENTS/$NEW_LABEL.plist" ]; then
  # Spend 0.7s inside bootstrap (< APPLY_WAIT=1), then update state.json 0.8s later (1.5s after bootstrap start).
  sleep 0.7
  FAKE_NEVER_RUNS=1 "$MOCK_FAKE_BIN/launchctl" "$@"
  rc=$?
  node -e '
    const { spawn } = require("child_process");
    const c = spawn(process.execPath, ["-e", "setTimeout(() => { try { require(\"fs\").writeFileSync(process.argv[1], \"{}\"); } catch {} }, 800)", process.argv[1]], { detached: true, stdio: "ignore" });
    c.unref();
  ' "$NEWD/state.json"
  exit "$rc"
fi
if [ "${1:-}" = "print" ] && [ "${2:-}" = "gui/$(id -u)/$NEW_LABEL" ] && [ -f "$LAUNCH_AGENTS/$NEW_LABEL.plist" ]; then
  if grep -qxF "$NEW_LABEL" "$FAKE_LAUNCHCTL_DIR/loaded" 2>/dev/null; then
    echo "state = running"
    exit 0
  fi
fi
exec "$MOCK_FAKE_BIN/launchctl" "$@"
WRAP
chmod 755 "$f5b_bin/launchctl"
f5b_rc=0
f5b_out="$(MOCK_FAKE_BIN="$MOCK_FAKE_BIN" APPLY_WAIT=1 LAUNCHCTL="$f5b_bin/launchctl" PATH="$f5b_bin:$PATH" \
  bash "$KIT/apply.sh" apply 2>&1)" || f5b_rc=$?
sleep 1
assert_eq "$f5b_rc" "1" "F5 (R2) state.json updated after shared bootstrap deadline must not return ON: $f5b_out"
assert_eq "$(bash "$KIT/apply.sh" status | head -n 1)" "OFF" "F5 (R2) rolled back to OFF"
step_ok "F5 (R2) shared monotonic deadline from bootstrap rejects late state.json"

# --- F6 (Round 2): state.json written inside bootstrap before effective bootstrap is rejected ---
new_tree
start_old_job
snapshot
f6b_bin="$MOCK_ROOT/f6b-bin"
mkdir -p "$f6b_bin"
cat <<'WRAP' > "$f6b_bin/launchctl"
#!/usr/bin/env bash
if [ "${1:-}" = "bootstrap" ] && [ "${3:-}" = "$LAUNCH_AGENTS/$NEW_LABEL.plist" ]; then
  # Write state.json AFTER the shim pre-mark and BEFORE delegating to actual bootstrap, with no write after.
  touch "$NEWD/state.json"
  FAKE_NEVER_RUNS=1 exec "$MOCK_FAKE_BIN/launchctl" "$@"
fi
if [ "${1:-}" = "print" ] && [ "${2:-}" = "gui/$(id -u)/$NEW_LABEL" ] && [ -f "$LAUNCH_AGENTS/$NEW_LABEL.plist" ]; then
  if grep -qxF "$NEW_LABEL" "$FAKE_LAUNCHCTL_DIR/loaded" 2>/dev/null; then
    echo "state = running"
    exit 0
  fi
fi
exec "$MOCK_FAKE_BIN/launchctl" "$@"
WRAP
chmod 755 "$f6b_bin/launchctl"
f6b_rc=0
f6b_out="$(MOCK_FAKE_BIN="$MOCK_FAKE_BIN" APPLY_WAIT=1 LAUNCHCTL="$f6b_bin/launchctl" PATH="$f6b_bin:$PATH" \
  bash "$KIT/apply.sh" apply 2>&1)" || f6b_rc=$?
assert_eq "$f6b_rc" "1" "F6 (R2) state.json touched right before effective bootstrap must be rejected: $f6b_out"
assert_eq "$(bash "$KIT/apply.sh" status | head -n 1)" "OFF" "F6 (R2) rolled back to OFF"
same_as_snapshot
step_ok "F6 (R2) pre-effective-bootstrap state.json touch rejected"

# --- F7 (Round 2): old plist with Label but missing Program and ProgramArguments is refused before bootout ---
new_tree
start_old_job
cat <<PLIST > "$LAUNCH_AGENTS/$OLD_LABEL.plist"
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>${OLD_LABEL}</string>
</dict></plist>
PLIST
: > "$FAKE_LAUNCHCTL_LOG"
f7b_rc=0
f7b_err="$(APPLY_WAIT=2 bash "$KIT/apply.sh" apply 2>&1 >/dev/null)" || f7b_rc=$?
assert_eq "$f7b_rc" "1" "F7 (R2) plist without Program/ProgramArguments exits 1"
if grep -q '"bootout"' "$FAKE_LAUNCHCTL_LOG"; then
  echo "FAIL: F7 (R2) booted out old job despite plist missing Program/ProgramArguments" >&2
  exit 1
fi
step_ok "F7 (R2) old plist missing Program/ProgramArguments refused before bootout"

# --- F12: pre-existing bin/slot-run.sh.tmp-99999 is preserved across rollback ---
new_tree
start_old_job
mkdir -p "$OLDD/bin"
echo "pre-existing temp" > "$OLDD/bin/slot-run.sh.tmp-99999"
snapshot
f12_bin="$MOCK_ROOT/f12-bin"
mkdir -p "$f12_bin"
cat <<'WRAP' > "$f12_bin/launchctl"
#!/usr/bin/env bash
if [ "${1:-}" = "bootstrap" ] && [ "${3:-}" = "$LAUNCH_AGENTS/$NEW_LABEL.plist" ]; then
  FAKE_NEVER_RUNS=1 exec "$MOCK_FAKE_BIN/launchctl" "$@"
fi
exec "$MOCK_FAKE_BIN/launchctl" "$@"
WRAP
chmod 755 "$f12_bin/launchctl"
f12_rc=0
f12_out="$(MOCK_FAKE_BIN="$MOCK_FAKE_BIN" APPLY_WAIT=1 LAUNCHCTL="$f12_bin/launchctl" PATH="$f12_bin:$PATH" \
  bash "$KIT/apply.sh" apply 2>&1)" || f12_rc=$?
assert_eq "$f12_rc" "1" "F12 rollback exits 1: $f12_out"
assert_eq "$(bash "$KIT/apply.sh" status | head -n 1)" "OFF" "F12 rolls back to OFF"
[ -f "$OLDD/bin/slot-run.sh.tmp-99999" ] || { echo "FAIL: F12 pre-existing temp file was deleted by rollback" >&2; exit 1; }
same_as_snapshot
step_ok "F12 pre-existing bin temp file preserved across rollback"

# --- F1 (R3): pre-existing dead-PID lock with two concurrent apply calls serializes recovery ---
new_tree
start_old_job
f1c_lock_key="$(node -e '
  const fs = require("fs");
  const path = require("path");
  const crypto = require("crypto");
  const canonParent = (p) => {
    const abs = path.resolve(p);
    const dir = path.dirname(abs);
    const base = path.basename(abs);
    let realDir = dir;
    try { realDir = fs.realpathSync(dir); } catch {}
    return path.join(realDir, base);
  };
  const [oldd, cfSupport, domain] = process.argv.slice(1);
  const id = [canonParent(oldd), canonParent(cfSupport), domain].join("\0");
  process.stdout.write(crypto.createHash("sha256").update(id).digest("hex").slice(0, 24));
' "$OLDD" "$CF_SUPPORT" "gui/$(id -u)")"
f1c_lock_dir="/tmp/remove-openbot-apply-${f1c_lock_key}.lock"
rm -rf "$f1c_lock_dir" "${f1c_lock_dir}.recover"
mkdir -p "$f1c_lock_dir"
# Produce a guaranteed dead PID by spawning a short-lived subshell and waiting for it.
f1c_dead_pid="$(bash -c 'echo $$')"
printf '%s\n' "$f1c_dead_pid" > "$f1c_lock_dir/pid"
FAKE_SLOW_BOOTOUT=1 APPLY_WAIT=10 bash "$KIT/apply.sh" apply >"$MOCK_ROOT/f1c-a.out" 2>&1 &
f1c_pid_a=$!
FAKE_SLOW_BOOTOUT=1 APPLY_WAIT=10 bash "$KIT/apply.sh" apply >"$MOCK_ROOT/f1c-b.out" 2>&1 &
f1c_pid_b=$!
f1c_rc_a=0; wait "$f1c_pid_a" || f1c_rc_a=$?
f1c_rc_b=0; wait "$f1c_pid_b" || f1c_rc_b=$?
f1c_ok=0
[ "$f1c_rc_a" -eq 0 ] && f1c_ok=$((f1c_ok + 1))
[ "$f1c_rc_b" -eq 0 ] && f1c_ok=$((f1c_ok + 1))
assert_eq "$f1c_ok" "1" "F1 (R3) exactly one concurrent apply recovers dead-PID lock (rc_a=$f1c_rc_a rc_b=$f1c_rc_b)"
assert_eq "$(bash "$KIT/apply.sh" status | head -n 1)" "ON" "F1 (R3) status reaches ON"
[ ! -d "$f1c_lock_dir" ] || { echo "FAIL: F1 (R3) lock dir left behind" >&2; exit 1; }
[ ! -d "${f1c_lock_dir}.recover" ] || { echo "FAIL: F1 (R3) recover mutex dir left behind" >&2; exit 1; }
step_ok "F1 (R3) dead-PID stale lock recovery is serialized between concurrent applies"

# --- F2 (R3): bootout schedules delayed stop and exits 5; apply waits for label + PID exit and recovers to OFF ---
new_tree
start_old_job
snapshot
f2c_old_pid="$(tr -d '[:space:]' < "$OLDD/dispatcher.lock")"
f2c_bin="$MOCK_ROOT/f2c-bin"
f2c_state="$MOCK_ROOT/f2c-state"
mkdir -p "$f2c_bin" "$f2c_state"
cat <<'WRAP' > "$f2c_bin/launchctl"
#!/usr/bin/env bash
if [ "${1:-}" = "bootout" ] && [ "${2:-}" = "gui/$(id -u)/$OLD_LABEL" ] && [ ! -f "$F2C_STATE/booted" ]; then
  FAKE_SLOW_BOOTOUT=1 "$MOCK_FAKE_BIN/launchctl" "$@" >/dev/null 2>&1 || true
  : > "$F2C_STATE/booted"
  exit 5
fi
if [ "${1:-}" = "bootstrap" ] && [ "${3:-}" = "$LAUNCH_AGENTS/$OLD_LABEL.plist" ]; then
  if kill -0 "$F2C_OLD_PID" 2>/dev/null; then
    echo "alive" > "$F2C_STATE/old-pid-at-bootstrap"
  else
    echo "gone" > "$F2C_STATE/old-pid-at-bootstrap"
  fi
fi
exec "$MOCK_FAKE_BIN/launchctl" "$@"
WRAP
chmod 755 "$f2c_bin/launchctl"
f2c_rc=0
f2c_out="$(MOCK_FAKE_BIN="$MOCK_FAKE_BIN" F2C_STATE="$f2c_state" F2C_OLD_PID="$f2c_old_pid" APPLY_WAIT=5 \
  LAUNCHCTL="$f2c_bin/launchctl" PATH="$f2c_bin:$PATH" bash "$KIT/apply.sh" apply 2>&1)" || f2c_rc=$?
assert_eq "$f2c_rc" "1" "F2 (R3) delayed stop + exit 5 recovers and exits 1: $f2c_out"
assert_eq "$(cat "$f2c_state/old-pid-at-bootstrap" 2>/dev/null || true)" "gone" "F2 (R3) old PID exited before rollback bootstrap"
assert_eq "$(bash "$KIT/apply.sh" status | head -n 1)" "OFF" "F2 (R3) old job recovered to OFF"
same_as_snapshot
step_ok "F2 (R3) delayed stop with exit 5 waits for label+PID exit and recovers to OFF"

# --- F3 (R3a): SIGTERM during enable in install.sh live kills process group, skips new bootstrap, rolls back to OFF ---
new_tree
start_old_job
snapshot
: > "$FAKE_LAUNCHCTL_LOG"
f3c_bin="$MOCK_ROOT/f3c-bin"
f3c_state="$MOCK_ROOT/f3c-state"
mkdir -p "$f3c_bin" "$f3c_state"
cat <<'WRAP' > "$f3c_bin/launchctl"
#!/usr/bin/env bash
if [ "${1:-}" = "enable" ] && [ "${2:-}" = "gui/$(id -u)/$NEW_LABEL" ]; then
  : > "$F3C_STATE/in-enable"
  sleep 5
fi
exec "$MOCK_FAKE_BIN/launchctl" "$@"
WRAP
chmod 755 "$f3c_bin/launchctl"
MOCK_FAKE_BIN="$MOCK_FAKE_BIN" F3C_STATE="$f3c_state" APPLY_WAIT=5 LAUNCHCTL="$f3c_bin/launchctl" PATH="$f3c_bin:$PATH" \
  bash "$KIT/apply.sh" apply >"$MOCK_ROOT/f3c.out" 2>&1 &
f3c_pid=$!
i=0
while [ "$i" -lt 80 ] && [ ! -f "$f3c_state/in-enable" ]; do
  sleep 0.05
  i=$((i + 1))
done
[ -f "$f3c_state/in-enable" ] || { echo "FAIL: F3 (R3a) never reached enable in install.sh live" >&2; exit 1; }
kill -TERM "$f3c_pid"
f3c_rc=0
wait "$f3c_pid" || f3c_rc=$?
assert_eq "$f3c_rc" "1" "F3 (R3a) SIGTERM during enable rolls back and exits 1: $(cat "$MOCK_ROOT/f3c.out")"
assert_eq "$(bash "$KIT/apply.sh" status | head -n 1)" "OFF" "F3 (R3a) status is OFF"
if grep -q "\"bootstrap\".*\"$LAUNCH_AGENTS/$NEW_LABEL.plist\"" "$FAKE_LAUNCHCTL_LOG"; then
  echo "FAIL: F3 (R3a) new job bootstrap was called despite SIGTERM during enable" >&2
  exit 1
fi
same_as_snapshot
step_ok "F3 (R3a) SIGTERM during enable in install.sh live aborts before bootstrap and rolls back to OFF"

# --- F3/F13 (R3b): stalled bootout inside install.sh live is killed/reaped so next apply stays ON ---
new_tree
start_old_job
snapshot
f13_bin="$MOCK_ROOT/f13-bin"
f13_state="$MOCK_ROOT/f13-state"
mkdir -p "$f13_bin" "$f13_state"
cat <<'WRAP' > "$f13_bin/launchctl"
#!/usr/bin/env bash
if [ "${1:-}" = "bootout" ] && [ "${2:-}" = "gui/$(id -u)/$NEW_LABEL" ] && [ ! -f "$F13_STATE/stalled" ]; then
  : > "$F13_STATE/stalled"
  # If this child were not killed+reaped when install.sh live fails at APPLY_WAIT=1,
  # it would wake up 3s later and boot out the NEW_LABEL started by the second apply.
  sleep 3
  exec "$MOCK_FAKE_BIN/launchctl" "$@"
fi
exec "$MOCK_FAKE_BIN/launchctl" "$@"
WRAP
chmod 755 "$f13_bin/launchctl"
f13_rc1=0
f13_out1="$(MOCK_FAKE_BIN="$MOCK_FAKE_BIN" F13_STATE="$f13_state" APPLY_WAIT=1 LAUNCHCTL="$f13_bin/launchctl" PATH="$f13_bin:$PATH" \
  bash "$KIT/apply.sh" apply 2>&1)" || f13_rc1=$?
assert_eq "$f13_rc1" "1" "F13 first apply rolls back after stalled install.sh live bootout: $f13_out1"
assert_eq "$(bash "$KIT/apply.sh" status | head -n 1)" "OFF" "F13 first apply rolled back to OFF"
f13_rc2=0
f13_out2="$(MOCK_FAKE_BIN="$MOCK_FAKE_BIN" F13_STATE="$f13_state" APPLY_WAIT=10 LAUNCHCTL="$f13_bin/launchctl" PATH="$f13_bin:$PATH" \
  bash "$KIT/apply.sh" apply 2>&1)" || f13_rc2=$?
assert_eq "$f13_rc2" "0" "F13 second apply reaches ON: $f13_out2"
assert_eq "$(bash "$KIT/apply.sh" status | head -n 1)" "ON" "F13 status is ON immediately after second apply"
# Sleep past the 3s stalled delay to prove no surviving bootout descendant tore down the new job.
sleep 3.5
assert_eq "$(bash "$KIT/apply.sh" status | head -n 1)" "ON" "F13 status remains ON past stalled bootout delay"
step_ok "F13 stalled bootout in install.sh live is killed/reaped and second apply stays ON"

# --- F5 (R3): 3s-delayed old-job bootstrap during rollback times out under APPLY_WAIT=1 and exits 2 ---
new_tree
start_old_job
f5c_bin="$MOCK_ROOT/f5c-bin"
mkdir -p "$f5c_bin"
cat <<'WRAP' > "$f5c_bin/launchctl"
#!/usr/bin/env bash
if [ "${1:-}" = "bootstrap" ] && [ "${3:-}" = "$LAUNCH_AGENTS/$NEW_LABEL.plist" ]; then
  FAKE_NEVER_RUNS=1 exec "$MOCK_FAKE_BIN/launchctl" "$@"
fi
if [ "${1:-}" = "bootstrap" ] && [ "${3:-}" = "$LAUNCH_AGENTS/$OLD_LABEL.plist" ]; then
  sleep 3
  exec "$MOCK_FAKE_BIN/launchctl" "$@"
fi
exec "$MOCK_FAKE_BIN/launchctl" "$@"
WRAP
chmod 755 "$f5c_bin/launchctl"
f5c_rc=0
f5c_err="$(MOCK_FAKE_BIN="$MOCK_FAKE_BIN" APPLY_WAIT=1 LAUNCHCTL="$f5c_bin/launchctl" PATH="$f5c_bin:$PATH" \
  bash "$KIT/apply.sh" apply 2>&1 >/dev/null)" || f5c_rc=$?
assert_eq "$f5c_rc" "2" "F5 (R3) 3s-delayed old-job bootstrap during rollback exits 2: $f5c_err"
assert_contains "$f5c_err" "rollback failed: old job ${OLD_LABEL} is not running; nothing else was changed; backup at " "F5 (R3) exact rollback failure message"
# Sleep past the 3s delay to verify the killed old-job bootstrap did not linger and start OLD_LABEL later.
sleep 3.5
if "$MOCK_FAKE_BIN/launchctl" print "gui/$(id -u)/$OLD_LABEL" >/dev/null 2>&1; then
  echo "FAIL: F5 (R3) killed rollback bootstrap lingered and loaded OLD_LABEL after exit 2" >&2
  exit 1
fi
step_ok "F5 (R3) rollback old-job bootstrap shares wait_s deadline and exits 2 on timeout"
