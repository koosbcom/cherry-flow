#!/usr/bin/env bash
# B11 undo restores; --force needed after a hand edit; status reads each state.
set -euo pipefail
# shellcheck source=../mock-lib.sh
source "$KIT/test/mock-lib.sh"

DOMAIN="gui/$(id -u)"

# Records each launchctl call with its exit code, so the order of print 113 and bootstrap can be checked.
make_trace_bin() {
  local bin="$1"
  mkdir -p "$bin"
  cat <<'WRAP' > "$bin/launchctl"
#!/usr/bin/env bash
rc=0
"$MOCK_FAKE_BIN/launchctl" "$@" || rc=$?
node -e '
  const fs = require("fs");
  const [traceFile, rcStr, ...argv] = process.argv.slice(1);
  fs.appendFileSync(traceFile, JSON.stringify({ argv, rc: Number(rcStr) }) + "\n");
' "$UNDO_TRACE" "$rc" "$@"
exit "$rc"
WRAP
  chmod 755 "$bin/launchctl"
}

status_line() { bash "$KIT/apply.sh" status | head -n 1; }

# --- B11a: apply then undo restores the pre-apply tree and the old job ---
new_tree
start_old_job
assert_eq "$(status_line)" "OFF" "B11a status before apply"
snapshot

# undo refuses while status is OFF.
off_rc=0
off_err="$(bash "$KIT/apply.sh" undo 2>&1)" || off_rc=$?
[ "$off_rc" -ne 0 ] || { echo "FAIL: B11a undo succeeded while status was OFF: $off_err" >&2; exit 1; }
same_as_snapshot

apply_rc=0
apply_out="$(APPLY_WAIT=15 bash "$KIT/apply.sh" apply 2>&1)" || apply_rc=$?
assert_eq "$apply_rc" "0" "B11a apply exit code: $apply_out"
assert_eq "$(status_line)" "ON" "B11a status after apply"

# Live data written while ON must survive the undo.
printf '{"live":"after-apply"}\n' >> "$NEWD/events.jsonl"

trace_bin="$MOCK_ROOT/undo-bin"
export UNDO_TRACE="$MOCK_ROOT/undo-trace.jsonl"
export MOCK_FAKE_BIN
: > "$UNDO_TRACE"
make_trace_bin "$trace_bin"

undo_rc=0
undo_out="$(APPLY_WAIT=15 LAUNCHCTL="$trace_bin/launchctl" PATH="$trace_bin:$PATH" bash "$KIT/apply.sh" undo 2>&1)" || undo_rc=$?
assert_eq "$undo_rc" "0" "B11a undo exit code: $undo_out"
assert_eq "$(status_line)" "OFF" "B11a status after undo"

[ -d "$OLDD" ] && [ ! -L "$OLDD" ] || { echo "FAIL: B11a $OLDD is not a real folder after undo" >&2; exit 1; }
[ ! -e "$NEWD" ] || { echo "FAIL: B11a $NEWD still exists after undo" >&2; exit 1; }
for h in slot-run.sh slots.conf graphify-card.sh; do
  [ -f "$OPENBOT_SCRIPTS/$h" ] && [ ! -L "$OPENBOT_SCRIPTS/$h" ] || {
    echo "FAIL: B11a $OPENBOT_SCRIPTS/$h is not a regular file after undo" >&2; exit 1; }
done
[ ! -e "$LAUNCH_AGENTS/$NEW_LABEL.plist" ] || { echo "FAIL: B11a new plist still in LaunchAgents" >&2; exit 1; }

assert_contains "$("$LAUNCHCTL" print "$DOMAIN/$OLD_LABEL" 2>&1)" "state = running" "B11a old job running after undo"
new_prc=0
"$LAUNCHCTL" print "$DOMAIN/$NEW_LABEL" >/dev/null 2>&1 || new_prc=$?
assert_eq "$new_prc" "113" "B11a new job not loaded after undo"

grep -qF '"live":"after-apply"' "$OLDD/events.jsonl" || { echo "FAIL: B11a events.jsonl lost live data" >&2; exit 1; }
same_as_snapshot

