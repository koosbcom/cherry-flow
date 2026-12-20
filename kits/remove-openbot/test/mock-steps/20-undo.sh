#!/usr/bin/env bash
# B11 undo restores; --force needed after a hand edit; status reads each state.
set -euo pipefail
# shellcheck source=../mock-lib.sh
source "$KIT/test/mock-lib.sh"

DOMAIN="gui/$(id -u)"

# Records each launchctl call with its exit code and whether the new plist is in LaunchAgents at that moment.
make_trace_bin() {
  local bin="$1"
  mkdir -p "$bin"
  cat <<'WRAP' > "$bin/launchctl"
#!/usr/bin/env bash
plist_before=0
[ -e "$LAUNCH_AGENTS/$NEW_LABEL.plist" ] && plist_before=1
rc=0
"$MOCK_FAKE_BIN/launchctl" "$@" || rc=$?
node -e '
  const fs = require("fs");
  const [traceFile, rcStr, plistStr, ...argv] = process.argv.slice(1);
  fs.appendFileSync(traceFile, JSON.stringify({ argv, rc: Number(rcStr), newPlist: plistStr === "1" }) + "\n");
' "$UNDO_TRACE" "$rc" "$plist_before" "$@"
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
  // The new label is disabled only after print says 113 and its plist is out of LaunchAgents.
  const disables = rows.map((r, i) => [r, i]).filter(([r]) => r.argv[0] === "disable" && r.argv[1] === `${domain}/${newLabel}`);
  if (disables.length !== 1) { console.error("FAIL: B11a expected one disable of the new label, got", disables.length, rows); process.exit(1); }
  for (const [r, i] of disables) {
    if (i < gone) { console.error("FAIL: B11a new label disabled before print returned 113", rows); process.exit(1); }
    if (r.newPlist) { console.error("FAIL: B11a new label disabled while its plist was still in LaunchAgents", rows); process.exit(1); }
  }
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

backup_dir="$(find "$CF_SUPPORT/backups" -maxdepth 1 -mindepth 1 -type d -name 'remove-openbot-*' | sort | tail -n 1)"

# An empty hash list makes undo refuse, even after a hand edit (F1).
cp "$backup_dir/written-hashes.sha256" "$MOCK_ROOT/hashes-aside"
: > "$backup_dir/written-hashes.sha256"
printf '\n// edited before the hash check\n' >> "$NEWD/lib/engine.mjs"
eh_rc=0
eh_err="$(bash "$KIT/apply.sh" undo 2>&1)" || eh_rc=$?
assert_eq "$eh_rc" "1" "B11b undo refuses an empty hash list: $eh_err"
assert_contains "$eh_err" "written-hashes.sha256" "B11b undo names the hash list"
assert_eq "$(status_line)" "ON" "B11b status unchanged after an empty hash list"
grep -q 'edited before the hash check' "$NEWD/lib/engine.mjs" || { echo "FAIL: B11b hand edit lost" >&2; exit 1; }
cp "$MOCK_ROOT/hashes-aside" "$backup_dir/written-hashes.sha256"

# A backup that lost a file undo needs makes it refuse before stopping the new job (F2).
mv "$backup_dir/scripts/slots.conf" "$MOCK_ROOT/slots-aside"
ms_rc=0
ms_err="$(bash "$KIT/apply.sh" undo --force 2>&1)" || ms_rc=$?
assert_eq "$ms_rc" "1" "B11b undo refuses a backup without scripts/slots.conf: $ms_err"
assert_contains "$ms_err" "scripts/slots.conf" "B11b undo names the missing backup file"
assert_eq "$(status_line)" "ON" "B11b status unchanged after a backup with a missing file"
mv "$MOCK_ROOT/slots-aside" "$backup_dir/scripts/slots.conf"

# A backup entry rollback cannot restore (a folder in place of a file) makes undo refuse too (F2).
mv "$backup_dir/dispatcher/lib/engine.mjs" "$MOCK_ROOT/engine-aside"
mkdir "$backup_dir/dispatcher/lib/engine.mjs"
bd_rc=0
bd_err="$(bash "$KIT/apply.sh" undo --force 2>&1)" || bd_rc=$?
assert_eq "$bd_rc" "1" "B11b undo refuses a folder in place of a backup file: $bd_err"
assert_contains "$bd_err" "dispatcher/lib/engine.mjs" "B11b undo names the unusable backup entry"
assert_eq "$(status_line)" "ON" "B11b status unchanged after an unusable backup entry"
rmdir "$backup_dir/dispatcher/lib/engine.mjs"
mv "$MOCK_ROOT/engine-aside" "$backup_dir/dispatcher/lib/engine.mjs"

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

step_ok "B11b --force needed after a hand edit; live data kept"

# --- B11c: status UNKNOWN makes undo refuse and change nothing ---
new_tree
snapshot unknown
u_status="$(status_line)"
case "$u_status" in
  "UNKNOWN "?*) ;;
  *) echo "FAIL: B11c expected 'UNKNOWN <reason>' without the old job, got: $u_status" >&2; exit 1 ;;
