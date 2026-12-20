#!/usr/bin/env bash
# Mock integration tests for apply.sh retire-trello:
#   B12  retire-trello drops the keychain key and the dispatcher still starts on cherry
#   B12b retire-trello refuses before 2026-12-23 and while the item exists
#   F1-F6 (round 1) store.kind trello, kickstart failure, overlapping runs, failed restore,
#         big numbers in config.json, impossible TODAY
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
expect_refusal "impossible TODAY (F6)" "2026-12-32" "" "TODAY"
expect_refusal "impossible TODAY Feb 30 (F6)" "2027-02-30" "" "TODAY"

# F1: a dispatcher still on the trello store keeps its Keychain; refuse and do not restart it.
node -e '
  const fs = require("fs");
  const f = process.argv[1];
  const t = fs.readFileSync(f, "utf8");
  if (!t.includes("\"kind\": \"cherry\"")) process.exit(1);
  fs.writeFileSync(f, t.replace("\"kind\": \"cherry\"", "\"kind\": \"trello\""));
' "$NEWD/config.json"
expect_refusal "store.kind trello (F1)" "2026-12-23" "" "store.kind"
node -e '
  const fs = require("fs");
  const f = process.argv[1];
  fs.writeFileSync(f, fs.readFileSync(f, "utf8").replace("\"kind\": \"trello\"", "\"kind\": \"cherry\""));
' "$NEWD/config.json"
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

# A launchctl whose kickstart fails (and, with FAIL_KICK_LOCK, first makes that folder read-only).
# Lives in the current tree, so it is rebuilt after every new_tree.
make_fail_bin() {
  fail_bin="$MOCK_ROOT/fail-kick-bin"
  mkdir -p "$fail_bin"
  cat <<'WRAP' > "$fail_bin/launchctl"
#!/usr/bin/env bash
if [ "${1:-}" = "kickstart" ]; then
  [ -n "${FAIL_KICK_LOCK:-}" ] && chmod 555 "$FAIL_KICK_LOCK"
  echo "fake: kickstart refused" >&2
  exit 5
fi
exec "$MOCK_FAKE_BIN/launchctl" "$@"
WRAP
  chmod 755 "$fail_bin/launchctl"
}

# --- F2: a failed kickstart puts both files back, and the next run does everything, restart included ---
tree_on
cp "$NEWD/config.json" "$MOCK_ROOT/config.before.json"
cp "$NEWD/install.sh" "$MOCK_ROOT/install.before.sh"
make_fail_bin
f2_rc=0
f2_out="$(TODAY=2026-12-23 MOCK_FAKE_BIN="$MOCK_FAKE_BIN" LAUNCHCTL="$fail_bin/launchctl" bash "$KIT/apply.sh" retire-trello 2>&1)" || f2_rc=$?
[ "$f2_rc" -ne 0 ] || { echo "FAIL: F2 retire-trello exited 0 with a failing kickstart: $f2_out" >&2; exit 1; }
assert_contains "$f2_out" "put back config.json install.sh" "F2 message"
cmp -s "$NEWD/config.json" "$MOCK_ROOT/config.before.json" || { echo "FAIL: F2 config.json not put back" >&2; exit 1; }
cmp -s "$NEWD/install.sh" "$MOCK_ROOT/install.before.sh" || { echo "FAIL: F2 install.sh not put back" >&2; exit 1; }
f2_kicks="$(kickstarts)"
f2b_out="$(TODAY=2026-12-23 bash "$KIT/apply.sh" retire-trello 2>&1)" || { echo "FAIL: F2 second run: $f2b_out" >&2; exit 1; }
assert_contains "$f2b_out" "restarted" "F2 second run restarts"
assert_eq "$(kickstarts)" "$((f2_kicks + 1))" "F2 second run kickstarts once"
step_ok "F2 a failed kickstart puts both files back and the next run restarts the job"

# --- F4: a restore that fails is named, never claimed ---
tree_on
make_fail_bin
f4_rc=0
f4_out="$(TODAY=2026-12-23 MOCK_FAKE_BIN="$MOCK_FAKE_BIN" FAIL_KICK_LOCK="$NEWD" LAUNCHCTL="$fail_bin/launchctl" bash "$KIT/apply.sh" retire-trello 2>&1)" || f4_rc=$?
chmod 755 "$NEWD"
[ "$f4_rc" -ne 0 ] || { echo "FAIL: F4 retire-trello exited 0: $f4_out" >&2; exit 1; }
assert_contains "$f4_out" "could NOT put back config.json install.sh" "F4 message names both files"
case "$f4_out" in *"so the dispatcher files are as before"*) echo "FAIL: F4 claimed a restore: $f4_out" >&2; exit 1 ;; esac
step_ok "F4 a failed restore names the files still to recover"

