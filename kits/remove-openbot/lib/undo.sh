# Sourced by apply.sh. undo [--force]: puts the dispatcher back in ~/OpenBot under the old job.
# Exit codes: 0 back to OFF, 1 refused (nothing changed), 2 rollback failed (see stderr).

# Reuses rollback and the lock from lib/apply.sh; with verb=undo it does not run apply_main.
# shellcheck source=apply.sh
source "$KIT/lib/apply.sh"

undo_force=0
for undo_arg in "$@"; do
  case "$undo_arg" in
    --force) undo_force=1 ;;
    *) echo "usage: apply.sh undo [--force]" >&2; exit 2 ;;
  esac
done

undo_refuse() {
  echo "undo refused: $1" >&2
  exit 1
}

# The entries apply_record_written_hashes writes for an apply that reached ON, one per line.
undo_expected_hash_entries() {
  local f tf
  for f in lib/engine.mjs prompts/builder.md prompts/verifier.md prompts/verifierRecheck.md \
    config.json test/stages.test.mjs install.sh README.md dispatcher.mjs "${NEW_LABEL}.plist" \
    bin/slot-run.sh bin/graphify-card.sh bin/slots.conf; do
    printf '%s\n' "$f"
  done
  for tf in "$KIT"/dispatcher-test/*.test.mjs; do
    [ -f "$tf" ] && printf 'test/%s\n' "$(basename "$tf")"
  done
  printf '%s\n' "$LAUNCH_AGENTS/$NEW_LABEL.plist"
}

# Refuses unless the hash list is well formed and names every file the kit writes (F1).
undo_check_hash_list() {
  node -e '
    const fs = require("fs");
    const [list, ...expected] = process.argv.slice(1);
    const seen = new Set();
    const bad = [];
    for (const line of fs.readFileSync(list, "utf8").split("\n")) {
      if (line === "") continue;
      const m = line.match(/^([0-9a-f]{64})  (.+)$/);
      if (!m) { bad.push(`malformed line: ${line}`); continue; }
      seen.add(m[2]);
    }
    for (const e of expected) if (!seen.has(e)) bad.push(`no hash for ${e}`);
    if (bad.length) { process.stderr.write(bad.join("\n") + "\n"); process.exit(1); }
  ' "$1" "${@:2}"
}

# Refuses unless every file rollback restores or reads is in the backup as a regular file or a
# symlink, the two types rollback can put back (F2). A folder in its place would be skipped.
undo_check_backup_files() {
  local backup="$1" rel missing=0
  local rels=()
  for rel in "${APPLY_PATCHED_DISPATCHER_FILES[@]}"; do rels+=("dispatcher/$rel"); done
  for rel in "${APPLY_HELPER_FILES[@]}"; do rels+=("scripts/$rel"); done
  rels+=("launch-agents/$OLD_LABEL.plist")
  for rel in "${rels[@]}"; do
    if [ -L "$backup/$rel" ]; then
      continue
    elif [ ! -e "$backup/$rel" ]; then
      echo "backup misses $rel" >&2; missing=1
    elif [ ! -f "$backup/$rel" ]; then
      echo "backup has $rel, but not as a file or symlink" >&2; missing=1
    fi
  done
  # rollback reads these two lists itself, so a symlink or an unreadable file is refused.
  for rel in added-files.txt preexisting-files.json; do
    if ! { [ -f "$backup/$rel" ] && [ ! -L "$backup/$rel" ] && [ -r "$backup/$rel" ]; }; then
      echo "backup has unreadable $rel" >&2; missing=1
    fi
  done
  return "$missing"
}

# Lists each kit-written file whose hash no longer matches the backup, one per line.
undo_changed_files() {
  node -e '
    const fs = require("fs");
    const path = require("path");
    const crypto = require("crypto");
    const [list, newd] = process.argv.slice(1);
    for (const line of fs.readFileSync(list, "utf8").split("\n")) {
      const m = line.match(/^([0-9a-f]{64})  (.+)$/);
      if (!m) continue;
      const full = path.resolve(newd, m[2]);
      let now = "missing";
      try { now = crypto.createHash("sha256").update(fs.readFileSync(full)).digest("hex"); } catch {}
      if (now !== m[1]) process.stdout.write(`${full}\n`);
    }
  ' "$1" "$NEWD"
}

# Stops the new job, then takes its plist out of LaunchAgents, then disables it (F3).
# rollback finds it already gone and does not need to touch it again.
undo_stop_new_job() {
  local wait_s rc=0
  wait_s="$(apply_wait_seconds)"
  apply_launchctl_stop_wait "rollback-new" "$NEW_LABEL" "$NEWD/dispatcher.lock" "$wait_s" "1" || rc=$?
  if [ "$rc" -ne 0 ] && [ "$rc" -ne 10 ]; then
    echo "undo error: $NEW_LABEL did not stop; nothing else was changed; backup at $1" >&2
    return 2
  fi
  if ! rm -f "$LAUNCH_AGENTS/$NEW_LABEL.plist"; then
    echo "undo error: could not remove $LAUNCH_AGENTS/$NEW_LABEL.plist; backup at $1" >&2
    return 2
  fi
  if ! "$real_lc" disable "$DOMAIN/$NEW_LABEL" >/dev/null 2>&1; then
    echo "undo error: launchctl disable $NEW_LABEL failed; backup at $1" >&2
    return 2
  fi
}

undo_main() {
  local status_out state until backup changed today

  # Serialize with apply and with another undo before reading any state.
  APPLY_LOCK_DIR=""
  APPLY_WORK_DIR=""
  apply_acquire_lock || exit 1
  trap 'apply_cleanup' EXIT

  status_out="$(bash "$KIT/apply.sh" status)" || undo_refuse "status failed"
  state="$(printf '%s\n' "$status_out" | head -n 1)"
  [ "$state" = "ON" ] || undo_refuse "status is $state, not ON"

  backup=""
  if [ -d "$CF_SUPPORT/backups" ]; then
    backup="$(find "$CF_SUPPORT/backups" -maxdepth 1 -mindepth 1 -type d -name 'remove-openbot-*' | sort | tail -n 1 || true)"
  fi
  [ -n "$backup" ] || undo_refuse "no backup in $CF_SUPPORT/backups"
  [ -f "$backup/.backup-complete" ] || undo_refuse "backup $backup is incomplete"
  [ -f "$backup/written-hashes.sha256" ] || undo_refuse "backup $backup has no written-hashes.sha256"
  local expected=()
  while IFS= read -r e; do expected+=("$e"); done < <(undo_expected_hash_entries)
  undo_check_hash_list "$backup/written-hashes.sha256" "${expected[@]}" \
    || undo_refuse "backup $backup has an incomplete written-hashes.sha256"
  undo_check_backup_files "$backup" || undo_refuse "backup $backup is missing files needed to restore"

  changed="$(undo_changed_files "$backup/written-hashes.sha256")" || undo_refuse "could not hash the files the kit wrote"
  if [ -n "$changed" ]; then
    if [ "$undo_force" -eq 1 ]; then
      while IFS= read -r f; do echo "changed since apply (overwritten by --force): $f" >&2; done <<< "$changed"
    else
      while IFS= read -r f; do echo "changed since apply: $f" >&2; done <<< "$changed"
      undo_refuse "files changed since apply; rerun with --force to undo anyway"
    fi
  fi

  # Past the 7-day window undo still runs, with a warning.
  until="$(printf '%s\n' "$status_out" | sed -n 's/^undo available until \([0-9-]*\)$/\1/p' | head -n 1)"
  today="$(date +%Y-%m-%d)"
  if [ -n "$until" ] && [[ "$today" > "$until" ]]; then
    echo "warning: undo window ended $until; undoing anyway" >&2
  fi

  # rollback disables the new label again; that call is already done, so the wrapper answers
  # it with success and passes every other launchctl call through (F5). It is ready before
  # anything changes, so a failure here leaves the dispatcher ON (F6).
  local real_lc
  real_lc="$(command -v "$LAUNCHCTL")" || undo_refuse "could not prepare the launchctl wrapper"
  APPLY_WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/remove-openbot-undo.XXXXXX" 2>/dev/null)" \
    || undo_refuse "could not prepare the launchctl wrapper"
  cat > "$APPLY_WORK_DIR/launchctl" <<'WRAP' || undo_refuse "could not prepare the launchctl wrapper"
#!/usr/bin/env bash
if [ "${1:-}" = "disable" ] && [ "${2:-}" = "$UNDO_DISABLED_TARGET" ]; then
  exit 0
fi
exec "$UNDO_REAL_LAUNCHCTL" "$@"
WRAP
  chmod 755 "$APPLY_WORK_DIR/launchctl" || undo_refuse "could not prepare the launchctl wrapper"
  export UNDO_REAL_LAUNCHCTL="$real_lc" || undo_refuse "could not prepare the launchctl wrapper"
  export UNDO_DISABLED_TARGET="$DOMAIN/$NEW_LABEL" || undo_refuse "could not prepare the launchctl wrapper"

  undo_stop_new_job "$backup" || exit 2
  LAUNCHCTL="$APPLY_WORK_DIR/launchctl"

  if rollback "$backup"; then
    echo "OFF"
    exit 0
  fi
  exit 2
}

undo_main
