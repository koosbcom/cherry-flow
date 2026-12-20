# Sourced by apply.sh. Validates all pre-apply conditions without writing anything.
check_reasons=()

check_fail() {
  check_reasons+=("$1")
}

check_resolve_dir() {
  [ -d "$1" ] || return 1
  ( cd -P "$1" 2>/dev/null && pwd -P )
}

# 1. GUI launchd domain must exist (R2.f).
if ! "$LAUNCHCTL" print "$DOMAIN" >/dev/null 2>&1; then
  check_fail "no GUI session ($DOMAIN unavailable; run from Terminal on the Mac)"
fi

# 2. OLDD, CF_SUPPORT, and NEWD layout checks (R1.c).
oldd_is_symlink_to_newd=0
if [ -L "$OLDD" ] && [ -d "$NEWD" ] && [ ! -L "$NEWD" ]; then
  oldd_resolved="$(check_resolve_dir "$OLDD" || true)"
  newd_resolved="$(check_resolve_dir "$NEWD" || true)"
  if [ -n "$oldd_resolved" ] && [ "$oldd_resolved" = "$newd_resolved" ]; then
    oldd_is_symlink_to_newd=1
  fi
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

# CF_SUPPORT (or its nearest existing ancestor if absent) must resolve to a directory able to hold NEWD.
cf_dir=""
if [ -e "$CF_SUPPORT" ] || [ -L "$CF_SUPPORT" ]; then
  if [ -d "$CF_SUPPORT" ]; then
    cf_dir="$(check_resolve_dir "$CF_SUPPORT" || true)"
  else
    check_fail "CF_SUPPORT is not a directory and cannot contain NEWD: $CF_SUPPORT"
  fi
else
  cf_probe="$(dirname "$CF_SUPPORT")"
  while [ ! -e "$cf_probe" ] && [ ! -L "$cf_probe" ] && [ "$cf_probe" != "/" ]; do
    cf_probe="$(dirname "$cf_probe")"
  done
  if [ -d "$cf_probe" ]; then
    cf_dir="$(check_resolve_dir "$cf_probe" || true)"
  else
    check_fail "CF_SUPPORT parent is not a directory and cannot contain NEWD: $cf_probe"
  fi
fi

# 3. Resolved OLDD and resolved CF_SUPPORT must be on the same volume so mv is atomic (R1.b).
if [ -d "$OLDD" ] && [ ! -L "$OLDD" ] && [ -n "$cf_dir" ]; then
  old_dir="$(check_resolve_dir "$OLDD" || true)"
  old_dev="$("$STAT" -L -f %d "$old_dir" 2>/dev/null || true)"
  cf_dev="$("$STAT" -L -f %d "$cf_dir" 2>/dev/null || true)"
  if [ -z "$old_dev" ] || [ -z "$cf_dev" ] || [ "$old_dev" != "$cf_dev" ]; then
    check_fail "OLDD and CF_SUPPORT are on different volumes ($OLDD dev=${old_dev:-?}, $CF_SUPPORT dev=${cf_dev:-?})"
  fi
fi

# 4. Slots must be all free and queue empty, checked without creating any directories (R4.e).
if [ -f "$OPENBOT_SCRIPTS/slot-run.sh" ]; then
  slot_base="$HOME/.openbot-slots"
  if grep -qE '^BASE="\$\{?HOME\}?/Library/Application Support/Cherry Flow/slots"' "$OPENBOT_SCRIPTS/slot-run.sh" 2>/dev/null; then
    slot_base="$HOME/Library/Application Support/Cherry Flow/slots"
  fi

  if [ ! -e "$slot_base" ] && [ ! -L "$slot_base" ]; then
    : # Legacy slot dir does not exist yet -> no slots taken or queued; do not create it.
  elif [ ! -d "$slot_base" ]; then
    check_fail "slot directory is not a directory: $slot_base"
  elif [ -d "$slot_base/queue" ]; then
    # Both $slot_base and $slot_base/queue already exist, so slot-run.sh --status creates nothing.
    slot_rc=0
    slot_out="$(bash "$OPENBOT_SCRIPTS/slot-run.sh" --status 2>&1)" || slot_rc=$?
    if [ "$slot_rc" -ne 0 ]; then
      check_fail "slot-run.sh --status failed (exit $slot_rc)"
    else
      slot_busy=""
      slot_saw_slot=0
      slot_saw_waiting=0
      while IFS= read -r sline; do
        if [[ "$sline" =~ ^slot\ [1-9][0-9]*:\ free$ ]]; then
          slot_saw_slot=1
        elif [[ "$sline" =~ ^slot\ [1-9][0-9]*: ]]; then
          slot_saw_slot=1
          slot_busy="${slot_busy:+${slot_busy}; }${sline}"
        elif [[ "$sline" =~ ^waiting:\ 0$ ]]; then
          slot_saw_waiting=1
        elif [[ "$sline" =~ ^waiting:\ [1-9][0-9]*$ ]]; then
          slot_saw_waiting=1
          slot_busy="${slot_busy:+${slot_busy}; }${sline}"
        elif [[ "$sline" == waiting:* ]]; then
          slot_busy="${slot_busy:+${slot_busy}; }${sline}"
        fi
      done <<< "$slot_out"
      if [ "$slot_saw_slot" -eq 0 ] || [ "$slot_saw_waiting" -eq 0 ]; then
        check_fail "unexpected slot-run.sh --status output"
      elif [ -n "$slot_busy" ]; then
        check_fail "slots busy (wait until slot-run.sh --status shows all free): $slot_busy"
      fi
    fi
  else
    # $slot_base exists without queue/: inspect read-only without calling slot-run.sh (which runs mkdir -p).
    if [ -e "$slot_base/queue" ] || [ -L "$slot_base/queue" ]; then
      check_fail "slot queue path is not a directory: $slot_base/queue"
    fi
    slot_busy=""
    for sdir in "$slot_base"/slot-*; do
      [ -e "$sdir" ] || [ -L "$sdir" ] || continue
      sname="$(basename "$sdir")"
      sinfo=""
      [ -f "$sdir/info" ] && sinfo="$(cat "$sdir/info" 2>/dev/null || true)"
      slot_busy="${slot_busy:+${slot_busy}; }${sname}${sinfo:+: $sinfo}"
    done
    if [ -n "$slot_busy" ]; then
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
