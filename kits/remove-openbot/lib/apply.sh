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

# Validated as text before any integer arithmetic so huge numbers cannot overflow Bash integers.
apply_wait_seconds() {
  local w="${APPLY_WAIT:-90}"
  if [[ "$w" =~ ^[1-9][0-9]?$ ]] && [ "$w" -le 90 ]; then
    printf '%s' "$w"
  else
    printf '90'
  fi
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

# Restores regular files with original mode/mtime and symlinks with their original link target.
apply_atomic_copy_preserve() {
  local src="$1" dst="$2"
  local dir base tmp target
  dir="$(dirname "$dst")"
  base="$(basename "$dst")"
  mkdir -p "$dir" || return 1
  if [ -L "$src" ]; then
    target="$(readlink "$src")" || return 1
    apply_atomic_symlink "$target" "$dst" || return 1
    return 0
  fi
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

# Runs a command asynchronously and waits for it so catchable signals interrupt promptly.
apply_run_interruptible() {
  local rc=0
  "$@" &
  APPLY_CHILD_PID=$!
  wait "$APPLY_CHILD_PID" || rc=$?
  APPLY_CHILD_PID=""
  return "$rc"
}

# Monotonic-deadline launchctl stop/wait helper.
# Modes:
#   bootout-wait : boots out <label>, verifies non-zero bootout against print, then waits until
#                  print returns 113 AND lock PID(s) are dead within <wait_s>.
#                  Exit codes: 0=stopped, 1=timed out after accepted bootout, 2=bootout rejected/still loaded.
#   wait-only    : waits without calling bootout until print returns 113 AND lock PID(s) are dead.
#                  Exit codes: 0=stopped, 1=timed out.
#   rollback-new : prints <label>; if not 113 boots it out; in all cases (even when already 113
#                  if check_pid=1) waits until print returns 113 AND lock PID(s) are dead.
#                  Exit codes: 0=was loaded & now stopped, 10=was already 113 & PID dead, 1=error/timeout.
apply_launchctl_stop_wait() {
  local mode="$1" label="$2" lock_file="$3" wait_s="$4" check_pid="${5:-1}"
  local initial_pid=""
  if [ -n "$lock_file" ]; then
    initial_pid="$(apply_read_lock_pid "$lock_file")"
  fi

  apply_run_interruptible node -e '
    const fs = require("fs");
    const { spawnSync } = require("child_process");

    const [mode, launchctl, target, lockFile, initialPidStr, waitSStr, checkPidStr] = process.argv.slice(1);
    const waitMs = Number(waitSStr) * 1000;
    const checkPid = checkPidStr === "1";
    const end = performance.now() + waitMs;
    const left = () => end - performance.now();

    const runLc = (args) => {
      const ms = Math.floor(left());
      if (ms <= 0) return { timedOut: true, status: null };
      const r = spawnSync(launchctl, args, { stdio: "ignore", killSignal: "SIGKILL", timeout: ms });
      const timedOut = Boolean((r.error && r.error.code === "ETIMEDOUT") || r.signal === "SIGKILL" || left() <= 0);
      return { timedOut, status: r.status };
    };

    const pidIsAlive = (pidStr) => {
      if (!/^[1-9][0-9]*$/.test(pidStr || "")) return false;
      const pid = Number(pidStr);
      if (!Number.isSafeInteger(pid) || pid <= 0) return false;
      try {
        process.kill(pid, 0);
        return true;
      } catch (e) {
        return e && e.code === "EPERM";
      }
    };

    const readLockPid = () => {
      if (!lockFile) return "";
      try {
        return fs.readFileSync(lockFile, "utf8").trim();
      } catch {
        return "";
      }
    };

    const anyLockPidAlive = () => {
      if (!checkPid) return false;
      if (pidIsAlive(initialPidStr)) return true;
      if (pidIsAlive(readLockPid())) return true;
      return false;
    };

    const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

    async function main() {
      let wasLoaded = true;

      if (mode === "bootout-wait") {
        const b = runLc(["bootout", target]);
        if (b.timedOut) {
          process.stderr.write(`apply failed: bootout ${target} timed out after ${waitSStr}s\n`);
          process.exit(1);
        }
        if (b.status !== 0) {
          const p = runLc(["print", target]);
          if (p.timedOut || p.status !== 113) {
            process.stderr.write(`apply failed: bootout ${target} failed (exit ${b.status}) and service is still loaded (print exit ${p.status})\n`);
            process.exit(2);
          }
        }
      } else if (mode === "rollback-new") {
        const p0 = runLc(["print", target]);
        if (p0.timedOut) {
          process.stderr.write(`rollback error: launchctl print ${target} timed out after ${waitSStr}s\n`);
          process.exit(1);
        }
        if (p0.status === 113) {
          wasLoaded = false;
          if (!anyLockPidAlive()) process.exit(10);
        } else {
          const b = runLc(["bootout", target]);
          if (b.timedOut) {
            process.stderr.write(`rollback error: bootout ${target} timed out after ${waitSStr}s\n`);
            process.exit(1);
          }
          if (b.status !== 0) {
            const p1 = runLc(["print", target]);
            if (p1.timedOut || p1.status !== 113) {
              process.stderr.write(`rollback error: bootout ${target} failed (exit ${b.status}) and service is still loaded (print exit ${p1.status})\n`);
              process.exit(1);
            }
          }
        }
      }

      for (;;) {
        const p = runLc(["print", target]);
        const alive = anyLockPidAlive();
        if (!p.timedOut && p.status === 113 && !alive && left() > 0) {
          process.exit(mode === "rollback-new" && !wasLoaded ? 10 : 0);
        }
        const rem = left();
        if (rem <= 50) {
          if (p.timedOut || p.status !== 113) {
            process.stderr.write(`apply failed: ${target} still loaded after ${waitSStr}s (launchctl print exit ${p.status})\n`);
          } else {
            const cur = readLockPid() || initialPidStr;
            process.stderr.write(`apply failed: dispatcher PID ${cur} from ${lockFile} still alive after ${waitSStr}s\n`);
          }
          process.exit(1);
        }
        await sleep(Math.min(1000, Math.floor(rem - 50)));
      }
    }

    main();
  ' "$mode" "$LAUNCHCTL" "$DOMAIN/$label" "$lock_file" "$initial_pid" "$wait_s" "$check_pid"
}

# Monotonic-deadline readiness wait: bounds every launchctl print call with SIGKILL at the deadline
# and rejects any late response after the deadline has elapsed.
apply_wait_job_running() {
  local label="$1" state_file="$2" threshold_ns="$3" wait_s="$4"
  apply_run_interruptible node -e '
    const fs = require("fs");
    const { spawnSync } = require("child_process");

    const [launchctl, target, stateFile, thresholdStr, waitSStr] = process.argv.slice(1);
    const waitMs = Number(waitSStr) * 1000;
    const thresholdNs = thresholdStr ? BigInt(thresholdStr) : 0n;
    const end = performance.now() + waitMs;
    const left = () => end - performance.now();
    const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

    async function main() {
      let lastRunning = false;
      for (;;) {
        const ms = Math.floor(left());
        if (ms <= 0) break;
        const r = spawnSync(launchctl, ["print", target], { encoding: "utf8", killSignal: "SIGKILL", timeout: ms });
        const timedOut = Boolean((r.error && r.error.code === "ETIMEDOUT") || r.signal === "SIGKILL" || left() <= 0);
        lastRunning = !timedOut && r.status === 0 && /state = running/.test(r.stdout || "");

        let stateOk = !stateFile;
        if (!timedOut && lastRunning && stateFile) {
          try {
            const st = fs.statSync(stateFile, { bigint: true });
            stateOk = st.mtimeNs > thresholdNs;
          } catch {
            stateOk = false;
          }
        }
        if (!timedOut && lastRunning && stateOk && left() > 0) {
          process.exit(0);
        }
        const rem = left();
        if (rem <= 50) break;
        await sleep(Math.min(1000, Math.floor(rem - 50)));
      }
      if (!lastRunning) {
        process.stderr.write(`apply failed: ${target} did not reach state = running within ${waitSStr}s\n`);
      } else {
        process.stderr.write(`apply failed: ${stateFile} mtime did not advance after bootstrap within ${waitSStr}s\n`);
      }
      process.exit(1);
    }

    main();
  ' "$LAUNCHCTL" "$DOMAIN/$label" "$state_file" "$threshold_ns" "$wait_s"
}

# Copies a regular file (preserving mode/mtime) or a symlink (preserving link target) and verifies the copy.
apply_copy_and_verify() {
  local src="$1" dst="$2" target=""
  mkdir -p "$(dirname "$dst")" || return 1
  if [ -L "$src" ]; then
    target="$(readlink "$src")" || return 1
    rm -f "$dst" 2>/dev/null || true
    if ! ln -s "$target" "$dst"; then
      rm -f "$dst" 2>/dev/null || true
      return 1
    fi
    if [ ! -L "$dst" ] || [ "$(readlink "$dst")" != "$target" ]; then
      rm -f "$dst" 2>/dev/null || true
      echo "backup verification failed: symlink $dst does not match $src" >&2
      return 1
    fi
    return 0
  fi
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

# Pre-bootout checks that must fail cleanly before touching launchd:
#   - usable old plist in LaunchAgents (F7)
#   - no colliding pre-existing target files at destinations this kit writes (F8)
apply_preflight_checks() {
  local old_plist="$LAUNCH_AGENTS/$OLD_LABEL.plist"
  local h tf base

  if [ ! -f "$old_plist" ] || [ ! -r "$old_plist" ]; then
    echo "apply failed: usable old plist not found in LaunchAgents: $old_plist" >&2
    return 1
  fi
  if command -v plutil >/dev/null 2>&1; then
    if ! plutil -lint "$old_plist" >/dev/null 2>&1; then
      echo "apply failed: old plist in LaunchAgents is not valid XML/plist: $old_plist" >&2
      return 1
    fi
  fi
  if ! node -e '
    const fs = require("fs");
    const [p, want] = process.argv.slice(1);
    const xml = fs.readFileSync(p, "utf8");
    const m = xml.match(/<key>Label<\/key>\s*<string>([^<]*)<\/string>/);
    if (!m || m[1] !== want) process.exit(1);
  ' "$old_plist" "$OLD_LABEL"; then
    echo "apply failed: old plist in LaunchAgents does not match label $OLD_LABEL: $old_plist" >&2
    return 1
  fi

  if [ -e "$LAUNCH_AGENTS/$NEW_LABEL.plist" ] || [ -L "$LAUNCH_AGENTS/$NEW_LABEL.plist" ]; then
    echo "apply failed: destination plist already exists in LaunchAgents: $LAUNCH_AGENTS/$NEW_LABEL.plist" >&2
    return 1
  fi
  if [ -e "$OLDD/$NEW_LABEL.plist" ] || [ -L "$OLDD/$NEW_LABEL.plist" ]; then
    echo "apply failed: destination plist template already exists: $OLDD/$NEW_LABEL.plist" >&2
    return 1
  fi
  if [ -L "$OLDD/bin" ] || { [ -e "$OLDD/bin" ] && [ ! -d "$OLDD/bin" ]; }; then
    echo "apply failed: $OLDD/bin exists and is not a directory" >&2
    return 1
  fi
  for h in "${APPLY_HELPER_FILES[@]}"; do
    if [ -e "$OLDD/bin/$h" ] || [ -L "$OLDD/bin/$h" ]; then
      echo "apply failed: destination helper already exists: $OLDD/bin/$h" >&2
      return 1
    fi
  done
  for tf in "$KIT"/dispatcher-test/*.test.mjs; do
    [ -f "$tf" ] || continue
    base="$(basename "$tf")"
    if [ -e "$OLDD/test/$base" ] || [ -L "$OLDD/test/$base" ]; then
      echo "apply failed: destination test already exists: $OLDD/test/$base" >&2
      return 1
    fi
  done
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

  # Old LaunchAgents plist is mandatory and verified so rollback can always restore it (F7).
  apply_copy_and_verify "$LAUNCH_AGENTS/$OLD_LABEL.plist" "$backup_dir/launch-agents/$OLD_LABEL.plist" || return 1

  ls -lR "$OLDD" > "$backup_dir/ls-lR.txt" || return 1
  [ -s "$backup_dir/ls-lR.txt" ] || {
    echo "backup verification failed: empty ls-lR.txt" >&2
    return 1
  }

  if [ -d "$OLDD/bin" ] && [ ! -L "$OLDD/bin" ]; then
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
    printf '%s\n' "test/$base" >> "$backup_dir/added-files.txt" || return 1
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
  # Include the rendered LaunchAgents plist once install.sh live has written it (F10).
  if [ -f "$LAUNCH_AGENTS/$NEW_LABEL.plist" ]; then
    files+=("$LAUNCH_AGENTS/$NEW_LABEL.plist")
  fi

  node -e '
    const fs = require("fs");
    const path = require("path");
    const crypto = require("crypto");
    const [outFile, newd, ...entries] = process.argv.slice(1);
    const sorted = [...new Set(entries)].sort();
    const lines = sorted.map((entry) => {
      const full = path.resolve(newd, entry);
      const hash = crypto.createHash("sha256").update(fs.readFileSync(full)).digest("hex");
      return `${hash}  ${entry}`;
    });
    const tmp = `${outFile}.tmp-${process.pid}`;
    fs.writeFileSync(tmp, lines.join("\n") + "\n");
    fs.renameSync(tmp, outFile);
  ' "$backup_dir/written-hashes.sha256" "$NEWD" "${files[@]}"
}

# Removes temporary artifacts left by a mid-flight patcher or atomic copy failure under $OLDD (F9).
apply_clean_partial_artifacts() {
  node -e '
    const fs = require("fs");
    const path = require("path");
    const [oldd, newLabel, scriptsDir, agentsDir] = process.argv.slice(1);

    const unlinkMatch = (dir, pred) => {
      if (!fs.existsSync(dir)) return;
      for (const name of fs.readdirSync(dir)) {
        if (!pred(name)) continue;
        fs.unlinkSync(path.join(dir, name));
      }
    };

    const isPatchTmp = (name) =>
      /\.remove-openbot-[^/]+\.tmp$/.test(name) ||
      /^\..*\.remove-openbot-tmp\.[0-9]+$/.test(name) ||
      name.endsWith(".cf486-tmp") ||
      name.endsWith(".cf486-orig");

    for (const sub of ["", "lib", "prompts", "test"]) {
      unlinkMatch(sub ? path.join(oldd, sub) : oldd, isPatchTmp);
    }
    unlinkMatch(
      path.join(oldd, "bin"),
      (name) =>
        isPatchTmp(name) ||
        /^(?:slot-run\.sh|graphify-card\.sh|slots\.conf)\.tmp-[0-9]+$/.test(name),
    );
    const newTplTmp = path.join(oldd, `${newLabel}.plist.cf486-tmp`);
    if (fs.existsSync(newTplTmp)) fs.unlinkSync(newTplTmp);
    const isAtomicTmp = (name) => /^\..*\.remove-openbot-tmp\.[0-9]+$/.test(name);
    for (const dir of [scriptsDir, agentsDir]) {
      unlinkMatch(dir, isAtomicTmp);
    }
  ' "$OLDD" "$NEW_LABEL" "$OPENBOT_SCRIPTS" "$LAUNCH_AGENTS"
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
  local wait_s nrc=0 lock_file="" new_was_touched=0 rel h

  wait_s="$(apply_wait_seconds)"

  # 1. Stop the new job if loaded, and even if print already returns 113 verify any new PID
  #    in NEWD/dispatcher.lock has exited before proceeding (F4).
  if [ -d "$NEWD" ] && [ ! -L "$NEWD" ]; then
    lock_file="$NEWD/dispatcher.lock"
    new_was_touched=1
  fi
  if [ "${APPLY_NEW_JOB_TOUCHED:-0}" = "1" ] || [ -f "$LAUNCH_AGENTS/$NEW_LABEL.plist" ]; then
    new_was_touched=1
  fi

  if [ "$new_was_touched" -eq 1 ]; then
    apply_launchctl_stop_wait "rollback-new" "$NEW_LABEL" "$lock_file" "$wait_s" "1" || nrc=$?
  else
    apply_launchctl_stop_wait "rollback-new" "$NEW_LABEL" "" "$wait_s" "0" || nrc=$?
  fi
  if [ "$nrc" -ne 0 ] && [ "$nrc" -ne 10 ]; then
    apply_rollback_fail "$backup_dir"
    return 2
  fi

  if [ "$nrc" -eq 0 ] || [ "$new_was_touched" -eq 1 ]; then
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
    # 3. Remove files added by the kit and any partial patcher temp artifacts under OLDD (F9).
    if [ -f "$backup_dir/added-files.txt" ]; then
      while IFS= read -r rel; do
        [ -n "$rel" ] || continue
        if [ -e "$OLDD/$rel" ] || [ -L "$OLDD/$rel" ]; then
          if ! rm "$OLDD/$rel"; then
            apply_rollback_fail "$backup_dir" "rollback error: could not remove $OLDD/$rel"
            return 2
          fi
        fi
      done < "$backup_dir/added-files.txt"
    fi
    if [ -e "$OLDD/$NEW_LABEL.plist" ] || [ -L "$OLDD/$NEW_LABEL.plist" ]; then
      if ! rm "$OLDD/$NEW_LABEL.plist"; then
        apply_rollback_fail "$backup_dir" "rollback error: could not remove $OLDD/$NEW_LABEL.plist"
        return 2
      fi
    fi
    if ! apply_clean_partial_artifacts; then
      apply_rollback_fail "$backup_dir" "rollback error: could not clean partial patch artifacts in $OLDD"
      return 2
    fi
    if [ -d "$OLDD/bin" ] && [ ! -f "$backup_dir/meta-bin-existed" ]; then
      if ! rmdir "$OLDD/bin"; then
        apply_rollback_fail "$backup_dir" "rollback error: could not remove created directory $OLDD/bin"
        return 2
      fi
    fi

    # 4. Restore backed-up dispatcher files into OLDD (preserving file/symlink types).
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

    # 5. Restore original helpers into OPENBOT_SCRIPTS (atomically preserving regular file or symlink).
    if [ -d "$backup_dir/scripts" ]; then
      for h in "${APPLY_HELPER_FILES[@]}"; do
        if [ -e "$backup_dir/scripts/$h" ] || [ -L "$backup_dir/scripts/$h" ]; then
          if ! apply_atomic_copy_preserve "$backup_dir/scripts/$h" "$OPENBOT_SCRIPTS/$h"; then
            apply_rollback_fail "$backup_dir" "rollback error: could not restore $OPENBOT_SCRIPTS/$h"
            return 2
          fi
        fi
      done
    fi

    # 6. Restore old plist into LaunchAgents (preserving regular file or symlink).
    if [ -e "$backup_dir/launch-agents/$OLD_LABEL.plist" ] || [ -L "$backup_dir/launch-agents/$OLD_LABEL.plist" ]; then
      if ! apply_atomic_copy_preserve "$backup_dir/launch-agents/$OLD_LABEL.plist" "$LAUNCH_AGENTS/$OLD_LABEL.plist"; then
        apply_rollback_fail "$backup_dir" "rollback error: could not restore $LAUNCH_AGENTS/$OLD_LABEL.plist"
        return 2
      fi
    fi
  fi

  # 7. Before bootstrapping OLD_LABEL, confirm OLD_LABEL is unloaded and its PID has exited (F2).
  if ! apply_launchctl_stop_wait "wait-only" "$OLD_LABEL" "$OLDD/dispatcher.lock" "$wait_s" "1"; then
    apply_rollback_fail "$backup_dir"
    return 2
  fi

  # 8. Re-enable and bootstrap the old job once, then wait for state = running.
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
  local tf h threshold_ns real_launchctl wrap_dir boot_ts_file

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

  # 11. Run install.sh live through a tiny launchctl shim that timestamps the exact moment
  #     of `launchctl bootstrap` so state.json mtime verification is tied to the actual bootstrap (F6).
  APPLY_NEW_JOB_TOUCHED=1
  real_launchctl="$(command -v "$LAUNCHCTL")" || return 1
  wrap_dir="$APPLY_WORK_DIR/lc-wrap"
  boot_ts_file="$APPLY_WORK_DIR/bootstrap-ts.txt"
  mkdir -p "$wrap_dir" || return 1
  rm -f "$boot_ts_file" || return 1
  cat <<'WRAP' > "$wrap_dir/launchctl" || return 1
#!/usr/bin/env bash
if [ "${1:-}" = "bootstrap" ] && [ -n "${APPLY_BOOT_TS_FILE:-}" ]; then
  node -e '
    const fs = require("fs");
    const [outFile, marker, stateFile] = process.argv.slice(1);
    fs.writeFileSync(marker, "");
    const markNs = fs.statSync(marker, { bigint: true }).mtimeNs;
    fs.unlinkSync(marker);
    let stateNs = 0n;
    if (stateFile && fs.existsSync(stateFile)) {
      stateNs = fs.statSync(stateFile, { bigint: true }).mtimeNs;
    }
    fs.writeFileSync(outFile, String(markNs > stateNs ? markNs : stateNs));
  ' "$APPLY_BOOT_TS_FILE" "${APPLY_BOOT_TS_FILE}.marker.$$" "${APPLY_STATE_FILE:-}" || exit 1
fi
exec "$APPLY_REAL_LAUNCHCTL" "$@"
WRAP
  chmod 755 "$wrap_dir/launchctl" || return 1

  CF_DISPATCHER_WAIT_S="$wait_s" \
    APPLY_REAL_LAUNCHCTL="$real_launchctl" \
    APPLY_BOOT_TS_FILE="$boot_ts_file" \
    APPLY_STATE_FILE="$NEWD/state.json" \
    PATH="$wrap_dir:$PATH" \
    bash "$NEWD/install.sh" live || return 1

  if [ ! -s "$boot_ts_file" ]; then
    echo "apply failed: install.sh live did not invoke launchctl bootstrap" >&2
    return 1
  fi
  threshold_ns="$(cat "$boot_ts_file")" || return 1

  # Refresh written hashes to include post-live config.json and the rendered LaunchAgents plist (F10).
  apply_record_written_hashes "$APPLY_BACKUP_DIR" || return 1

  # 12. Wait until the new job is running and NEWD/state.json mtime advanced after bootstrap.
  apply_wait_job_running "$NEW_LABEL" "$NEWD/state.json" "$threshold_ns" "$wait_s" || return 1
}

apply_acquire_lock() {
  local key lock_dir holder_pid="" tries=0
  key="$(node -e '
    const crypto = require("crypto");
    const h = crypto.createHash("sha256").update(process.argv.slice(1).join("\0")).digest("hex").slice(0, 24);
    process.stdout.write(h);
  ' "$OLDD" "$CF_SUPPORT" "$DOMAIN")" || return 1
  lock_dir="${TMPDIR:-/tmp}/remove-openbot-apply-${key}.lock"

  while [ "$tries" -lt 2 ]; do
    if mkdir "$lock_dir" 2>/dev/null; then
      printf '%s\n' "$$" > "$lock_dir/pid" || { rmdir "$lock_dir" 2>/dev/null || true; return 1; }
      APPLY_LOCK_DIR="$lock_dir"
      return 0
    fi
    # Brief wait in case the holder just created the lock directory and is writing its PID.
    if [ ! -f "$lock_dir/pid" ]; then
      sleep 0.1
    fi
    holder_pid="$(tr -d '[:space:]' < "$lock_dir/pid" 2>/dev/null || true)"
    if [[ "$holder_pid" =~ ^[1-9][0-9]*$ ]] && ! kill -0 "$holder_pid" 2>/dev/null; then
      # Stale lock from a dead process: move it aside atomically and retry once.
      local stale="${lock_dir}.stale.$$"
      if mv "$lock_dir" "$stale" 2>/dev/null; then
        rm -rf "$stale" 2>/dev/null || true
      fi
      tries=$((tries + 1))
      continue
    fi
    echo "apply failed: another remove-openbot apply is already running (lock: $lock_dir)" >&2
    return 1
  done

  echo "apply failed: another remove-openbot apply is already running (lock: $lock_dir)" >&2
  return 1
}

apply_cleanup() {
  if [ -n "${APPLY_WORK_DIR:-}" ] && [ -d "$APPLY_WORK_DIR" ]; then
    rm -rf "$APPLY_WORK_DIR" 2>/dev/null || true
  fi
  if [ -n "${APPLY_LOCK_DIR:-}" ] && [ -d "$APPLY_LOCK_DIR" ]; then
    local holder=""
    holder="$(tr -d '[:space:]' < "$APPLY_LOCK_DIR/pid" 2>/dev/null || true)"
    if [ "$holder" = "$$" ] || [ -z "$holder" ]; then
      rm -rf "$APPLY_LOCK_DIR" 2>/dev/null || true
    fi
  fi
}

apply_on_signal() {
  trap '' INT TERM HUP
  if [ -n "${APPLY_CHILD_PID:-}" ]; then
    kill -TERM "$APPLY_CHILD_PID" 2>/dev/null || true
    wait "$APPLY_CHILD_PID" 2>/dev/null || true
    APPLY_CHILD_PID=""
  fi
  if [ "${APPLY_PAST_BOOTOUT:-0}" = "1" ]; then
    if [ "${APPLY_IN_ROLLBACK:-0}" = "1" ]; then
      return 0
    fi
    APPLY_IN_ROLLBACK=1
    echo "apply interrupted; rolling back" >&2
    if rollback "${APPLY_BACKUP_DIR:-}"; then
      exit 1
    else
      exit 2
    fi
  fi
  exit 143
}

apply_main() {
  local wait_s stop_rc=0
  wait_s="$(apply_wait_seconds)"

  APPLY_LOCK_DIR=""
  APPLY_WORK_DIR=""
  APPLY_BACKUP_DIR=""
  APPLY_NEW_JOB_TOUCHED=0
  APPLY_PAST_BOOTOUT=0
  APPLY_IN_ROLLBACK=0
  APPLY_CHILD_PID=""

  # Serialize concurrent apply invocations from before check until apply or rollback finishes (F1).
  apply_acquire_lock || exit 1
  APPLY_WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/remove-openbot-work.XXXXXX")" || exit 1
  trap 'apply_cleanup' EXIT
  trap 'apply_on_signal' INT TERM HUP

  # Pre-flight check and pre-bootout safety checks (F7, F8); exits non-zero without touching launchd.
  ( source "$KIT/lib/check.sh" ) >/dev/null || exit 1
  apply_preflight_checks || exit 1

  # Boot out old label and wait until launchctl print returns 113 AND dispatcher.lock PID is gone.
  APPLY_PAST_BOOTOUT=1
  apply_launchctl_stop_wait "bootout-wait" "$OLD_LABEL" "$OLDD/dispatcher.lock" "$wait_s" "1" || stop_rc=$?
  if [ "$stop_rc" -eq 2 ]; then
    # Bootout was rejected and old job is still loaded: nothing was changed.
    APPLY_PAST_BOOTOUT=0
    exit 1
  elif [ "$stop_rc" -ne 0 ]; then
    # Bootout was accepted (or timed out): run single-attempt recovery (F2).
    APPLY_IN_ROLLBACK=1
    if rollback ""; then
      exit 1
    else
      exit 2
    fi
  fi

  if ! apply_post_bootout_steps "$wait_s"; then
    APPLY_IN_ROLLBACK=1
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
