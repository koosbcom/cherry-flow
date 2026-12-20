#!/usr/bin/env bash
# Mock integration tests for apply.sh retire-trello:
#   B12  retire-trello drops the keychain key and the dispatcher still starts on cherry
#   B12b retire-trello refuses before 2026-12-23 and while the item exists
# Runs its own apply to reach ON; it never uses another step's state.
set -euo pipefail
# shellcheck source=../mock-lib.sh
source "$KIT/test/mock-lib.sh"

DOMAIN="gui/$(id -u)"

# Brings a fresh tree to ON through apply, with the fake security logging into the tree.
tree_on() {
  new_tree
  export FAKE_SECURITY_LOG="$MOCK_ROOT/security.log"
  : > "$FAKE_SECURITY_LOG"
  export FAKE_KEYCHAIN_ITEMS=""
  start_old_job
  local rc=0 out
  out="$(APPLY_WAIT=15 bash "$KIT/apply.sh" apply 2>&1)" || rc=$?
  assert_eq "$rc" "0" "apply before retire-trello: $out"
  assert_eq "$(bash "$KIT/apply.sh" status | head -n 1)" "ON" "status before retire-trello"
}

kickstarts() {
  grep -c '"kickstart"' "$FAKE_LAUNCHCTL_LOG" 2>/dev/null || true
}

# No call to the fake security may ask for a value (-w) or print attributes with the value (-g).
assert_security_log_clean() {
  if grep -E '"-w"|"-g"' "$FAKE_SECURITY_LOG" >&2; then
    echo "FAIL: security was called with -w or -g" >&2
    exit 1
  fi
  if grep -v '^\["find-generic-password",' "$FAKE_SECURITY_LOG" >&2; then
    echo "FAIL: security was called with something other than find-generic-password" >&2
    exit 1
  fi
}

# Runs retire-trello and expects a refusal that leaves the tree and the job alone.
expect_refusal() {
  local what="$1" today="$2" items="$3" needle="$4" rc=0 out before
  before="$(kickstarts)"
  snapshot "refuse"
  out="$(TODAY="$today" FAKE_KEYCHAIN_ITEMS="$items" bash "$KIT/apply.sh" retire-trello 2>&1)" || rc=$?
  if [ "$rc" -eq 0 ]; then
    echo "FAIL: B12b $what: retire-trello exited 0: $out" >&2
    exit 1
  fi
  assert_contains "$out" "$needle" "B12b $what message"
  same_as_snapshot "refuse"
  assert_eq "$(kickstarts)" "$before" "B12b $what: no kickstart"
  node -e '
    const c = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8"));
    if (!c.keychain) { console.error("FAIL: keychain removed on refusal"); process.exit(1); }
  ' "$NEWD/config.json"
}

# --- B12b: retire-trello refuses before 2026-12-23 and while the item exists ---
tree_on
expect_refusal "before the date" "2026-12-22" "" "2026-12-23"
expect_refusal "trello-key present" "2026-12-23" "trello-key" "delete-generic-password -s openbot-dispatcher -a trello-key"
expect_refusal "trello-token present" "2026-12-23" "trello-token" "delete-generic-password -s openbot-dispatcher -a trello-token"
expect_refusal "both present" "2026-12-24" "trello-key trello-token" "by hand"
expect_refusal "bad TODAY" "23/12/2026" "" "TODAY"
grep -q '"-a","trello-key"' "$FAKE_SECURITY_LOG" || { echo "FAIL: B12b never looked up trello-key" >&2; exit 1; }
grep -q '"-a","trello-token"' "$FAKE_SECURITY_LOG" || { echo "FAIL: B12b never looked up trello-token" >&2; exit 1; }
assert_security_log_clean

# Not ON (old job still running, nothing applied) -> refuse and change nothing.
new_tree
export FAKE_SECURITY_LOG="$MOCK_ROOT/security.log"
: > "$FAKE_SECURITY_LOG"
start_old_job
snapshot "off"
off_rc=0
off_out="$(TODAY=2026-12-23 FAKE_KEYCHAIN_ITEMS="" bash "$KIT/apply.sh" retire-trello 2>&1)" || off_rc=$?
[ "$off_rc" -ne 0 ] || { echo "FAIL: B12b retire-trello exited 0 while OFF: $off_out" >&2; exit 1; }
assert_contains "$off_out" "ON" "B12b not-ON message"
same_as_snapshot "off"
assert_security_log_clean

step_ok "B12b retire-trello refuses before 2026-12-23 and while the item exists"

# --- B12: retire-trello drops the keychain key and the dispatcher still starts on cherry ---
tree_on
cp "$NEWD/config.json" "$MOCK_ROOT/config.before.json"
cp "$NEWD/install.sh" "$MOCK_ROOT/install.before.sh"
install_mode_before="$(node -e 'process.stdout.write((require("fs").statSync(process.argv[1]).mode & 0o777).toString(8))' "$NEWD/install.sh")"
before_kick="$(kickstarts)"
sec_lines_before="$(wc -l < "$FAKE_SECURITY_LOG" | tr -d ' ')"
old_pid="$(tr -d '[:space:]' < "$NEWD/dispatcher.lock")"
ticks_before="$(grep -c '"kind":"tick","store":"cherry"' "$NEWD/events.jsonl" || true)"
rc=0
out="$(TODAY=2026-12-23 bash "$KIT/apply.sh" retire-trello 2>&1)" || rc=$?
assert_eq "$rc" "0" "B12 retire-trello exit code: $out"

