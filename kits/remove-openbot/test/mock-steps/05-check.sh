#!/usr/bin/env bash
# B9: check succeeds on a clean tree and refuses all five failure classes without writing anything.
set -euo pipefail
# shellcheck source=../mock-lib.sh
source "$KIT/test/mock-lib.sh"

run_check() {
  local rc=0
  CHECK_OUT="$(bash "$KIT/apply.sh" check 2>&1)" || rc=$?
  CHECK_RC="$rc"
}

assert_no_legacy_slots_dir() {
  local ctx="$1"
  if [ -e "$HOME/.openbot-slots" ] || [ -L "$HOME/.openbot-slots" ]; then
    echo "FAIL: check created $HOME/.openbot-slots during $ctx" >&2
    exit 1
  fi
}

# 0. Clean tree passes and writes nothing (including not creating ~/.openbot-slots).
new_tree
snapshot
run_check
assert_eq "$CHECK_RC" "0" "clean tree check exit code: $CHECK_OUT"
assert_eq "$CHECK_OUT" "Ready to apply" "clean tree check output"
same_as_snapshot
assert_no_legacy_slots_dir "clean check"

# 1a. Different volume (R1.b).
new_tree
snapshot
FAKE_OTHER_VOLUME="$CF_SUPPORT" run_check
[ "$CHECK_RC" -ne 0 ] || { echo "FAIL: check should refuse other volume" >&2; exit 1; }
assert_contains "$CHECK_OUT" "volume" "other volume reason"
same_as_snapshot
assert_no_legacy_slots_dir "other volume"

# 1b. Symlinked CF_SUPPORT pointing to another volume (F3).
new_tree
other_vol="$MOCK_ROOT/external vol"
mkdir -p "$other_vol"
rm -rf "$CF_SUPPORT"
ln -s "$other_vol" "$CF_SUPPORT"
snapshot
FAKE_OTHER_VOLUME="$other_vol" run_check
[ "$CHECK_RC" -ne 0 ] || { echo "FAIL: check should refuse symlinked CF_SUPPORT on other volume" >&2; exit 1; }
assert_contains "$CHECK_OUT" "volume" "symlinked CF_SUPPORT other volume reason"
same_as_snapshot

# 1c. Regular file at CF_SUPPORT cannot contain NEWD (F3).
new_tree
rm -rf "$CF_SUPPORT"
echo "not a dir" > "$CF_SUPPORT"
snapshot
run_check
[ "$CHECK_RC" -ne 0 ] || { echo "FAIL: check should refuse regular file at CF_SUPPORT" >&2; exit 1; }
assert_contains "$CHECK_OUT" "$CF_SUPPORT" "non-directory CF_SUPPORT reason"
same_as_snapshot

# 2a. NEWD already exists as a directory and is not this kit's result (R1.c).
new_tree
mkdir -p "$NEWD"
echo "foreign" > "$NEWD/foreign.txt"
snapshot
run_check
[ "$CHECK_RC" -ne 0 ] || { echo "FAIL: check should refuse existing NEWD dir" >&2; exit 1; }
assert_contains "$CHECK_OUT" "$NEWD" "NEWD taken reason names NEWD"
same_as_snapshot

# 2b. Regular file occupying NEWD (R1.c + F8 snapshot support).
new_tree
echo "foreign file" > "$NEWD"
snapshot
run_check
[ "$CHECK_RC" -ne 0 ] || { echo "FAIL: check should refuse regular file at NEWD" >&2; exit 1; }
assert_contains "$CHECK_OUT" "$NEWD" "NEWD file reason names NEWD"
same_as_snapshot

# 3a. Slots busy (slot taken, R4.e).
new_tree
mkdir -p "$HOME/.openbot-slots/slot-1" "$HOME/.openbot-slots/queue"
echo "builder since 10:00 max 45m: swift test" > "$HOME/.openbot-slots/slot-1/info"
snapshot
run_check
[ "$CHECK_RC" -ne 0 ] || { echo "FAIL: check should refuse busy slot" >&2; exit 1; }
assert_contains "$CHECK_OUT" "slot" "busy slot reason"
same_as_snapshot

# 3b. Busy slot whose description ends with ': free' is still refused (F2).
new_tree
mkdir -p "$HOME/.openbot-slots/slot-1" "$HOME/.openbot-slots/queue"
echo "builder since 10:00 max 45m: echo : free" > "$HOME/.openbot-slots/slot-1/info"
snapshot
run_check
[ "$CHECK_RC" -ne 0 ] || { echo "FAIL: check should refuse busy slot ending in ': free'" >&2; exit 1; }
assert_contains "$CHECK_OUT" "slot" "busy slot ending in ': free' reason"
same_as_snapshot

# 3c. Busy slot without queue/ dir is refused without creating queue/ (F1).
new_tree
mkdir -p "$HOME/.openbot-slots/slot-1"
echo "builder since 10:00 max 45m: swift test" > "$HOME/.openbot-slots/slot-1/info"
snapshot
run_check
[ "$CHECK_RC" -ne 0 ] || { echo "FAIL: check should refuse busy slot without queue dir" >&2; exit 1; }
assert_contains "$CHECK_OUT" "slot" "busy slot without queue dir reason"
if [ -e "$HOME/.openbot-slots/queue" ]; then
  echo "FAIL: check created $HOME/.openbot-slots/queue" >&2
  exit 1
