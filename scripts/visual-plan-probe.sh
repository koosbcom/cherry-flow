#!/usr/bin/env bash
# CF-591: builds the app into a temporary folder and runs the visual plan probe on the sample board (in memory, no real
# board is read or written). Prints one result line per scenario, S1 to S5, after its screenshot was checked: a PASS whose
# screenshot is missing becomes that scenario's FAIL, and a scenario the app never reported counts as FAIL. The probe writes
# its screenshots into a fresh folder of its own. Only when every scenario passed are the five published into <folder>: the
# five names there must be free or plain files (no links, folders or other kinds), the files are first copied into a
# temporary folder inside <folder>, and only then renamed into place, so <folder> gets all five or none, and no link is
# followed. Nothing else in <folder> is written or deleted. Exits 0 only when all five passed and were published.
#   scripts/visual-plan-probe.sh [<folder for the screenshots>]
set -euo pipefail
cd "$(dirname "$0")/.."
DEST="${1:-$(mktemp -d)/visual-plan-probe}"
APP="${TMPDIR:-/tmp}/cf"
scripts/build-app.sh --dest "$APP" >/dev/null
RUN="$(mktemp -d)" # this run's screenshots, never mixed with an earlier run's
LOG="$(mktemp)"
START="$(mktemp)" # its time marks the start of this run, for the screenshots
STAGE=""
trap 'rm -rf "$RUN" "$LOG" "$START" ${STAGE:+"$STAGE"}' EXIT
sleep 1 # a screenshot written in the same second as START would not count as newer
probe=0
# At most 5 minutes: a Mac that is locked, or has a system dialog in front, may never show the window, and the run must
# still end with a FAIL for each scenario it did not reach. English, so the screenshots read the same on every Mac.
# Its result lines are held back here and printed below, once each screenshot is checked.
"$APP/Cherry Flow.app/Contents/MacOS/CherryFlow" --sample --visual-plan-probe "$RUN" -AppleLanguages '(en)' > "$LOG" &
PROBE=$!
( sleep 300; kill "$PROBE" ) >/dev/null 2>&1 & # its output goes nowhere, so its sleep never holds a pipe on this script open
WATCH=$!
wait "$PROBE" || probe=$?
pkill -P "$WATCH" sleep 2>/dev/null || true; kill "$WATCH" 2>/dev/null || true; wait "$WATCH" 2>/dev/null || true
grep -v '^\(PASS\|FAIL\) S[1-5]: ' "$LOG" || true # the probe's other lines, such as where each screenshot went
status=0
shots=()
for id in S1 S2 S3 S4 S5; do
  line=$(grep -m1 "^\(PASS\|FAIL\) $id: " "$LOG" || true)
  found=$(find "$RUN" -maxdepth 1 -type f -name "$id-*.png" -size +0 -newer "$START")
  if [ -z "$line" ]; then
    echo "FAIL $id: the app stopped before reporting it (exit $probe)"; status=1
  elif [ "${line%%" "*}" = FAIL ]; then
    echo "$line"; status=1
  elif [ "$(printf '%s\n' "$found" | grep -c .)" -ne 1 ]; then
    echo "FAIL $id: ${line#PASS "$id": }, but no screenshot of this run in $RUN"; status=1
  else
    echo "$line"; shots+=("$found")
  fi
done
if [ "$status" -eq 0 ] && [ "$probe" -ne 0 ]; then echo "FAIL probe: every scenario passed but the app exited $probe"; status=1; fi
[ "$status" -eq 0 ] || exit 1

# Publish: all five or none, and no link followed.
if [ -L "$DEST" ] || { [ -e "$DEST" ] && [ ! -d "$DEST" ]; }; then echo "FAIL screenshots: $DEST is not a plain folder"; exit 1; fi
mkdir -p "$DEST"
for f in "${shots[@]}"; do
  target="$DEST/$(basename "$f")"
  if [ -L "$target" ] || { [ -e "$target" ] && [ ! -f "$target" ]; }; then
    echo "FAIL screenshots: $target is a link or not a plain file; nothing was copied"; exit 1
  fi
done
STAGE="$(mktemp -d "$DEST/.visual-plan-probe.XXXXXX")"
cp "${shots[@]}" "$STAGE"/ || { echo "FAIL screenshots: the copy into $DEST failed; nothing was copied"; exit 1; }
for f in "${shots[@]}"; do n=$(basename "$f"); mv -f "$STAGE/$n" "$DEST/$n"; done # renames: no link followed
echo "screenshots: ${#shots[@]} copied to $DEST"