# --- F3: overlapping runs are serialized; exactly one edits and restarts ---
tree_on
cp "$NEWD/config.json" "$MOCK_ROOT/config.before.json"
f3_kicks="$(kickstarts)"
f3_rc1=0; f3_rc2=0
TODAY=2026-12-23 FAKE_SECURITY_SLEEP=0.5 bash "$KIT/apply.sh" retire-trello > "$MOCK_ROOT/f3-1.out" 2>&1 &
f3_p1=$!
TODAY=2026-12-23 FAKE_SECURITY_SLEEP=0.5 bash "$KIT/apply.sh" retire-trello > "$MOCK_ROOT/f3-2.out" 2>&1 &
f3_p2=$!
wait "$f3_p1" || f3_rc1=$?
wait "$f3_p2" || f3_rc2=$?
f3_out="$(cat "$MOCK_ROOT/f3-1.out" "$MOCK_ROOT/f3-2.out")"
assert_eq "$(grep -c '^retire-trello: removed keychain' <<< "$f3_out" || true)" "1" "F3 exactly one run edits: $f3_out"
assert_eq "$(kickstarts)" "$((f3_kicks + 1))" "F3 exactly one kickstart"
# Each run sleeps 1 s in security while holding the lock, so the second one always meets it.
{ { [ "$f3_rc1" -eq 0 ] && [ "$f3_rc2" -ne 0 ]; } || { [ "$f3_rc1" -ne 0 ] && [ "$f3_rc2" -eq 0 ]; }; } || { echo "FAIL: F3 expected one success and one refusal: $f3_out" >&2; exit 1; }
assert_contains "$f3_out" "another remove-openbot apply, undo or retire-trello is running" "F3 the loser names the lock"
node -e '
  const c = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8"));
  if ("keychain" in c) { console.error("FAIL: F3 keychain came back"); process.exit(1); }
' "$NEWD/config.json"
grep -q security "$NEWD/install.sh" && { echo "FAIL: F3 install.sh has security again" >&2; exit 1; }
step_ok "F3 overlapping runs are serialized"

# --- B12: retire-trello drops the keychain key and the dispatcher still starts on cherry ---
tree_on
# F5: a number JSON.parse cannot hold must come out byte for byte.
node -e '
  const fs = require("fs");
  const f = process.argv[1];
  const t = fs.readFileSync(f, "utf8");
  fs.writeFileSync(f, t.replace("\"dryRun\": false,", "\"big\": 9223372036854775807,\n  \"dryRun\": false,"));
' "$NEWD/config.json"
grep -q '"big": 9223372036854775807,' "$NEWD/config.json" || { echo "FAIL: F5 setup" >&2; exit 1; }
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
# F5: the text is the original minus the three keychain lines, every other byte the same.
node -e '
  const fs = require("fs");
  const [src, out] = process.argv.slice(1);
  const lines = fs.readFileSync(src, "utf8").split("\n");
  const i = lines.indexOf("  \"keychain\": {");
  if (i < 0 || lines[i + 1] !== "    \"service\": \"openbot-dispatcher\"" || lines[i + 2] !== "  },") process.exit(1);
  lines.splice(i, 3);
  fs.writeFileSync(out, lines.join("\n"));
' "$MOCK_ROOT/config.before.json" "$MOCK_ROOT/config.expected.json"
assert_eq "$(( $(wc -l < "$MOCK_ROOT/config.before.json") - $(wc -l < "$MOCK_ROOT/config.expected.json") ))" "3" "F5 expected config drops three lines"
cmp -s "$MOCK_ROOT/config.expected.json" "$NEWD/config.json" || { diff -u "$MOCK_ROOT/config.expected.json" "$NEWD/config.json" >&2; echo "FAIL: F5 config.json changed beyond keychain" >&2; exit 1; }
ls "$NEWD"/config.json.* "$NEWD"/.config.json.* >/dev/null 2>&1 && { echo "FAIL: temp file left next to config.json" >&2; exit 1; }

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
