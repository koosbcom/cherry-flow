#!/usr/bin/env bash
# The switch from the Node dispatcher to the Swift one inside cherry-agent (CF-385), in four steps:
#   install  new agent (stopping the old one), dispatcher.json from Node's config, Node's prompts, mode shadow
#   compare  the shadow run's report since install
#   switch   only on PASS (or CAP REACHED with --force-cap): stop the Node job, import its state.json, mode live
#   undo     mode off, start the Node job again, list the Swift events since the switch to redo by hand
# Every step reads the Node folder and never writes in it. Keychain items are only printed as `security` commands.
# For tests: HOME, LAUNCHCTL and CHERRY_AGENT replace the real ones; SWITCH_WAIT_SECONDS caps the wait for the Node job to stop.
set -euo pipefail

usage() {
  cat <<'EOF'
usage: dispatcher-switch.sh install|compare|switch|undo --node-dir DIR --node-label LABEL --old-agent-label LABEL
                            [--dry-run] [--force-cap] [--keychain-service NAME]
  --node-dir          the Node dispatcher's folder (config.json, state.json, events.jsonl, prompts/); only read
  --node-label        the Node dispatcher's launchd label
  --old-agent-label   the launchd label of the agent cherry-agent install replaces
  --dry-run           print each step, run none
  --force-cap         switch: go ahead on CAP REACHED (Sergio's call)
  --keychain-service  install: the service the old Keychain items live under, for the printed commands
EOF
}

die() { echo "dispatcher-switch: $*" >&2; exit 1; }

[ $# -ge 1 ] || { usage >&2; exit 2; }
STEP="$1"; shift
case "$STEP" in install|compare|switch|undo) ;; -h|--help|help) usage; exit 0 ;; *) usage >&2; exit 2 ;; esac

NODE_DIR="" NODE_LABEL="" OLD_LABEL="" DRY=0 FORCE_CAP=0 KEYCHAIN_SERVICE="<old service>"
need() { [ $# -ge 2 ] && [ -n "$2" ] && [ "${2#--}" = "$2" ] || die "$1 needs a value"; }
while [ $# -gt 0 ]; do
  case "$1" in
    --node-dir) need "$@"; NODE_DIR="$2"; shift 2 ;;
    --node-label) need "$@"; NODE_LABEL="$2"; shift 2 ;;
    --old-agent-label) need "$@"; OLD_LABEL="$2"; shift 2 ;;
    --keychain-service) need "$@"; KEYCHAIN_SERVICE="$2"; shift 2 ;;
    --dry-run) DRY=1; shift ;;
    --force-cap) FORCE_CAP=1; shift ;;
    *) usage >&2; die "unknown argument: $1" ;;
  esac
done
# No defaults: the Node folder and both labels are Sergio's to name.
[ -n "$NODE_DIR" ] || die "--node-dir is required"
[ -n "$NODE_LABEL" ] || die "--node-label is required"
[ -n "$OLD_LABEL" ] || die "--old-agent-label is required"
NODE_DIR="${NODE_DIR%/}"

LAUNCHCTL="${LAUNCHCTL:-/bin/launchctl}"
CHERRY_AGENT="${CHERRY_AGENT:-$HOME/Applications/Cherry Flow.app/Contents/MacOS/cherry-agent}"
WAIT_SECONDS="${SWITCH_WAIT_SECONDS:-30}"
SUPPORT="$HOME/Library/Application Support/Cherry Flow"
CONFIG="$SUPPORT/dispatcher.json"
KNOWN="$SUPPORT/known-differences.txt"
SINCE_FILE="$SUPPORT/dispatcher-switch-since.txt"
SWITCHED_FILE="$SUPPORT/dispatcher-switch-switched.txt"
DOMAIN="gui/$(id -u)"

# Prints the command; runs it unless --dry-run.
run() {
  printf '+'; printf ' %q' "$@"; printf '\n'
  [ "$DRY" = 1 ] || "$@"
}
note() { echo "- $*"; }

# dispatcher.json's "mode", in place, written to a temporary file and moved, so the agent never reads half a file.
set_mode() {
  local mode="$1"
  echo "+ set \"mode\": \"$mode\" in $CONFIG"
  [ "$DRY" = 1 ] && return 0
  [ -f "$CONFIG" ] || die "no $CONFIG; run install first"
  grep -Eq '"mode"[[:space:]]*:[[:space:]]*"[a-z]*"' "$CONFIG" || die "$CONFIG has no \"mode\"; set it to \"$mode\" by hand"
  local tmp="$CONFIG.switch-tmp"
  sed -E "s/\"mode\"([[:space:]]*):([[:space:]]*)\"[a-z]*\"/\"mode\"\1:\2\"$mode\"/" "$CONFIG" > "$tmp"
  mv "$tmp" "$CONFIG"
}

compare_report() {
  [ -f "$SINCE_FILE" ] || die "no $SINCE_FILE; run install first"
  local since; since="$(tr -d '[:space:]' < "$SINCE_FILE")"
  "$CHERRY_AGENT" shadow-compare --node "$NODE_DIR/events.jsonl" --swift "$SUPPORT/shadow-events.jsonl" --known "$KNOWN" --since "$since"
}

loaded() { "$LAUNCHCTL" print "$DOMAIN/$NODE_LABEL" >/dev/null 2>&1; }

