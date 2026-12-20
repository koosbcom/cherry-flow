#!/usr/bin/env bash
# Status checks on a fresh tree: OFF with old job loaded, UNKNOWN when old job is absent or booted out.
# Integration for ON runs through apply in D6.
set -euo pipefail
# shellcheck source=../mock-lib.sh
source "$KIT/test/mock-lib.sh"

# 1. Fresh tree with old job loaded -> OFF.
new_tree
start_old_job
out="$(bash "$KIT/apply.sh" status)"
assert_eq "$out" "OFF" "status reads OFF on a fresh tree with old job loaded"

# 2. Fresh tree without old job loaded -> UNKNOWN <reason>.
new_tree
out="$(bash "$KIT/apply.sh" status)"
case "$out" in
  "UNKNOWN "?*) ;;
  *) echo "FAIL: expected 'UNKNOWN <reason>' without old job, got: $out" >&2; exit 1 ;;
esac

# 3. Old job booted out -> UNKNOWN <reason>.
new_tree
start_old_job
"$LAUNCHCTL" bootout "gui/$(id -u)/$OLD_LABEL"
out="$(bash "$KIT/apply.sh" status)"
case "$out" in
  "UNKNOWN "?*) ;;
  *) echo "FAIL: expected 'UNKNOWN <reason>' after bootout, got: $out" >&2; exit 1 ;;
esac

step_ok "status reads OFF on a fresh tree"