# The old job's bootstrap comes after print of the new label returned 113, and only once.
node -e '
  const fs = require("fs");
  const [trace, domain, oldLabel, newLabel] = process.argv.slice(1);
  const rows = fs.readFileSync(trace, "utf8").split("\n").filter(Boolean).map((l) => JSON.parse(l));
  const gone = rows.findIndex((r) => r.argv[0] === "print" && r.argv[1] === `${domain}/${newLabel}` && r.rc === 113);
  const boots = rows.map((r, i) => [r, i]).filter(([r]) => r.argv[0] === "bootstrap" && String(r.argv[2] || "").endsWith(`/${oldLabel}.plist`));
  if (gone < 0) { console.error("FAIL: B11a print of the new label never returned 113", rows); process.exit(1); }
  if (boots.length !== 1) { console.error("FAIL: B11a expected one bootstrap of the old job, got", boots.length); process.exit(1); }
  if (boots[0][1] < gone) { console.error("FAIL: B11a old job bootstrapped before the new one was gone", rows); process.exit(1); }
  const newBoots = rows.filter((r) => r.argv[0] === "bootstrap" && String(r.argv[2] || "").endsWith(`/${newLabel}.plist`));
  if (newBoots.length) { console.error("FAIL: B11a undo bootstrapped the new job", newBoots); process.exit(1); }
' "$UNDO_TRACE" "$DOMAIN" "$OLD_LABEL" "$NEW_LABEL"

# A second undo refuses: status is OFF again.
again_rc=0
bash "$KIT/apply.sh" undo >/dev/null 2>&1 || again_rc=$?
[ "$again_rc" -ne 0 ] || { echo "FAIL: B11a second undo succeeded while status was OFF" >&2; exit 1; }

step_ok "B11a undo restores the pre-apply tree and the old job"

# --- B11b: no backup, then a hand edit, refuse; --force goes on ---
new_tree
start_old_job
apply_rc=0
apply_out="$(APPLY_WAIT=15 bash "$KIT/apply.sh" apply 2>&1)" || apply_rc=$?
assert_eq "$apply_rc" "0" "B11b apply exit code: $apply_out"
assert_eq "$(status_line)" "ON" "B11b status after apply"

# Without a backup, undo refuses and changes nothing.
mv "$CF_SUPPORT/backups" "$MOCK_ROOT/backups-aside"
nb_rc=0
nb_err="$(bash "$KIT/apply.sh" undo 2>&1)" || nb_rc=$?
[ "$nb_rc" -ne 0 ] || { echo "FAIL: B11b undo succeeded without a backup" >&2; exit 1; }
assert_contains "$nb_err" "backup" "B11b undo names the missing backup"
assert_eq "$(status_line)" "ON" "B11b status unchanged after refused undo"
mv "$MOCK_ROOT/backups-aside" "$CF_SUPPORT/backups"

# A hand edit to a kit-written file makes undo refuse and name the file.
printf '\n// edited by hand\n' >> "$NEWD/lib/engine.mjs"
he_rc=0
he_err="$(bash "$KIT/apply.sh" undo 2>&1)" || he_rc=$?
[ "$he_rc" -ne 0 ] || { echo "FAIL: B11b undo succeeded after a hand edit" >&2; exit 1; }
assert_contains "$he_err" "lib/engine.mjs" "B11b undo names the edited file"
assert_contains "$he_err" "--force" "B11b undo points at --force"
assert_eq "$(status_line)" "ON" "B11b status unchanged after refused undo"

# Live data the dispatcher writes while ON stays after undo.
printf '{"risk":1}\n' > "$NEWD/risk-test.json"
printf '{"locks":[]}\n' > "$NEWD/auto-merge-locks.json"

f_rc=0
f_out="$(APPLY_WAIT=15 bash "$KIT/apply.sh" undo --force 2>&1)" || f_rc=$?
assert_eq "$f_rc" "0" "B11b undo --force exit code: $f_out"
assert_eq "$(status_line)" "OFF" "B11b status after undo --force"
[ -f "$OLDD/risk-test.json" ] || { echo "FAIL: B11b risk-test.json lost" >&2; exit 1; }
[ -f "$OLDD/auto-merge-locks.json" ] || { echo "FAIL: B11b auto-merge-locks.json lost" >&2; exit 1; }
if grep -q 'edited by hand' "$OLDD/lib/engine.mjs"; then
  echo "FAIL: B11b engine.mjs was not restored from the backup" >&2; exit 1
fi

step_ok "B11 undo restores; --force needed after a hand edit; status reads each state"
