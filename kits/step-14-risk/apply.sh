#!/usr/bin/env bash
# Step-14 kit: puts the risk hook into the dispatcher, and takes it out again.
#   apply.sh check    checks the engine's anchors, core.mjs and cherry-risk; writes nothing
#   apply.sh apply    backs up lib/engine.mjs, copies lib/riskHook.mjs, patches the engine
#   apply.sh undo     restores the newest backup and removes lib/riskHook.mjs
#   apply.sh status   says what is in place
# DISPATCHER_DIR and CHERRY_RISK_BIN override the defaults below.
set -euo pipefail

KIT="$(cd "$(dirname "$0")" && pwd)"
DISPATCHER_DIR="${DISPATCHER_DIR:-$HOME/Library/Application Support/Cherry Flow/dispatcher}"
CHERRY_RISK_BIN="${CHERRY_RISK_BIN:-$HOME/Applications/Cherry Flow.app/Contents/MacOS/cherry-risk}"
ENGINE="$DISPATCHER_DIR/lib/engine.mjs"
CORE="$DISPATCHER_DIR/lib/core.mjs"
HOOK="$DISPATCHER_DIR/lib/riskHook.mjs"

say() { echo "step14: $*"; }
err() { echo "$*" >&2; }

# Runs all three checks, prints one stderr line per failure, and returns 1 if any failed.
run_checks() {
  local bad=0
  if [ ! -f "$ENGINE" ]; then
    err "engine not found: $ENGINE"; bad=1
  elif ! node "$KIT/patch-engine.mjs" check "$ENGINE" >/dev/null; then
    bad=1
  fi
  # Importing core.mjs only reads it; the check fails if the module throws or lacks the export.
  if ! CORE_FILE="$CORE" node --input-type=module -e '
      import { pathToFileURL } from "node:url";
      const m = await import(pathToFileURL(process.env.CORE_FILE).href);
      if (typeof m.autoMergeAllowed !== "function") process.exit(1);
    ' >/dev/null 2>&1; then
    err "core.mjs: autoMergeAllowed not exported"; bad=1
  fi
  if [ ! -f "$CHERRY_RISK_BIN" ] || [ ! -x "$CHERRY_RISK_BIN" ]; then
    err "cherry-risk not executable: $CHERRY_RISK_BIN"; bad=1
  fi
  return "$bad"
}

cmd_check() {
  if run_checks; then say "check passed for $DISPATCHER_DIR"; else err "step14: check failed, nothing written"; exit 1; fi
}

cmd_apply() {
  if ! run_checks; then err "step14: check failed, nothing written"; exit 1; fi
  local stamp backup
  stamp="$(date +%Y%m%d-%H%M%S)"
  backup="$DISPATCHER_DIR/backup-step14-$stamp"
  local n=1
  while [ -e "$backup" ]; do backup="$DISPATCHER_DIR/backup-step14-$stamp-$n"; n=$((n + 1)); done
  mkdir -p "$backup/lib"
  cp -p "$ENGINE" "$backup/lib/engine.mjs"
  cp "$KIT/lib/riskHook.mjs" "$HOOK"
  if ! node "$KIT/patch-engine.mjs" apply "$ENGINE"; then
    # The patch writes nothing on failure; take the copied hook back out so the folder is as it was.
    rm -f "$HOOK"
    err "step14: patch failed; engine unchanged, backup kept at $backup"
    exit 1
  fi
  say "applied; backup at $backup"
  say "undo with: DISPATCHER_DIR=\"$DISPATCHER_DIR\" $KIT/apply.sh undo"
}

newest_backup() {
  local d
  d="$(find "$DISPATCHER_DIR" -maxdepth 1 -type d -name 'backup-step14-*' | sort | tail -n 1)"
  [ -n "$d" ] && [ -f "$d/lib/engine.mjs" ] && echo "$d"
}

cmd_undo() {
  local backup
  if ! backup="$(newest_backup)"; then err "no backup-step14-* with lib/engine.mjs in $DISPATCHER_DIR"; exit 1; fi
  node "$KIT/patch-engine.mjs" undo "$ENGINE" "$backup/lib/engine.mjs" >/dev/null
  rm -f "$HOOK"
  say "restored lib/engine.mjs from $backup and removed lib/riskHook.mjs"
}

cmd_status() {
  say "dispatcher: $DISPATCHER_DIR"
  if [ -f "$ENGINE" ] && grep -q createRiskHook "$ENGINE"; then say "engine: patched"; else say "engine: not patched"; fi
  if [ -f "$HOOK" ]; then say "riskHook.mjs: present"; else say "riskHook.mjs: absent"; fi
  local backup
  if backup="$(newest_backup)"; then say "newest backup: $backup"; else say "newest backup: none"; fi
  if [ -x "$CHERRY_RISK_BIN" ]; then say "cherry-risk: $CHERRY_RISK_BIN"; else say "cherry-risk: not executable at $CHERRY_RISK_BIN"; fi
}

case "${1:-}" in
  check) cmd_check ;;
  apply) cmd_apply ;;
  undo) cmd_undo ;;
  status) cmd_status ;;
  *) err "usage: apply.sh check|apply|undo|status"; exit 2 ;;
esac
