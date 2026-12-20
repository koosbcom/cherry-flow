#!/bin/bash
# slot-run.sh: run a heavy command (Maven, Docker stack, full test suite) in a shared slot.
# Waits for a free slot by itself (first come, first served), never asks anyone.
# Kills the run after MAX_MIN minutes and frees the slot.
# macOS-safe: bash 3.2, no flock, no GNU timeout. Locks are atomic mkdir directories.
#
# Usage: ~/OpenBot/scripts/slot-run.sh <command> [args...]
#   e.g. ~/OpenBot/scripts/slot-run.sh mvn -o verify
# Env:   SLOT_OWNER=<agent name>  (shown in status)   SLOT_MAX_MIN=45
# Status: ~/OpenBot/scripts/slot-run.sh --status

set -u
BASE="${HOME}/.openbot-slots"
CONF="${HOME}/OpenBot/scripts/slots.conf"   # one line: SLOTS=<n>, set from measurement
SLOTS=2
[ -f "$CONF" ] && . "$CONF"
MAX_MIN="${SLOT_MAX_MIN:-45}"
OWNER="${SLOT_OWNER:-unknown}"
POLL=15
mkdir -p "$BASE" "$BASE/queue"

if [ "${1:-}" = "--status" ]; then
  i=1
  while [ "$i" -le "$SLOTS" ]; do
    if [ -d "$BASE/slot-$i" ]; then echo "slot $i: $(cat "$BASE/slot-$i/info" 2>/dev/null)"; else echo "slot $i: free"; fi
    i=$((i + 1))
  done
  echo "waiting: $(ls "$BASE/queue" 2>/dev/null | wc -l | tr -d ' ')"
  exit 0
fi
[ $# -eq 0 ] && { echo "usage: slot-run.sh <command> [args...]" >&2; exit 2; }

# Queue ticket: name sorts by time, so the oldest waiter goes first.
TICKET="$BASE/queue/$(date +%s)-$$"
echo "$OWNER $*" > "$TICKET"
SLOT=""
CHILD=""
GUARD=""
alive() {   # running and not a zombie
  local st
  st=$(ps -o stat= -p "$1" 2>/dev/null)
  [ -n "$st" ] && [ "${st#Z}" = "$st" ]
}
cleanup() {
  [ -n "$GUARD" ] && kill "$GUARD" 2>/dev/null   # guard is ours: never outlives the wrapper
  rm -f "$TICKET"
  [ -n "$SLOT" ] && rm -rf "$BASE/slot-$SLOT"
}
on_signal() {   # wrapper stopped: stop our run too (TERM, 20 s grace, KILL), then free the slot
  if [ -n "$CHILD" ] && alive "$CHILD"; then
    kill -TERM "$CHILD" 2>/dev/null
    n=0; while [ "$n" -lt 20 ] && alive "$CHILD"; do sleep 1; n=$((n + 1)); done
    kill -KILL "$CHILD" 2>/dev/null
  fi
  exit 143
}
trap cleanup EXIT
trap on_signal INT TERM

reclaim_stale() {   # a slot whose holder process died is freed
  local d="$1" pid
  pid=$(cat "$d/pid" 2>/dev/null)
  if [ -n "$pid" ] && ! kill -0 "$pid" 2>/dev/null; then rm -rf "$d"; fi
}

waited=0
while :; do
  # Drop queue tickets whose waiter died.
  for t in "$BASE"/queue/*; do
    [ -e "$t" ] || continue
    p="${t##*-}"; kill -0 "$p" 2>/dev/null || rm -f "$t"
  done
  first=$(ls "$BASE/queue" | sort | head -1)
  if [ "$BASE/queue/$first" = "$TICKET" ]; then
    i=1
    while [ "$i" -le "$SLOTS" ]; do
      [ -d "$BASE/slot-$i" ] && reclaim_stale "$BASE/slot-$i"
      if mkdir "$BASE/slot-$i" 2>/dev/null; then
        SLOT=$i
        echo $$ > "$BASE/slot-$i/pid"
        echo "$OWNER since $(date '+%H:%M') max ${MAX_MIN}m: $*" > "$BASE/slot-$i/info"
        break 2
      fi
      i=$((i + 1))
    done
  fi
  [ $((waited % 300)) -eq 0 ] && echo "slot-run: waiting for a slot (${waited}s), position $(ls "$BASE/queue" | sort | grep -n "$(basename "$TICKET")" | cut -d: -f1)" >&2
  sleep "$POLL"; waited=$((waited + POLL))
done
rm -f "$TICKET"
echo "slot-run: slot $SLOT acquired after ${waited}s" >&2

"$@" &
CHILD=$!
# Guard: its sleeps get no stdout/stderr, so a leftover sleep can never hold the
# caller's pipe open; on TERM (sent by cleanup) it kills its own sleep and exits.
( GS=""
  trap 'kill "$GS" 2>/dev/null; exit 0' TERM
  trap '' INT
  sleep $((MAX_MIN * 60)) </dev/null >/dev/null 2>&1 & GS=$!; wait "$GS"
  if kill -0 "$CHILD" 2>/dev/null; then
    echo "slot-run: ${MAX_MIN} min cap reached, killing run" >&2
    echo "$(date '+%F %T') cap-kill $OWNER: $*" >> "$BASE/cap-kills.log"
    kill -TERM "$CHILD" 2>/dev/null
    sleep 20 </dev/null >/dev/null 2>&1 & GS=$!; wait "$GS"
    kill -KILL "$CHILD" 2>/dev/null
  fi ) &
GUARD=$!
wait "$CHILD"; rc=$?
exit $rc   # cleanup (EXIT trap) stops the guard
