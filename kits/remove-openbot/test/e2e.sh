#!/usr/bin/env bash
# End-to-end scenarios S1-S5 for RemoveOpenBotEndToEndTests (Tests/CherryCoreTests).
# Usage: bash test/e2e.sh <S1|S2|S3|S4|S5> <out dir>
# Each run builds a fresh tree with new_tree under $TMPDIR, runs the kit there with the fake launchctl and security,
# writes what it saw into <out dir> as plain files, then stops the fake jobs and leaves the tree for the caller to
# check and remove (the caller owns $TMPDIR). It asserts nothing itself beyond the steps having run.
set -euo pipefail

KIT="$(cd "$(dirname "$0")/.." && pwd)"
export KIT
SCENARIO="${1:?usage: e2e.sh <S1..S5> <out dir>}"
OUT="${2:?usage: e2e.sh <S1..S5> <out dir>}"
mkdir -p "$OUT"
# shellcheck source=mock-lib.sh
source "$KIT/test/mock-lib.sh"

DOMAIN="gui/$(id -u)"

# Stops every fake job this tree started, the way cleanup_tree does, but keeps the files.
stop_jobs() {
  local pf pid
  [ -n "$_MOCK_OWNED_LC_DIR" ] && [ -d "$_MOCK_OWNED_LC_DIR/meta" ] || return 0
  for pf in "$_MOCK_OWNED_LC_DIR"/meta/*.pid; do
    [ -f "$pf" ] || continue
    if _pid_file_matches_owned "$pf"; then
      pid="$(cat "$pf" 2>/dev/null || true)"
      kill -TERM "$pid" 2>/dev/null || true
      sleep 0.1
      kill -KILL "$pid" 2>/dev/null || true
    fi
    rm -f "$pf" "$pf.lstart" "$pf.token"
  done
}

fresh_tree() {
  new_tree
  trap stop_jobs EXIT
  export FAKE_SECURITY_LOG="$MOCK_ROOT/security.log"
  : > "$FAKE_SECURITY_LOG"
  export FAKE_KEYCHAIN_ITEMS=""
  printf '%s\n' "$HOME" > "$OUT/home"
}

# Runs a kit command, keeping its output and exit code in <out>/<name>.out and <name>.rc.
run() {
  local name="$1" rc=0
  shift
  "$@" > "$OUT/$name.out" 2>&1 || rc=$?
  printf '%s\n' "$rc" > "$OUT/$name.rc"
}

# Saves `launchctl print` for one label: its output and exit code.
print_label() {
  local name="$1" label="$2" rc=0
  "$LAUNCHCTL" print "$DOMAIN/$label" > "$OUT/$name.out" 2>&1 || rc=$?
  printf '%s\n' "$rc" > "$OUT/$name.rc"
}

now_ms() { node -e 'process.stdout.write(String(Date.now()))'; }

# Waits up to 5 s for the folder's events.jsonl to have more than <n> lines.
wait_events() {
  local file="$1" n="$2" i=0
  while [ "$i" -lt 50 ]; do
    [ -f "$file" ] && [ "$(wc -l < "$file" | tr -d ' ')" -gt "$n" ] && return 0
    sleep 0.1
    i=$((i + 1))
  done
}

applied_tree() {
  fresh_tree
  start_old_job
  wc -l < "$OLDD/events.jsonl" | tr -d ' ' > "$OUT/events-before"
  now_ms > "$OUT/swap-ms"
  APPLY_WAIT=15 run apply bash "$KIT/apply.sh" apply
  run status bash "$KIT/apply.sh" status
}

case "$SCENARIO" in
  S1)
    applied_tree
    wait_events "$NEWD/events.jsonl" "$(cat "$OUT/events-before")"
    print_label new-label "$NEW_LABEL"
    print_label old-label "$OLD_LABEL"
    ;;
  S2)
    applied_tree
    ;;
  S3)
    applied_tree
    HOME="$HOME" node "$KIT/test/e2e-prompt.mjs" "$NEWD" > "$OUT/prompt.json"
    ;;
  S4)
    run test-mock bash "$KIT/test-mock.sh"
    applied_tree
    APPLY_WAIT=15 run undo bash "$KIT/apply.sh" undo
    run status-after-undo bash "$KIT/apply.sh" status
    print_label old-label "$OLD_LABEL"
    print_label new-label "$NEW_LABEL"
    ;;
  S5)
    applied_tree
    lines="$(wc -l < "$NEWD/events.jsonl" | tr -d ' ')"
    TODAY=2026-12-23 run retire-trello bash "$KIT/apply.sh" retire-trello
    wait_events "$NEWD/events.jsonl" "$lines"
    printf '%s\n' "$lines" > "$OUT/events-before-retire"
    print_label new-label "$NEW_LABEL"
    run b1 bash -c 'cd "$1" && node --test test/no-openbot.test.mjs' _ "$NEWD"
    cp "$FAKE_SECURITY_LOG" "$OUT/security.log"
    ;;
  *)
    echo "unknown scenario: $SCENARIO" >&2
    exit 2
    ;;
esac
echo "scenario $SCENARIO done"