fi
same_as_snapshot

# 3d. Slots busy (waiter in queue, R4.e).
new_tree
mkdir -p "$HOME/.openbot-slots/queue"
echo "builder swift test" > "$HOME/.openbot-slots/queue/1700000000-99999"
snapshot
run_check
[ "$CHECK_RC" -ne 0 ] || { echo "FAIL: check should refuse non-empty queue" >&2; exit 1; }
assert_contains "$CHECK_OUT" "slot" "queue waiter reason"
same_as_snapshot

# 4a. Anchor drift in patch-dispatcher.mjs.
new_tree
node -e '
  const fs = require("fs");
  const p = process.argv[1];
  fs.writeFileSync(p, fs.readFileSync(p, "utf8").replace("${cfg.graphify.script} ${worktree}", "${cfg.graphify.other} ${worktree}"));
' "$DISPATCHER/lib/engine.mjs"
snapshot
run_check
[ "$CHECK_RC" -ne 0 ] || { echo "FAIL: check should refuse patch-dispatcher anchor drift" >&2; exit 1; }
assert_contains "$CHECK_OUT" "lib/engine.mjs" "patch-dispatcher anchor drift reason"
same_as_snapshot

# 4b. Anchor drift in patch-helpers.mjs.
new_tree
node -e '
  const fs = require("fs");
  const p = process.argv[1];
  fs.writeFileSync(p, fs.readFileSync(p, "utf8").replace("OpenBot/scripts/dispatcher/config.json", "elsewhere/config.json"));
' "$OPENBOT_SCRIPTS/graphify-card.sh"
snapshot
run_check
[ "$CHECK_RC" -ne 0 ] || { echo "FAIL: check should refuse patch-helpers anchor drift" >&2; exit 1; }
assert_contains "$CHECK_OUT" "graphify-card.sh" "patch-helpers anchor drift reason"
same_as_snapshot

# 4b2. Altered BASE in slot-run.sh must refuse without creating alternate-slots/queue (F1).
new_tree
mkdir -p "$HOME/.openbot-slots/queue"
node -e '
  const fs = require("fs");
  const p = process.argv[1];
  fs.writeFileSync(p, fs.readFileSync(p, "utf8").replace("BASE=\"${HOME}/.openbot-slots\"", "BASE=\"${HOME}/alternate-slots\""));
' "$OPENBOT_SCRIPTS/slot-run.sh"
snapshot
run_check
[ "$CHECK_RC" -ne 0 ] || { echo "FAIL: check should refuse altered BASE in slot-run.sh" >&2; exit 1; }
assert_contains "$CHECK_OUT" "slot-run.sh" "altered BASE anchor drift reason"
if [ -e "$HOME/alternate-slots" ]; then
  echo "FAIL: check created $HOME/alternate-slots" >&2
  exit 1
fi
same_as_snapshot

# 4c. Anchor drift in patch-install.mjs.
new_tree
node -e '
  const fs = require("fs");
  const p = process.argv[1];
  fs.writeFileSync(p, fs.readFileSync(p, "utf8").replace("D=\"$HOME/OpenBot/scripts/dispatcher\"; cd \"$D\"", "D=\"$HOME/elsewhere\"; cd \"$D\""));
' "$DISPATCHER/install.sh"
snapshot
run_check
[ "$CHECK_RC" -ne 0 ] || { echo "FAIL: check should refuse patch-install anchor drift" >&2; exit 1; }
assert_contains "$CHECK_OUT" "install.sh" "patch-install anchor drift reason"
same_as_snapshot

# 5. No GUI session (R2.f), and must not create ~/.openbot-slots (F1).
new_tree
snapshot
FAKE_NO_GUI=1 run_check
[ "$CHECK_RC" -ne 0 ] || { echo "FAIL: check should refuse without GUI session" >&2; exit 1; }
assert_contains "$CHECK_OUT" "GUI" "no GUI session reason"
same_as_snapshot
assert_no_legacy_slots_dir "no GUI session"

# 6. Multiple reasons are reported one line per reason.
new_tree
mkdir -p "$NEWD"
snapshot
FAKE_NO_GUI=1 run_check
[ "$CHECK_RC" -ne 0 ] || { echo "FAIL: check should refuse with multiple reasons" >&2; exit 1; }
assert_contains "$CHECK_OUT" "GUI" "multi-reason includes GUI"
assert_contains "$CHECK_OUT" "$NEWD" "multi-reason includes NEWD"
line_count="$(printf '%s\n' "$CHECK_OUT" | wc -l | tr -d ' ')"
[ "$line_count" -ge 2 ] || { echo "FAIL: expected at least 2 reason lines, got $line_count: $CHECK_OUT" >&2; exit 1; }
same_as_snapshot

step_ok "B9 check refuses: other volume, NEWD taken, slots busy, anchor drift, no GUI session"
