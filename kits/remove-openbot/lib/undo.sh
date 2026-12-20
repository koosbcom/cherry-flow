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

  if rollback "$backup"; then
    echo "OFF"
    exit 0
  fi
  exit 2
}

undo_main