case "$STEP" in
install)
  if [ "$DRY" = 0 ]; then
    [ -f "$NODE_DIR/config.json" ] || die "no config.json in $NODE_DIR"
    [ -x "$CHERRY_AGENT" ] || die "no cherry-agent at $CHERRY_AGENT; build the app first (scripts/build-app.sh)"
  fi
  run "$CHERRY_AGENT" install --migrate-label "$OLD_LABEL"
  overrides=()
  if [ "$DRY" = 1 ] || [ -f "$NODE_DIR/dispatcher-overrides.json" ]; then overrides=("$NODE_DIR/dispatcher-overrides.json"); fi
  run "$CHERRY_AGENT" migrate-config "$NODE_DIR/config.json" ${overrides[@]+"${overrides[@]}"} --out "$CONFIG" --mode shadow
  run mkdir -p "$SUPPORT/prompts"
  if [ "$DRY" = 1 ]; then
    echo "+ cp -p $NODE_DIR/prompts/*.md $SUPPORT/prompts/"
  else
    copied=0
    for f in "$NODE_DIR"/prompts/*.md; do
      [ -f "$f" ] || continue
      cp -p "$f" "$SUPPORT/prompts/"; copied=$((copied + 1))
    done
    note "copied $copied prompts to $SUPPORT/prompts"
  fi
  # Never truncated: Sergio adds lines to it during the shadow run.
  if [ "$DRY" = 1 ]; then echo "+ create $KNOWN empty if it is not there"
  elif [ -e "$KNOWN" ]; then note "kept $KNOWN as it is"
  else : > "$KNOWN"; note "created $KNOWN empty"; fi
  # The shadow run's first day; compare reads from here. Kept on a second install, so the 10-day cap keeps counting.
  if [ "$DRY" = 1 ]; then echo "+ save the start of the shadow run in $SINCE_FILE"
  elif [ -s "$SINCE_FILE" ]; then note "the shadow run started at $(cat "$SINCE_FILE") (delete $SINCE_FILE to start it again)"
  else date -u +%Y-%m-%dT%H:%M:%SZ > "$SINCE_FILE"; note "the shadow run starts at $(cat "$SINCE_FILE")"; fi
  echo
  echo "Keychain: copy each item by hand (this kit runs none of these). For every account under \"$KEYCHAIN_SERVICE\":"
  echo "  security find-generic-password -s \"$KEYCHAIN_SERVICE\" -a \"<account>\""
  echo "  security add-generic-password -U -s \"Cherry Flow\" -a \"<account>\" -w"
  echo "The second one asks for the value; paste it there, so it never lands in the shell history."
  ;;
compare)
  if [ "$DRY" = 1 ]; then
    echo "+ $CHERRY_AGENT shadow-compare --node $NODE_DIR/events.jsonl --swift $SUPPORT/shadow-events.jsonl --known $KNOWN --since <$SINCE_FILE>"
    exit 0
  fi
  compare_report
  ;;
switch)
  if [ "$DRY" = 1 ]; then
    echo "+ $CHERRY_AGENT shadow-compare ... (go on only on PASS, or CAP REACHED with --force-cap)"
  else
    [ -f "$NODE_DIR/state.json" ] || die "no state.json in $NODE_DIR"
    status=0; report="$(compare_report)" || status=$?
    verdict="$(printf '%s\n' "$report" | awk 'NF { last = $0 } END { print last }')"
    echo "$report"
    case "$verdict" in
      PASS) ;;
      "CAP REACHED"*) [ "$FORCE_CAP" = 1 ] || die "verdict: $verdict. Pass --force-cap to switch anyway." ;;
      *) die "verdict: ${verdict:-none (shadow-compare exited $status)}. Not switching." ;;
    esac
  fi
  run "$LAUNCHCTL" bootout "$DOMAIN/$NODE_LABEL" || true
  if [ "$DRY" = 1 ]; then
    echo "+ wait until $LAUNCHCTL print $DOMAIN/$NODE_LABEL fails (at most $WAIT_SECONDS s)"
  else
    waited=0
    while loaded; do
      [ "$waited" -lt "$WAIT_SECONDS" ] || die "$NODE_LABEL is still loaded after $WAIT_SECONDS s; nothing imported, mode unchanged"
      sleep 1; waited=$((waited + 1))
    done
    note "$NODE_LABEL is stopped"
  fi
  run "$CHERRY_AGENT" import-state "$NODE_DIR/state.json"
  # Where the live events start, so undo can list only what came after.
  if [ "$DRY" = 1 ]; then echo "+ save the switch time and the size of $SUPPORT/events.jsonl in $SWITCHED_FILE"
  else
    size=0; [ -f "$SUPPORT/events.jsonl" ] && size="$(wc -c < "$SUPPORT/events.jsonl" | tr -d ' ')"
    printf '%s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$size" > "$SWITCHED_FILE"
  fi
  set_mode live
  if [ "$DRY" = 1 ]; then note "dry run: nothing was run"; else note "switched: the Swift dispatcher is live"; fi
  ;;
undo)
  set_mode off
  plist="$HOME/Library/LaunchAgents/$NODE_LABEL.plist"
  [ "$DRY" = 1 ] || [ -f "$plist" ] || die "no $plist; start the Node job by hand"
  run "$LAUNCHCTL" bootstrap "$DOMAIN" "$plist"
  if [ "$DRY" = 1 ]; then echo "+ list the lines of $SUPPORT/events.jsonl written since the switch"; exit 0; fi
  echo
  if [ ! -f "$SWITCHED_FILE" ]; then
    note "no $SWITCHED_FILE: the switch never ran, so the Swift dispatcher did nothing live"
  else
    read -r at offset < "$SWITCHED_FILE"
    echo "Swift events since the switch at $at (redo them by hand where Node needs them):"
    if [ -f "$SUPPORT/events.jsonl" ]; then tail -c "+$((offset + 1))" "$SUPPORT/events.jsonl"; else echo "(none)"; fi
  fi
  ;;
esac