esac
u_rc=0
u_err="$(bash "$KIT/apply.sh" undo --force 2>&1)" || u_rc=$?
assert_eq "$u_rc" "1" "B11c undo refuses while status is UNKNOWN: $u_err"
assert_contains "$u_err" "UNKNOWN" "B11c undo names the status"
same_as_snapshot unknown
[ ! -s "$FAKE_LAUNCHCTL_LOG" ] || ! grep -qE '"(bootout|bootstrap|disable|enable)"' "$FAKE_LAUNCHCTL_LOG" || {
  echo "FAIL: B11c undo changed launchd state while UNKNOWN" >&2; exit 1; }

# Checks a refused undo left the dispatcher ON with the new job still loaded.
assert_still_on() {
  local tag="$1" nprc=0
  assert_eq "$(status_line)" "ON" "$tag status still ON"
  "$LAUNCHCTL" print "$DOMAIN/$NEW_LABEL" >/dev/null 2>&1 || nprc=$?
  [ "$nprc" -ne 113 ] || { echo "FAIL: $tag new job was booted out" >&2; exit 1; }
}

# --- B11d: added-files.txt in the backup is a broken symlink ---
new_tree
start_old_job
apply_rc=0
apply_out="$(APPLY_WAIT=15 bash "$KIT/apply.sh" apply 2>&1)" || apply_rc=$?
assert_eq "$apply_rc" "0" "B11d apply exit code: $apply_out"
backup_dir="$(find "$CF_SUPPORT/backups" -maxdepth 1 -mindepth 1 -type d -name 'remove-openbot-*' | sort | tail -n 1)"
rm "$backup_dir/added-files.txt"
ln -s "$MOCK_ROOT/no-such-file" "$backup_dir/added-files.txt"
d_rc=0
d_err="$(bash "$KIT/apply.sh" undo --force 2>&1)" || d_rc=$?
assert_eq "$d_rc" "1" "B11d undo refuses a broken added-files.txt: $d_err"
assert_contains "$d_err" "added-files.txt" "B11d undo names added-files.txt"
assert_still_on "B11d"
step_ok "B11d undo refuses an unreadable added-files.txt"

# --- B11e: the launchctl wrapper cannot be prepared (TMPDIR does not exist) ---
new_tree
start_old_job
apply_rc=0
apply_out="$(APPLY_WAIT=15 bash "$KIT/apply.sh" apply 2>&1)" || apply_rc=$?
assert_eq "$apply_rc" "0" "B11e apply exit code: $apply_out"
e_rc=0
e_err="$(TMPDIR="$MOCK_ROOT/no-such-dir" bash "$KIT/apply.sh" undo 2>&1)" || e_rc=$?
assert_eq "$e_rc" "1" "B11e undo refuses without a launchctl wrapper: $e_err"
assert_contains "$e_err" "could not prepare the launchctl wrapper" "B11e undo names the wrapper"
assert_still_on "B11e"
step_ok "B11e undo refuses when the launchctl wrapper cannot be prepared"

step_ok "B11 undo restores; --force needed after a hand edit; status reads each state"
