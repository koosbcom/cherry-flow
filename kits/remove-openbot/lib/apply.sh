# Sourced by apply.sh (and reusable by undo.sh via rollback).
# Moves the dispatcher from OLDD to NEWD, installs symlinks, swaps the launchd job without
# ever running two dispatchers, and rolls back automatically on any failure after bootout.

APPLY_PATCHED_DISPATCHER_FILES=(
  "lib/engine.mjs"
  "prompts/builder.md"
  "prompts/verifier.md"
  "prompts/verifierRecheck.md"
  "config.json"
  "test/stages.test.mjs"
  "install.sh"
  "README.md"
  "dispatcher.mjs"
  "${OLD_LABEL}.plist"
)

APPLY_HELPER_FILES=(
  "slot-run.sh"
  "slots.conf"
  "graphify-card.sh"
)

apply_wait_seconds() {
  local w="${APPLY_WAIT:-90}"
  if ! [[ "$w" =~ ^[1-9][0-9]*$ ]] || [ "$w" -gt 90 ]; then
    w=90
  fi
  printf '%s' "$w"
}

apply_deadline_ms() {
  node -e 'process.stdout.write(String(Date.now() + Number(process.argv[1]) * 1000))' "$1"
}

apply_past_deadline() {
  node -e 'process.exit(Date.now() >= Number(process.argv[1]) ? 0 : 1)' "$1"
}

apply_atomic_symlink() {
  local target="$1" link_path="$2"
  local dir base tmp
  dir="$(dirname "$link_path")"
  base="$(basename "$link_path")"
  tmp="$dir/.${base}.remove-openbot-tmp.$$"
  rm -f "$tmp" || return 1
  ln -s "$target" "$tmp" || return 1
  if ! node -e 'require("fs").renameSync(process.argv[1], process.argv[2])' "$tmp" "$link_path"; then
    rm -f "$tmp" 2>/dev/null || true
    return 1
  fi
}

apply_atomic_copy_preserve() {
  local src="$1" dst="$2"
  local dir base tmp
  dir="$(dirname "$dst")"
  base="$(basename "$dst")"
  mkdir -p "$dir" || return 1
  tmp="$dir/.${base}.remove-openbot-tmp.$$"
  rm -f "$tmp" || return 1
  cp -p "$src" "$tmp" || { rm -f "$tmp" 2>/dev/null || true; return 1; }
  if ! node -e 'require("fs").renameSync(process.argv[1], process.argv[2])' "$tmp" "$dst"; then
    rm -f "$tmp" 2>/dev/null || true
    return 1
  fi
}

apply_read_lock_pid() {
  local lock_file="$1" pid=""
  if [ -n "$lock_file" ] && [ -f "$lock_file" ]; then
    pid="$(tr -d '[:space:]' < "$lock_file" 2>/dev/null || true)"
  fi
  if [[ "$pid" =~ ^[1-9][0-9]*$ ]]; then
    printf '%s' "$pid"
  fi
}

apply_wait_job_stopped() {
  local label="$1" lock_file="$2" initial_pid="$3" wait_s="$4"
  local deadline_ms prc=0 cur_pid="" pid_alive=0
  deadline_ms="$(apply_deadline_ms "$wait_s")" || return 1
  while :; do
    prc=0
    "$LAUNCHCTL" print "$DOMAIN/$label" >/dev/null 2>&1 || prc=$?
    pid_alive=0
    if [ -n "$initial_pid" ] && kill -0 "$initial_pid" 2>/dev/null; then
      pid_alive=1
    fi
    cur_pid="$(apply_read_lock_pid "$lock_file")"
    if [ -n "$cur_pid" ] && kill -0 "$cur_pid" 2>/dev/null; then
      pid_alive=1
    fi
    if [ "$prc" -eq 113 ] && [ "$pid_alive" -eq 0 ]; then
      return 0
    fi
    if apply_past_deadline "$deadline_ms"; then
      if [ "$prc" -ne 113 ]; then
        echo "apply failed: $label still loaded after ${wait_s}s (launchctl print exit $prc)" >&2
      else
        echo "apply failed: dispatcher PID ${cur_pid:-$initial_pid} from $lock_file still alive after ${wait_s}s" >&2
      fi
      return 1
    fi
    sleep 1
  done
}

