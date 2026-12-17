#!/usr/bin/env bash
# Installs or updates the CherryAgent LaunchAgent (dev.cherryflow.agent) from the cherry-agent inside the app (CF-370).
# --app <path> picks the app (default ~/Applications/Cherry Flow.app). Every other argument goes to `cherry-agent install`,
# such as --migrate-label <old label> or --label <label> for a manual test.
set -euo pipefail
APP="$HOME/Applications/Cherry Flow.app"
ARGS=()
while [ $# -gt 0 ]; do
  case "$1" in
    --app) [ $# -ge 2 ] || { echo "--app needs a path"; exit 2; }; APP="$2"; shift 2 ;;
    *) ARGS+=("$1"); shift ;;
  esac
done
AGENT="$APP/Contents/MacOS/cherry-agent"
[ -x "$AGENT" ] || { echo "No cherry-agent in $APP. Build the app first: scripts/build-app.sh"; exit 1; }
exec "$AGENT" install --from "$AGENT" ${ARGS[@]+"${ARGS[@]}"}