# config.json: no keychain, everything else unchanged.
node -e '
  const fs = require("fs");
  const [beforeFile, afterFile] = process.argv.slice(1);
  const before = JSON.parse(fs.readFileSync(beforeFile, "utf8"));
  const after = JSON.parse(fs.readFileSync(afterFile, "utf8"));
  if (Object.prototype.hasOwnProperty.call(after, "keychain")) { console.error("FAIL: config.json still has keychain"); process.exit(1); }
  delete before.keychain;
  const a = JSON.stringify(before), b = JSON.stringify(after);
  if (a !== b) { console.error("FAIL: config.json changed beyond keychain\n" + a + "\n" + b); process.exit(1); }
  if (after.store?.kind !== "cherry") { console.error("FAIL: store.kind is not cherry"); process.exit(1); }
' "$MOCK_ROOT/config.before.json" "$NEWD/config.json"
ls "$NEWD"/config.json.* >/dev/null 2>&1 && { echo "FAIL: temp file left next to config.json" >&2; exit 1; }

# install.sh: no security, still valid bash, same mode, the rest of check() kept.
if grep -n 'security' "$NEWD/install.sh" >&2; then
  echo "FAIL: install.sh still calls security" >&2
  exit 1
fi
grep -q 'keychain' "$NEWD/install.sh" && { echo "FAIL: install.sh still has the keychain check" >&2; exit 1; }
bash -n "$NEWD/install.sh"
grep -q '== gh:' "$NEWD/install.sh" || { echo "FAIL: install.sh lost the gh check" >&2; exit 1; }
grep -q '== tests:' "$NEWD/install.sh" || { echo "FAIL: install.sh lost the tests check" >&2; exit 1; }
assert_eq "$(node -e 'process.stdout.write((require("fs").statSync(process.argv[1]).mode & 0o777).toString(8))' "$NEWD/install.sh")" "$install_mode_before" "B12 install.sh mode"
assert_eq "$(( $(wc -l < "$MOCK_ROOT/install.before.sh") - $(wc -l < "$NEWD/install.sh") ))" "2" "B12 install.sh lost exactly the two keychain lines"

# Both originals are kept in a backup.
backup="$(find "$CF_SUPPORT/backups" -maxdepth 1 -mindepth 1 -type d -name 'retire-trello-*' | sort | tail -n 1)"
[ -n "$backup" ] || { echo "FAIL: no retire-trello backup" >&2; exit 1; }
cmp -s "$backup/config.json" "$MOCK_ROOT/config.before.json" || { echo "FAIL: backup config.json differs from the original" >&2; exit 1; }
cmp -s "$backup/install.sh" "$MOCK_ROOT/install.before.sh" || { echo "FAIL: backup install.sh differs from the original" >&2; exit 1; }

# The job was restarted with kickstart -k on the new label.
assert_eq "$(kickstarts)" "$((before_kick + 1))" "B12 one kickstart"
grep -qF "[\"kickstart\",\"-k\",\"$DOMAIN/$NEW_LABEL\"]" "$FAKE_LAUNCHCTL_LOG" || { echo "FAIL: no kickstart -k $DOMAIN/$NEW_LABEL" >&2; exit 1; }

# The stand-in restarted on cherry and keeps writing events.jsonl without calling security.
i=0
new_pid="$old_pid"
while [ "$i" -lt 50 ]; do
  new_pid="$(tr -d '[:space:]' < "$NEWD/dispatcher.lock" 2>/dev/null || true)"
  [ -n "$new_pid" ] && [ "$new_pid" != "$old_pid" ] && break
  sleep 0.1
  i=$((i + 1))
done
[ "$new_pid" != "$old_pid" ] || { echo "FAIL: dispatcher did not restart after retire-trello" >&2; exit 1; }
kill -0 "$new_pid"
i=0
while [ "$i" -lt 50 ]; do
  ticks_after="$(grep -c '"kind":"tick","store":"cherry"' "$NEWD/events.jsonl" || true)"
  [ "$ticks_after" -gt "$ticks_before" ] && break
  sleep 0.1
  i=$((i + 1))
done
[ "$ticks_after" -gt "$ticks_before" ] || { echo "FAIL: events.jsonl got no new cherry tick after the restart" >&2; exit 1; }
grep -q '"kind":"keychain"' "$NEWD/events.jsonl" && { echo "FAIL: dispatcher logged a keychain read" >&2; exit 1; }
# retire-trello itself makes exactly two lookups; the restarted dispatcher makes none.
assert_eq "$(wc -l < "$FAKE_SECURITY_LOG" | tr -d ' ')" "$((sec_lines_before + 2))" "B12 only retire-trello's two lookups reached security"
assert_security_log_clean

assert_eq "$(bash "$KIT/apply.sh" status | head -n 1)" "ON" "B12 status after retire-trello"

# B1 passes with only the ~/OpenBot/Shared/ exception left.
( cd "$NEWD" && node --test test/no-openbot.test.mjs )

# A second run sees nothing left to do and changes nothing.
snapshot "again"
again_rc=0
again_out="$(TODAY=2026-12-23 bash "$KIT/apply.sh" retire-trello 2>&1)" || again_rc=$?
assert_eq "$again_rc" "0" "B12 second retire-trello: $again_out"
assert_contains "$again_out" "already" "B12 second retire-trello message"
same_as_snapshot "again"

step_ok "B12 retire-trello drops the keychain key and the dispatcher still starts on cherry"