apply_stop_and_wait_job() {
  local label="$1" lock_file="$2" wait_s="$3"
  local initial_pid brc=0 prc=0
  initial_pid="$(apply_read_lock_pid "$lock_file")"
  "$LAUNCHCTL" bootout "$DOMAIN/$label" >/dev/null 2>&1 || brc=$?
  if [ "$brc" -ne 0 ]; then
    "$LAUNCHCTL" print "$DOMAIN/$label" >/dev/null 2>&1 || prc=$?
    if [ "$prc" -ne 113 ]; then
      echo "apply failed: bootout $label failed (exit $brc) and service is still loaded (print exit $prc)" >&2
      return 1
    fi
  fi
  apply_wait_job_stopped "$label" "$lock_file" "$initial_pid" "$wait_s"
}

apply_wait_job_running() {
  local label="$1" state_file="$2" threshold_ns="$3" wait_s="$4"
  local deadline_ms out="" running=0 state_ok=0
  deadline_ms="$(apply_deadline_ms "$wait_s")" || return 1
  while :; do
    running=0
    out="$("$LAUNCHCTL" print "$DOMAIN/$label" 2>/dev/null || true)"
    if printf '%s\n' "$out" | grep -q 'state = running'; then
      running=1
    fi
    state_ok=0
    if [ -z "$state_file" ]; then
      state_ok=1
    elif [ -f "$state_file" ]; then
      if node -e '
        const fs = require("fs");
        const st = fs.statSync(process.argv[1], { bigint: true });
        process.exit(st.mtimeNs > BigInt(process.argv[2]) ? 0 : 1);
      ' "$state_file" "$threshold_ns" 2>/dev/null; then
        state_ok=1
      fi
    fi
    if [ "$running" -eq 1 ] && [ "$state_ok" -eq 1 ]; then
      return 0
    fi
    if apply_past_deadline "$deadline_ms"; then
      if [ "$running" -eq 0 ]; then
        echo "apply failed: $label did not reach state = running within ${wait_s}s" >&2
      else
        echo "apply failed: $state_file mtime did not advance after bootstrap within ${wait_s}s" >&2
      fi
      return 1
    fi
    sleep 1
  done
}

apply_copy_and_verify() {
  local src="$1" dst="$2"
  mkdir -p "$(dirname "$dst")" || return 1
  if ! cp -p "$src" "$dst"; then
    rm -f "$dst" 2>/dev/null || true
    return 1
  fi
  if ! cmp -s "$src" "$dst"; then
    rm -f "$dst" 2>/dev/null || true
    echo "backup verification failed: $dst does not match $src" >&2
    return 1
  fi
}

