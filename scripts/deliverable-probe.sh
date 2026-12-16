#!/usr/bin/env bash
# CF-343: builds the app into a temporary folder and runs the Deliverables form probe on the sample board (in memory,
# no real board is read or written). Prints one PASS/FAIL line per scenario and exits non-zero if any fails.
#   scripts/deliverable-probe.sh [<folder for the screenshots>]
set -euo pipefail
cd "$(dirname "$0")/.."
SHOTS="${1:-$(mktemp -d)/deliverable-probe}"
APP="$(mktemp -d)"
scripts/build-app.sh --dest "$APP" >/dev/null
# English, so the screenshots read the same on every Mac.
"$APP/Cherry Flow.app/Contents/MacOS/CherryFlow" --sample --deliverable-probe "$SHOTS" -AppleLanguages '(en)'
