#!/usr/bin/env bash
# Remove-OpenBot kit entrypoint.
#   apply.sh check|apply|status|undo|retire-trello
# Env overrides (used by test-mock.sh):
#   DISPATCHER, OPENBOT_SCRIPTS, CF_SUPPORT, LAUNCHCTL, LAUNCH_AGENTS, STAT, OLD_LABEL, NEW_LABEL
set -euo pipefail

strip_slash() { [ "$1" = "/" ] && printf '/' || printf '%s' "${1%/}"; }

KIT="$(cd "$(dirname "$0")" && pwd)"
DISPATCHER="$(strip_slash "${DISPATCHER:-$HOME/OpenBot/scripts/dispatcher}")"
OLDD="$DISPATCHER"
OPENBOT_SCRIPTS="$(strip_slash "${OPENBOT_SCRIPTS:-$HOME/OpenBot/scripts}")"
CF_SUPPORT="$(strip_slash "${CF_SUPPORT:-$HOME/Library/Application Support/Cherry Flow}")"
NEWD="$CF_SUPPORT/dispatcher"
LAUNCHCTL="${LAUNCHCTL:-launchctl}"
LAUNCH_AGENTS="$(strip_slash "${LAUNCH_AGENTS:-$HOME/Library/LaunchAgents}")"
STAT="${STAT:-stat}"
USER_NAME="$(id -un)"
OLD_LABEL="${OLD_LABEL:-com.${USER_NAME}.openbot-dispatcher}"
NEW_LABEL="${NEW_LABEL:-com.${USER_NAME}.cherry-flow-dispatcher}"
DOMAIN="gui/$(id -u)"

verb="${1:-}"
case "$verb" in
  check|apply|status|undo|retire-trello)
    shift
    # shellcheck source=/dev/null
    source "$KIT/lib/$verb.sh"
    ;;
  *)
    echo "usage: apply.sh check|apply|status|undo|retire-trello" >&2
    exit 2
    ;;
esac
