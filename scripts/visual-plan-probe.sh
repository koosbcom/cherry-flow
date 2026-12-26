#!/usr/bin/env bash
# CF-591: builds the app into a temporary folder and runs the visual plan probe on the sample board (in memory, no real
# board is read or written). Prints one PASS/FAIL line per scenario, S1 to S5. Exits 0 only when all five passed and
# five screenshots of this run are in the folder; a scenario the app never reported counts as FAIL.
#   scripts/visual-plan-probe.sh [<folder for the screenshots>]
set -euo pipefail
cd "$(dirname "$0")/.."
SHOTS="${1:-$(mktemp -d)/visual-plan-probe}"
APP="${TMPDIR:-/tmp}/cf"
scripts/build-app.sh --dest "$APP" >/dev/null
mkdir -p "$SHOTS"
rm -f "$SHOTS"/S[1-5]-*.png
LOG="$(mktemp)"
START="$(mktemp)" # its time marks the start of this run, for the screenshots
# English, so the screenshots read the same on every Mac.
status=0
# At most 5 minutes: a Mac that is locked, or has a system dialog in front, may never show the window, and the run must
# still end with a FAIL for each scenario it did not reach.
"$APP/Cherry Flow.app/Contents/MacOS/CherryFlow" --sample --visual-plan-probe "$SHOTS" -AppleLanguages '(en)' > >(tee "$LOG") &
PROBE=$!
( sleep 300; kill "$PROBE" 2>/dev/null ) 2>/dev/null &
WATCH=$!
wait "$PROBE" || status=$?
kill "$WATCH" 2>/dev/null || true; wait "$WATCH" 2>/dev/null || true
sleep 1 # tee has written the last lines
for id in S1 S2 S3 S4 S5; do
  grep -q "^\(PASS\|FAIL\) $id " "$LOG" || { echo "FAIL $id the app stopped before reporting it (exit $status)"; status=1; }
done
grep -q '^FAIL ' "$LOG" && status=1
shots=$(find "$SHOTS" -name 'S[1-5]-*.png' -size +0 -newer "$START" | wc -l | tr -d ' ')
[ "$shots" -eq 5 ] || { echo "FAIL screenshots: $shots of 5 written by this run in $SHOTS"; status=1; }
rm -f "$LOG" "$START"
exit "$status"
