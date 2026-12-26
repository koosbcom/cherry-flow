#!/usr/bin/env bash
# CF-591: builds the app into a temporary folder and runs the visual plan probe on the sample board (in memory, no real
# board is read or written). Prints one PASS/FAIL line per scenario, S1 to S5, and exits non-zero if any fails.
#   scripts/visual-plan-probe.sh [<folder for the screenshots>]
set -euo pipefail
cd "$(dirname "$0")/.."
SHOTS="${1:-$(mktemp -d)/visual-plan-probe}"
APP="${TMPDIR:-/tmp}/cf"
scripts/build-app.sh --dest "$APP" >/dev/null
# English, so the screenshots read the same on every Mac.
"$APP/Cherry Flow.app/Contents/MacOS/CherryFlow" --sample --visual-plan-probe "$SHOTS" -AppleLanguages '(en)'
