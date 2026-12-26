#!/usr/bin/env bash
# CF-591: builds the app into a temporary folder and runs the visual plan probe on the sample board (in memory, no real
# board is read or written). Prints one PASS or FAIL line per scenario, S1 to S5; a scenario the app never reported counts
# as FAIL. The probe writes its screenshots into a fresh folder of its own; only when it exits 0 and its five screenshots are
# there, not empty and newer than the run's start, are those five copied into <folder>. On any failure nothing in <folder>
# is written or deleted. Exits 0 only then.
#   scripts/visual-plan-probe.sh [<folder for the screenshots>]
set -euo pipefail
cd "$(dirname "$0")/.."
DEST="${1:-$(mktemp -d)/visual-plan-probe}"
APP="${TMPDIR:-/tmp}/cf"
scripts/build-app.sh --dest "$APP" >/dev/null
RUN="$(mktemp -d)" # this run's screenshots, never mixed with an earlier run's
LOG="$(mktemp)"
START="$(mktemp)" # its time marks the start of this run, for the screenshots
sleep 1 # a screenshot written in the same second as START would not count as newer
status=0
# At most 5 minutes: a Mac that is locked, or has a system dialog in front, may never show the window, and the run must
# still end with a FAIL for each scenario it did not reach. English, so the screenshots read the same on every Mac.
"$APP/Cherry Flow.app/Contents/MacOS/CherryFlow" --sample --visual-plan-probe "$RUN" -AppleLanguages '(en)' > >(tee "$LOG") &
PROBE=$!
( sleep 300; kill "$PROBE" 2>/dev/null ) 2>/dev/null &
WATCH=$!
wait "$PROBE" || status=$?
kill "$WATCH" 2>/dev/null || true; wait "$WATCH" 2>/dev/null || true
sleep 1 # tee has written the last lines
for id in S1 S2 S3 S4 S5; do
  grep -q "^\(PASS\|FAIL\) $id: " "$LOG" || { echo "FAIL $id: the app stopped before reporting it (exit $status)"; status=1; }
done
grep -q '^FAIL ' "$LOG" && status=1
shots=()
if [ "$status" -eq 0 ]; then
  for id in S1 S2 S3 S4 S5; do
    found=$(find "$RUN" -maxdepth 1 -name "$id-*.png" -size +0 -newer "$START")
    if [ "$(printf '%s\n' "$found" | grep -c .)" -eq 1 ]; then shots+=("$found")
    else echo "FAIL $id: no screenshot of this run in $RUN"; status=1; fi
  done
fi
if [ "$status" -eq 0 ]; then
  mkdir -p "$DEST"
  cp "${shots[@]}" "$DEST"/
  echo "screenshots: ${#shots[@]} copied to $DEST"
fi
rm -rf "$RUN" "$LOG" "$START"
exit "$status"