apply_create_backup() {
  local stamp backup_dir n=1 rel h tf base
  mkdir -p "$CF_SUPPORT/backups" || return 1
  stamp="$(date +%Y%m%d-%H%M%S)"
  backup_dir="$CF_SUPPORT/backups/remove-openbot-$stamp"
  while [ -e "$backup_dir" ]; do
    backup_dir="$CF_SUPPORT/backups/remove-openbot-$stamp-$n"
    n=$((n + 1))
  done
  mkdir -p "$backup_dir/dispatcher" "$backup_dir/scripts" "$backup_dir/launch-agents" || return 1

  # Record the backup path immediately so rollback knows where it is even if backup fails partway.
  APPLY_BACKUP_DIR="$backup_dir"

  for rel in "${APPLY_PATCHED_DISPATCHER_FILES[@]}"; do
    apply_copy_and_verify "$OLDD/$rel" "$backup_dir/dispatcher/$rel" || return 1
  done

  for h in "${APPLY_HELPER_FILES[@]}"; do
    apply_copy_and_verify "$OPENBOT_SCRIPTS/$h" "$backup_dir/scripts/$h" || return 1
  done

  if [ -f "$LAUNCH_AGENTS/$OLD_LABEL.plist" ]; then
    apply_copy_and_verify "$LAUNCH_AGENTS/$OLD_LABEL.plist" "$backup_dir/launch-agents/$OLD_LABEL.plist" || return 1
  fi

  ls -lR "$OLDD" > "$backup_dir/ls-lR.txt" || return 1
  [ -s "$backup_dir/ls-lR.txt" ] || {
    echo "backup verification failed: empty ls-lR.txt" >&2
    return 1
  }

  if [ -d "$OLDD/bin" ]; then
    : > "$backup_dir/meta-bin-existed" || return 1
  fi

  # Track files created by the kit so rollback/undo removes only what this kit added.
  {
    printf '%s\n' "${NEW_LABEL}.plist"
    printf '%s\n' "bin/slot-run.sh"
    printf '%s\n' "bin/graphify-card.sh"
    printf '%s\n' "bin/slots.conf"
  } > "$backup_dir/added-files.txt" || return 1

  for tf in "$KIT"/dispatcher-test/*.test.mjs; do
    [ -f "$tf" ] || continue
    base="$(basename "$tf")"
    if [ -f "$OLDD/test/$base" ]; then
      apply_copy_and_verify "$OLDD/test/$base" "$backup_dir/dispatcher/test/$base" || return 1
    else
      printf '%s\n' "test/$base" >> "$backup_dir/added-files.txt" || return 1
    fi
  done

  # Mark the backup verified and complete; rollback only restores files from a complete backup.
  : > "$backup_dir/.backup-complete" || return 1
}

apply_record_written_hashes() {
  local backup_dir="$1"
  local files=(
    "lib/engine.mjs"
    "prompts/builder.md"
    "prompts/verifier.md"
    "prompts/verifierRecheck.md"
    "config.json"
    "test/stages.test.mjs"
    "install.sh"
    "README.md"
    "dispatcher.mjs"
    "${NEW_LABEL}.plist"
    "bin/slot-run.sh"
    "bin/graphify-card.sh"
    "bin/slots.conf"
  )
  local tf
  for tf in "$KIT"/dispatcher-test/*.test.mjs; do
    [ -f "$tf" ] || continue
    files+=("test/$(basename "$tf")")
  done

  node -e '
    const fs = require("fs");
    const path = require("path");
    const crypto = require("crypto");
    const [outFile, newd, ...rels] = process.argv.slice(1);
    const sorted = [...new Set(rels)].sort();
    const lines = sorted.map((rel) => {
      const full = path.join(newd, rel);
      const hash = crypto.createHash("sha256").update(fs.readFileSync(full)).digest("hex");
      return `${hash}  ${rel}`;
    });
    const tmp = `${outFile}.tmp-${process.pid}`;
    fs.writeFileSync(tmp, lines.join("\n") + "\n");
    fs.renameSync(tmp, outFile);
  ' "$backup_dir/written-hashes.sha256" "$NEWD" "${files[@]}"
}

apply_rollback_fail() {
  local backup_dir="$1" detail="${2:-}"
  if [ -n "$detail" ]; then
    echo "$detail" >&2
  fi
  echo "rollback failed: old job ${OLD_LABEL} is not running; nothing else was changed; backup at ${backup_dir:-none}" >&2
  return 2
}

# Restores the pre-apply layout and old launchd job from <backup_dir> in a single attempt.
# Keeps <backup_dir> and $CF_SUPPORT/slots intact. Reusable by lib/undo.sh.
# Returns 0 when the old job is running again, or 2 without retrying on any error.
rollback() {
  local backup_dir="${1:-}"
  local wait_s nprc=0 lock_file="" rel h

  wait_s="$(apply_wait_seconds)"

  # 1. Stop the new job if loaded so two dispatchers never run at once.
  "$LAUNCHCTL" print "$DOMAIN/$NEW_LABEL" >/dev/null 2>&1 || nprc=$?
  if [ "$nprc" -ne 113 ]; then
    if [ -d "$NEWD" ] && [ ! -L "$NEWD" ]; then
      lock_file="$NEWD/dispatcher.lock"
    elif [ -d "$OLDD" ]; then
      lock_file="$OLDD/dispatcher.lock"
    fi
    if ! apply_stop_and_wait_job "$NEW_LABEL" "$lock_file" "$wait_s"; then
      apply_rollback_fail "$backup_dir"
      return 2
    fi
  fi

  if [ "$nprc" -ne 113 ] || [ -f "$LAUNCH_AGENTS/$NEW_LABEL.plist" ] || [ "${APPLY_NEW_JOB_TOUCHED:-0}" = "1" ]; then
    if ! "$LAUNCHCTL" disable "$DOMAIN/$NEW_LABEL" >/dev/null 2>&1; then
      apply_rollback_fail "$backup_dir" "rollback error: launchctl disable $NEW_LABEL failed"
      return 2
    fi
  fi
  if [ -e "$LAUNCH_AGENTS/$NEW_LABEL.plist" ] || [ -L "$LAUNCH_AGENTS/$NEW_LABEL.plist" ]; then
    if ! rm -f "$LAUNCH_AGENTS/$NEW_LABEL.plist"; then
      apply_rollback_fail "$backup_dir" "rollback error: could not remove $LAUNCH_AGENTS/$NEW_LABEL.plist"
      return 2
    fi
  fi

  # 2. Move NEWD back to OLDD and remove the OLDD symlink.
  if [ -d "$NEWD" ] && [ ! -L "$NEWD" ]; then
    if [ -L "$OLDD" ]; then
      if ! rm "$OLDD"; then
        apply_rollback_fail "$backup_dir" "rollback error: could not remove symlink $OLDD"
        return 2
      fi
    fi
    if [ -e "$OLDD" ] || [ -L "$OLDD" ]; then
      apply_rollback_fail "$backup_dir" "rollback error: $OLDD already exists while moving $NEWD back"
      return 2
    fi
    if ! mv "$NEWD" "$OLDD"; then
      apply_rollback_fail "$backup_dir" "rollback error: could not move $NEWD back to $OLDD"
      return 2
    fi
  elif [ ! -d "$OLDD" ] || [ -L "$OLDD" ]; then
    apply_rollback_fail "$backup_dir" "rollback error: dispatcher directory missing at both $NEWD and $OLDD"
    return 2
  fi

  # Steps 3-6 restore files only when the backup finished verification; if apply failed
  # before the backup completed, nothing on disk was modified yet.
  if [ -n "$backup_dir" ] && [ -f "$backup_dir/.backup-complete" ]; then
    # 3. Remove files added by the kit under OLDD (keeping live data like events.jsonl/state.json).
    if [ -f "$backup_dir/added-files.txt" ]; then
      while IFS= read -r rel; do
        [ -n "$rel" ] || continue
        if ! rm -f "$OLDD/$rel"; then
          apply_rollback_fail "$backup_dir" "rollback error: could not remove $OLDD/$rel"
          return 2
        fi
      done < "$backup_dir/added-files.txt"
    fi
    if [ -e "$OLDD/$NEW_LABEL.plist" ]; then
      if ! rm -f "$OLDD/$NEW_LABEL.plist"; then
        apply_rollback_fail "$backup_dir" "rollback error: could not remove $OLDD/$NEW_LABEL.plist"
        return 2
      fi
    fi
    if [ -d "$OLDD/bin" ] && [ ! -f "$backup_dir/meta-bin-existed" ]; then
      rmdir "$OLDD/bin" 2>/dev/null || true
    fi

    # 4. Restore backed-up dispatcher files into OLDD.
    if [ -d "$backup_dir/dispatcher" ]; then
      local rel_list=""
      if ! rel_list="$(node -e '
        const fs = require("fs");
        const path = require("path");
        const root = process.argv[1];
        const out = [];
        function walk(dir, base) {
          for (const name of fs.readdirSync(dir).sort()) {
            const full = path.join(dir, name);
            const rel = base ? `${base}/${name}` : name;
            const st = fs.lstatSync(full);
            if (st.isDirectory()) walk(full, rel);
            else out.push(rel);
          }
        }
        walk(root, "");
        process.stdout.write(out.join("\n"));
      ' "$backup_dir/dispatcher")"; then
        apply_rollback_fail "$backup_dir" "rollback error: could not enumerate $backup_dir/dispatcher"
        return 2
      fi
      if [ -n "$rel_list" ]; then
        while IFS= read -r rel; do
          [ -n "$rel" ] || continue
          if ! apply_atomic_copy_preserve "$backup_dir/dispatcher/$rel" "$OLDD/$rel"; then
            apply_rollback_fail "$backup_dir" "rollback error: could not restore $OLDD/$rel"
            return 2
          fi
        done <<< "$rel_list"
      fi
    fi

    # 5. Restore original helpers into OPENBOT_SCRIPTS (atomically replacing symlinks).
    if [ -d "$backup_dir/scripts" ]; then
      for h in "${APPLY_HELPER_FILES[@]}"; do
        if [ -f "$backup_dir/scripts/$h" ]; then
          if ! apply_atomic_copy_preserve "$backup_dir/scripts/$h" "$OPENBOT_SCRIPTS/$h"; then
            apply_rollback_fail "$backup_dir" "rollback error: could not restore $OPENBOT_SCRIPTS/$h"
            return 2
          fi
        fi
      done
    fi

    # 6. Restore old plist into LaunchAgents.
    if [ -f "$backup_dir/launch-agents/$OLD_LABEL.plist" ]; then
      if ! apply_atomic_copy_preserve "$backup_dir/launch-agents/$OLD_LABEL.plist" "$LAUNCH_AGENTS/$OLD_LABEL.plist"; then
        apply_rollback_fail "$backup_dir" "rollback error: could not restore $LAUNCH_AGENTS/$OLD_LABEL.plist"
        return 2
      fi
    fi
  fi

  # 7. Re-enable and bootstrap the old job once, then wait for state = running.
  if [ ! -f "$LAUNCH_AGENTS/$OLD_LABEL.plist" ]; then
    apply_rollback_fail "$backup_dir" "rollback error: old plist missing at $LAUNCH_AGENTS/$OLD_LABEL.plist"
    return 2
  fi
  if ! "$LAUNCHCTL" enable "$DOMAIN/$OLD_LABEL" >/dev/null 2>&1; then
    apply_rollback_fail "$backup_dir" "rollback error: launchctl enable $OLD_LABEL failed"
    return 2
  fi
  if ! "$LAUNCHCTL" bootstrap "$DOMAIN" "$LAUNCH_AGENTS/$OLD_LABEL.plist" >/dev/null 2>&1; then
    apply_rollback_fail "$backup_dir" "rollback error: launchctl bootstrap $OLD_LABEL failed"
    return 2
  fi
  if ! apply_wait_job_running "$OLD_LABEL" "" "0" "$wait_s"; then
    apply_rollback_fail "$backup_dir"
    return 2
  fi
  return 0
}

apply_post_bootout_steps() {
  local wait_s="$1"
  local tf h threshold_ns install_path="$PATH"

  # 1. Disable old label so it cannot restart on login.
  "$LAUNCHCTL" disable "$DOMAIN/$OLD_LABEL" || return 1

  # 2. Backup files to be modified, three helpers, old plist, and ls -lR snapshot; verify each copy.
  apply_create_backup || return 1

  # 3. Move OLDD -> NEWD atomically (same volume checked in check.sh) and leave symlink OLDD -> NEWD.
  mkdir -p "$CF_SUPPORT" || return 1
  mv "$OLDD" "$NEWD" || return 1
  apply_atomic_symlink "$NEWD" "$OLDD" || return 1

  # 4. Run the three patchers.
  node "$KIT/patch-dispatcher.mjs" apply "$NEWD" || return 1
  node "$KIT/patch-install.mjs" apply "$NEWD" --label "$NEW_LABEL" --old-label "$OLD_LABEL" || return 1
  node "$KIT/patch-helpers.mjs" apply "$OPENBOT_SCRIPTS" "$NEWD/bin" || return 1

  # 5. Install dispatcher tests in NEWD/test/.
  mkdir -p "$NEWD/test" || return 1
  for tf in "$KIT"/dispatcher-test/*.test.mjs; do
    [ -f "$tf" ] || continue
    cp "$tf" "$NEWD/test/$(basename "$tf")" || return 1
  done

  # 6. Syntax-check patched and added .mjs files.
  node --check "$NEWD/lib/engine.mjs" || return 1
  node --check "$NEWD/dispatcher.mjs" || return 1
  node --check "$NEWD/test/stages.test.mjs" || return 1
  for tf in "$KIT"/dispatcher-test/*.test.mjs; do
    [ -f "$tf" ] || continue
    node --check "$NEWD/test/$(basename "$tf")" || return 1
  done

  # 7. Record SHA-256 of every kit-written file in the backup.
  apply_record_written_hashes "$APPLY_BACKUP_DIR" || return 1

  # 8. Replace the three helpers in OPENBOT_SCRIPTS atomically with symlinks to NEWD/bin.
  for h in "${APPLY_HELPER_FILES[@]}"; do
    apply_atomic_symlink "$NEWD/bin/$h" "$OPENBOT_SCRIPTS/$h" || return 1
  done

  # 9. Prepare CF_SUPPORT/slots and copy cap-kills.log if present.
  mkdir -p "$CF_SUPPORT/slots" || return 1
  if [ -f "$HOME/.openbot-slots/cap-kills.log" ]; then
    cp -p "$HOME/.openbot-slots/cap-kills.log" "$CF_SUPPORT/slots/cap-kills.log" || return 1
  fi

  # 10. Remove old plist from LaunchAgents (preserved in backup).
  rm -f "$LAUNCH_AGENTS/$OLD_LABEL.plist" || return 1

  # 11. Capture pre-bootstrap filesystem timestamp threshold for NEWD/state.json.
  threshold_ns="$(node -e '
    const fs = require("fs");
    const [marker, stateFile] = process.argv.slice(1);
    fs.writeFileSync(marker, "");
    const markNs = fs.statSync(marker, { bigint: true }).mtimeNs;
    fs.unlinkSync(marker);
    let stateNs = 0n;
    if (fs.existsSync(stateFile)) {
      stateNs = fs.statSync(stateFile, { bigint: true }).mtimeNs;
    }
    process.stdout.write(String(markNs > stateNs ? markNs : stateNs));
  ' "$APPLY_BACKUP_DIR/.boot-marker.$$" "$NEWD/state.json")" || return 1

  # 12. Run install.sh live to render the new plist, enable, and bootstrap the new label.
  APPLY_NEW_JOB_TOUCHED=1
  if [[ "$LAUNCHCTL" == */* ]] && [ "$(basename "$LAUNCHCTL")" = "launchctl" ]; then
    install_path="$(dirname "$LAUNCHCTL"):$PATH"
  fi
  CF_DISPATCHER_WAIT_S="$wait_s" PATH="$install_path" bash "$NEWD/install.sh" live || return 1

  # Refresh written hashes because install.sh live rewrites config.json (dryRun=false).
  apply_record_written_hashes "$APPLY_BACKUP_DIR" || return 1

  # 13. Wait until the new job is running and NEWD/state.json mtime advanced after bootstrap.
  apply_wait_job_running "$NEW_LABEL" "$NEWD/state.json" "$threshold_ns" "$wait_s" || return 1
}

apply_main() {
  local wait_s
  wait_s="$(apply_wait_seconds)"

  # Pre-flight check; exits non-zero without touching anything if any check fails.
  ( source "$KIT/lib/check.sh" ) >/dev/null || exit 1

  # Boot out old label and wait until launchctl print returns 113 AND dispatcher.lock PID is gone.
  if ! apply_stop_and_wait_job "$OLD_LABEL" "$OLDD/dispatcher.lock" "$wait_s"; then
    exit 1
  fi

  APPLY_BACKUP_DIR=""
  APPLY_NEW_JOB_TOUCHED=0
  if ! apply_post_bootout_steps "$wait_s"; then
    if rollback "$APPLY_BACKUP_DIR"; then
      exit 1
    else
      exit 2
    fi
  fi

  echo "ON"
}

if [ "${verb:-apply}" = "apply" ] && [ "${APPLY_LIB_ONLY:-0}" != "1" ]; then
  apply_main "$@"
fi
