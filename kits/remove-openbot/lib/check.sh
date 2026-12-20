# Sourced by apply.sh. Validates all pre-apply conditions without writing anything.
check_reasons=()

check_fail() {
  check_reasons+=("$1")
}

# 1. GUI launchd domain must exist (R2.f).
if ! "$LAUNCHCTL" print "$DOMAIN" >/dev/null 2>&1; then
  check_fail "no GUI session ($DOMAIN unavailable; run from Terminal on the Mac)"
fi

# 2. OLDD and NEWD layout checks (R1.c).
oldd_is_symlink_to_newd=0
if [ -L "$OLDD" ] && [ "$(readlink "$OLDD")" = "$NEWD" ]; then
  oldd_is_symlink_to_newd=1
fi

if [ ! -e "$OLDD" ] && [ ! -L "$OLDD" ]; then
  check_fail "dispatcher folder not found: $OLDD"
elif [ "$oldd_is_symlink_to_newd" -eq 1 ]; then
  check_fail "already applied: $OLDD is already a symlink to $NEWD"
elif [ -L "$OLDD" ]; then
  check_fail "OLDD is a symlink to an unexpected target: $(readlink "$OLDD")"
elif [ ! -d "$OLDD" ]; then
  check_fail "OLDD is not a directory: $OLDD"
fi

if [ -e "$NEWD" ] || [ -L "$NEWD" ]; then
  if [ "$oldd_is_symlink_to_newd" -ne 1 ]; then
    check_fail "NEWD already exists and is not this kit's result: $NEWD"
  fi
fi

# 3. OLDD and CF_SUPPORT must be on the same volume so mv is atomic (R1.b).
if [ -e "$OLDD" ]; then
  old_dev="$("$STAT" -f %d "$OLDD" 2>/dev/null || true)"
  if ! cf_dev="$("$STAT" -f %d "$CF_SUPPORT" 2>/dev/null)"; then
    cf_probe="$CF_SUPPORT"
    while [ ! -e "$cf_probe" ] && [ "$cf_probe" != "/" ]; do
      cf_probe="$(dirname "$cf_probe")"
    done
    cf_dev="$("$STAT" -f %d "$cf_probe" 2>/dev/null || true)"
  fi
  if [ -z "$old_dev" ] || [ -z "$cf_dev" ] || [ "$old_dev" != "$cf_dev" ]; then
    check_fail "OLDD and CF_SUPPORT are on different volumes ($OLDD dev=${old_dev:-?}, $CF_SUPPORT dev=${cf_dev:-?})"
  fi
fi

# 4. slot-run.sh --status must show every slot free and 0 waiting (R4.e).
if [ -f "$OPENBOT_SCRIPTS/slot-run.sh" ]; then
  slot_rc=0
  slot_out="$(bash "$OPENBOT_SCRIPTS/slot-run.sh" --status 2>&1)" || slot_rc=$?
  if [ "$slot_rc" -ne 0 ]; then
    check_fail "slot-run.sh --status failed (exit $slot_rc)"
  else
    slot_busy=""
    slot_saw_slot=0
    slot_saw_waiting=0
    while IFS= read -r sline; do
      case "$sline" in
        "slot "*": free")
          slot_saw_slot=1
          ;;
        "slot "*)
          slot_saw_slot=1
          slot_busy="${slot_busy:+${slot_busy}; }${sline}"
          ;;
        "waiting: 0")
          slot_saw_waiting=1
          ;;
        "waiting: "*)
          slot_saw_waiting=1
          slot_busy="${slot_busy:+${slot_busy}; }${sline}"
          ;;
      esac
    done <<< "$slot_out"
    if [ "$slot_saw_slot" -eq 0 ] || [ "$slot_saw_waiting" -eq 0 ]; then
      check_fail "unexpected slot-run.sh --status output"
    elif [ -n "$slot_busy" ]; then
      check_fail "slots busy (wait until slot-run.sh --status shows all free): $slot_busy"
    fi
  fi
fi

# 5. All three patchers must find every anchor once without writing anything.
run_patcher_check() {
  local rc=0 out line
  out="$("$@" 2>&1)" || rc=$?
  if [ "$rc" -ne 0 ]; then
    while IFS= read -r line; do
      [ -n "$line" ] && check_fail "$line"
    done <<< "$out"
    if [ -z "$out" ]; then
      check_fail "$* failed (exit $rc)"
    fi
  fi
}

if [ -d "$OLDD" ] && [ "$oldd_is_symlink_to_newd" -eq 0 ]; then
  run_patcher_check node "$KIT/patch-dispatcher.mjs" check "$OLDD"
  run_patcher_check node "$KIT/patch-install.mjs" check "$OLDD" --label "$NEW_LABEL" --old-label "$OLD_LABEL"
fi
if [ -d "$OPENBOT_SCRIPTS" ]; then
  run_patcher_check node "$KIT/patch-helpers.mjs" check "$OPENBOT_SCRIPTS" "$NEWD/bin"
else
  check_fail "OPENBOT_SCRIPTS folder not found: $OPENBOT_SCRIPTS"
fi

if [ "${#check_reasons[@]}" -gt 0 ]; then
  for r in "${check_reasons[@]}"; do
    printf '%s\n' "$r" >&2
  done
  exit 1
fi

echo "Ready to apply"
