#!/usr/bin/env bash
# CF-623: builds the app into a temporary folder and runs the infra diagram probe on the sample board (in memory, no real
# board is read or written). The probe gives the sample plan an invented infra diagram (the 8 kinds, each change, one fake,
# 2 support items) and checks on the proposed plan and on the created deliverable that infra-diagram is right of the user
# flow and infra-support under it. Prints one result line each, `plan` and `deliverable`, after its screenshot was checked:
# a PASS whose screenshot is missing becomes a FAIL, and one the app never reported counts as FAIL. Only when both passed
# are the two screenshots published into <folder>, the same way scripts/visual-plan-probe.sh publishes its five: all or
# none, no link followed, nothing else in <folder> written or deleted. Exits 0 only when both passed and were published.
#   scripts/infra-diagram-probe.sh [<folder for the screenshots>]
set -euo pipefail
cd "$(dirname "$0")/.."
DEST="${1:-$(mktemp -d)/infra-diagram-probe}"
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
# still end with a FAIL for each check it did not reach. English, so the screenshots read the same on every Mac.
# Its result lines are held back here and printed below, once each screenshot is checked.
"$APP/Cherry Flow.app/Contents/MacOS/CherryFlow" --sample --infra-diagram-probe "$RUN" -AppleLanguages '(en)' > "$LOG" &
PROBE=$!
( sleep 300; kill "$PROBE" ) >/dev/null 2>&1 & # its output goes nowhere, so its sleep never holds a pipe on this script open
WATCH=$!
wait "$PROBE" || probe=$?
pkill -P "$WATCH" sleep 2>/dev/null || true; kill "$WATCH" 2>/dev/null || true; wait "$WATCH" 2>/dev/null || true
grep -v '^\(PASS\|FAIL\) \(plan\|deliverable\): ' "$LOG" || true # the probe's other lines, such as where each screenshot went
status=0
shots=()
for id in plan deliverable; do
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

# Publish: both or none, and no link followed.
if [ -L "$DEST" ] || { [ -e "$DEST" ] && [ ! -d "$DEST" ]; }; then echo "FAIL screenshots: $DEST is not a plain folder"; exit 1; fi
mkdir -p "$DEST"
for f in "${shots[@]}"; do
  target="$DEST/$(basename "$f")"
  if [ -L "$target" ] || { [ -e "$target" ] && [ ! -f "$target" ]; }; then
    echo "FAIL screenshots: $target is a link or not a plain file; nothing was copied"; exit 1
  fi
done
STAGE="$(mktemp -d "$DEST/.infra-diagram-probe.XXXXXX")"
cp "${shots[@]}" "$STAGE"/ || { echo "FAIL screenshots: the copy into $DEST failed; nothing was copied"; exit 1; }
for f in "${shots[@]}"; do n=$(basename "$f"); mv -f "$STAGE/$n" "$DEST/$n"; done # renames: no link followed
echo "screenshots: ${#shots[@]} copied to $DEST"
