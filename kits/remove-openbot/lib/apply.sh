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
# Spawns each launchctl call in its own detached process group and kills/reaps that process group
# on timeout or SIGTERM/SIGINT/SIGHUP so no orphaned launchctl can outlive the call (F3, F5).
# Modes:
#   bootout-wait : boots out <label>, verifies non-zero bootout against print, then waits until
#                  print returns 113 AND lock PID(s) are dead within <wait_s>.
#                  Exit codes: 0=stopped, 1=timed out / uncertain after bootout (trigger rollback),
#                              2=bootout rejected and print confirmed service still loaded (no rollback).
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
    const { spawn } = require("child_process");

    const [mode, launchctl, target, lockFile, initialPidStr, waitSStr, checkPidStr] = process.argv.slice(1);
    const waitNs = BigInt(waitSStr) * 1_000_000_000n;
    const checkPid = checkPidStr === "1";
    const endNs = process.hrtime.bigint() + waitNs;
    const leftMs = () => Number(endNs - process.hrtime.bigint()) / 1e6;

    let activeChild = null;
    let activeTimer = null;
    let activeSleep = null;
    let aborted = false;
    let reaping = false;

    const killGroup = (child) => {
      if (!child || !child.pid) return;
      try { process.kill(-child.pid, "SIGKILL"); } catch {}
      try { child.kill("SIGKILL"); } catch {}
    };

    const killAndReapGroup = (pgid) => new Promise((resolve) => {
      if (!pgid) return resolve();
      const sendKill = () => {
        try { process.kill(-pgid, "SIGKILL"); } catch {}
        try { process.kill(pgid, "SIGKILL"); } catch {}
      };
      sendKill();
      const check = () => {
        try {
          process.kill(-pgid, 0);
          sendKill();
          setTimeout(check, 20);
        } catch {
          return resolve();
        }
      };
      setTimeout(check, 10);
    });

    const onAbort = () => {
      aborted = true;
      if (activeTimer) { clearTimeout(activeTimer); activeTimer = null; }
      if (activeSleep) { clearTimeout(activeSleep.t); activeSleep.resolve(); activeSleep = null; }
      if (activeChild) {
        killGroup(activeChild);
      } else if (!reaping) {
        process.exit(143);
      }
    };
    process.on("SIGTERM", onAbort);
    process.on("SIGINT", onAbort);
    process.on("SIGHUP", onAbort);

    const runLc = (args) => new Promise((resolve) => {
      if (aborted) return resolve({ timedOut: true, aborted: true, status: null });
      const ms = Math.floor(leftMs());
      if (ms <= 0) return resolve({ timedOut: true, aborted: false, status: null });

      let timedOut = false;
      const child = spawn(launchctl, args, { detached: true, stdio: "ignore" });
      activeChild = child;

      activeTimer = setTimeout(() => {
        timedOut = true;
        killGroup(child);
      }, ms);

      const finish = async (status, signal) => {
        if (activeTimer) { clearTimeout(activeTimer); activeTimer = null; }
        const pgid = child.pid;
        activeChild = null;
        const late = timedOut || signal === "SIGKILL" || leftMs() <= 0;
        if (timedOut || aborted || signal === "SIGKILL") {
          reaping = true;
          await killAndReapGroup(pgid);
          reaping = false;
        }
        resolve({ timedOut: late, aborted, status });
      };

      child.on("error", () => finish(null, null));
      child.on("close", (code, signal) => finish(code, signal));
    });

    const sleep = (ms) => new Promise((resolve) => {
      if (aborted || ms <= 0) return resolve();
      const t = setTimeout(() => { activeSleep = null; resolve(); }, ms);
      activeSleep = { t, resolve };
    });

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

    async function main() {
      let wasLoaded = true;

      if (mode === "bootout-wait") {
        const b = await runLc(["bootout", target]);
        if (aborted) process.exit(143);
        if (b.timedOut) {
          process.stderr.write(`apply failed: bootout ${target} timed out after ${waitSStr}s\n`);
          process.exit(1);
        }
        if (b.status !== 0) {
          // Treat any non-zero bootout as an uncertain stop and forward to single rollback (F2).
          process.stderr.write(`apply failed: bootout ${target} returned exit ${b.status}; attempting single rollback\n`);
          process.exit(1);
        }
      } else if (mode === "rollback-new") {
        const p0 = await runLc(["print", target]);
        if (aborted) process.exit(143);
        if (p0.timedOut) {
          process.stderr.write(`rollback error: launchctl print ${target} timed out after ${waitSStr}s\n`);
          process.exit(1);
        }
        if (p0.status === 113) {
          wasLoaded = false;
          if (!anyLockPidAlive()) process.exit(10);
        } else {
          const b = await runLc(["bootout", target]);
          if (aborted) process.exit(143);
          if (b.timedOut) {
            process.stderr.write(`rollback error: bootout ${target} timed out after ${waitSStr}s\n`);
            process.exit(1);
          }
          if (b.status !== 0) {
            const p1 = await runLc(["print", target]);
            if (aborted) process.exit(143);
            if (p1.timedOut || p1.status !== 113) {
              process.stderr.write(`rollback error: bootout ${target} failed (exit ${b.status}) and service is still loaded (print exit ${p1.status})\n`);
              process.exit(1);
            }
          }
        }
      }

      for (;;) {
        if (aborted) process.exit(143);
        const p = await runLc(["print", target]);
        if (aborted) process.exit(143);
        const alive = anyLockPidAlive();
        if (!p.timedOut && p.status === 113 && !alive && leftMs() > 0) {
          process.exit(mode === "rollback-new" && !wasLoaded ? 10 : 0);
        }
        const rem = leftMs();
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

# Monotonic-deadline readiness wait:
#   - Uses a shared monotonic deadline (from bootstrap when boot_meta_file is provided, else now + wait_s) (F5).
#   - Kills/reaps launchctl process group on timeout or signal (F3, F5).
#   - When state_file is provided, requires state.json to have been written after the actual bootstrap (F6):
#     either strictly after bootstrap returned (mtimeNs > markAfterNs), or by the newly booted live dispatcher
#     process that wrote dispatcher.lock after bootstrap began (lockNs > max(markBeforeNs, preLockNs), lock PID
#     alive, and stateNs >= lockNs).
apply_wait_job_running() {
  local label="$1" state_file="$2" boot_meta_file="$3" wait_s="$4" lock_file="${5:-}"
  apply_run_interruptible node -e '
    const fs = require("fs");
    const { spawn } = require("child_process");

    const [launchctl, target, stateFile, bootMetaFile, waitSStr, lockFile] = process.argv.slice(1);
    const waitNs = BigInt(waitSStr) * 1_000_000_000n;
    let bootMeta = null;
    if (bootMetaFile && fs.existsSync(bootMetaFile)) {
      bootMeta = JSON.parse(fs.readFileSync(bootMetaFile, "utf8"));
    }
    const startMonoNs = bootMeta && bootMeta.bootMonoNs ? BigInt(bootMeta.bootMonoNs) : process.hrtime.bigint();
    const endNs = startMonoNs + waitNs;
    const leftMs = () => Number(endNs - process.hrtime.bigint()) / 1e6;

    const markBeforeNs = bootMeta ? BigInt(bootMeta.markBeforeNs) : 0n;
    const markAfterNs = bootMeta ? BigInt(bootMeta.markAfterNs) : 0n;
    const preStateNs = bootMeta ? BigInt(bootMeta.preStateNs) : 0n;
    const preLockNs = bootMeta ? BigInt(bootMeta.preLockNs) : 0n;
    const lockFloorNs = markBeforeNs > preLockNs ? markBeforeNs : preLockNs;

    let activeChild = null;
    let activeTimer = null;
    let activeSleep = null;
    let aborted = false;
    let reaping = false;

    const killGroup = (child) => {
      if (!child || !child.pid) return;
      try { process.kill(-child.pid, "SIGKILL"); } catch {}
      try { child.kill("SIGKILL"); } catch {}
    };

    const killAndReapGroup = (pgid) => new Promise((resolve) => {
      if (!pgid) return resolve();
      const sendKill = () => {
        try { process.kill(-pgid, "SIGKILL"); } catch {}
        try { process.kill(pgid, "SIGKILL"); } catch {}
      };
      sendKill();
      const check = () => {
        try {
          process.kill(-pgid, 0);
          sendKill();
          setTimeout(check, 20);
        } catch {
          return resolve();
        }
      };
      setTimeout(check, 10);
    });

    const onAbort = () => {
      aborted = true;
      if (activeTimer) { clearTimeout(activeTimer); activeTimer = null; }
      if (activeSleep) { clearTimeout(activeSleep.t); activeSleep.resolve(); activeSleep = null; }
      if (activeChild) {
        killGroup(activeChild);
      } else if (!reaping) {
        process.exit(143);
      }
    };
    process.on("SIGTERM", onAbort);
    process.on("SIGINT", onAbort);
    process.on("SIGHUP", onAbort);

    const runPrint = () => new Promise((resolve) => {
      if (aborted) return resolve({ timedOut: true, status: null, stdout: "" });
      const ms = Math.floor(leftMs());
      if (ms <= 0) return resolve({ timedOut: true, status: null, stdout: "" });

      let timedOut = false;
      let stdout = "";
      const child = spawn(launchctl, ["print", target], { detached: true, stdio: ["ignore", "pipe", "ignore"] });
      activeChild = child;
      child.stdout.on("data", (d) => { stdout += d.toString("utf8"); });

      activeTimer = setTimeout(() => {
        timedOut = true;
        killGroup(child);
      }, ms);

      const finish = async (status, signal) => {
        if (activeTimer) { clearTimeout(activeTimer); activeTimer = null; }
        const pgid = child.pid;
        activeChild = null;
        const late = timedOut || signal === "SIGKILL" || leftMs() <= 0;
        if (timedOut || aborted || signal === "SIGKILL") {
          reaping = true;
          await killAndReapGroup(pgid);
          reaping = false;
        }
        resolve({ timedOut: late, status, stdout });
      };

      child.on("error", () => finish(null, null));
      child.on("close", (code, signal) => finish(code, signal));
    });

    const sleep = (ms) => new Promise((resolve) => {
      if (aborted || ms <= 0) return resolve();
      const t = setTimeout(() => { activeSleep = null; resolve(); }, ms);
      activeSleep = { t, resolve };
    });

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

    const checkStateAfterBootstrap = () => {
      if (!stateFile) return true;
      let stateNs;
      try {
        stateNs = fs.statSync(stateFile, { bigint: true }).mtimeNs;
      } catch {
        return false;
      }
      if (stateNs <= preStateNs) return false;
      if (stateNs > markAfterNs) return true;
      // Allow a state.json written while bootstrap was still returning ONLY if the newly spawned
      // live dispatcher wrote dispatcher.lock after bootstrap began and wrote state.json at/after that.
      if (lockFile) {
        try {
          const lockNs = fs.statSync(lockFile, { bigint: true }).mtimeNs;
          const lockPid = fs.readFileSync(lockFile, "utf8").trim();
          if (lockNs > lockFloorNs && pidIsAlive(lockPid) && stateNs >= lockNs) {
            return true;
          }
        } catch {}
      }
      return false;
    };

    async function main() {
      let lastRunning = false;
      for (;;) {
        if (aborted) process.exit(143);
        if (leftMs() <= 0) break;
        const r = await runPrint();
        if (aborted) process.exit(143);
        lastRunning = !r.timedOut && r.status === 0 && /state = running/.test(r.stdout || "");
        const stateOk = !r.timedOut && lastRunning && checkStateAfterBootstrap();
        if (!r.timedOut && lastRunning && stateOk && leftMs() > 0) {
          process.exit(0);
        }
        const rem = leftMs();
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
  ' "$LAUNCHCTL" "$DOMAIN/$label" "$state_file" "$boot_meta_file" "$wait_s" "$lock_file"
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
#   - usable old plist in LaunchAgents with valid Label and Program/ProgramArguments (F7)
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
    const { spawnSync } = require("child_process");
    const [p, want] = process.argv.slice(1);

    let obj = null;
    const conv = spawnSync("plutil", ["-convert", "json", "-o", "-", p], { encoding: "utf8" });
    if (conv.status === 0) {
      try { obj = JSON.parse(conv.stdout); } catch { process.exit(1); }
    } else {
      const xml = fs.readFileSync(p, "utf8");
      const labelM = xml.match(/<key>Label<\/key>\s*<string>([^<]*)<\/string>/);
      const progM = xml.match(/<key>Program<\/key>\s*<string>([^<]*)<\/string>/);
      const arrM = xml.match(/<key>ProgramArguments<\/key>\s*<array>([\s\S]*?)<\/array>/);
      obj = { Label: labelM ? labelM[1] : undefined };
      if (progM) obj.Program = progM[1];
      if (arrM) obj.ProgramArguments = [...arrM[1].matchAll(/<string>([^<]*)<\/string>/g)].map((m) => m[1]);
    }

    if (!obj || typeof obj !== "object" || Array.isArray(obj)) process.exit(1);
    if (obj.Label !== want) process.exit(1);

    const hasProgram = typeof obj.Program === "string" && obj.Program.trim().length > 0;
    const hasArgs = Array.isArray(obj.ProgramArguments) &&
      obj.ProgramArguments.length > 0 &&
      obj.ProgramArguments.every((a) => typeof a === "string") &&
      obj.ProgramArguments[0].trim().length > 0;
    if (!hasProgram && !hasArgs) process.exit(1);

    const cmd = hasProgram ? obj.Program : obj.ProgramArguments[0];
    if (cmd.startsWith("/")) {
      try {
        if (!fs.statSync(cmd).isFile()) process.exit(1);
        fs.accessSync(cmd, fs.constants.X_OK);
      } catch { process.exit(1); }
    }
  ' "$old_plist" "$OLD_LABEL"; then
    echo "apply failed: old plist in LaunchAgents is missing valid Label or Program/ProgramArguments: $old_plist" >&2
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

  # Snapshot pre-existing entries so rollback only cleans temp artifacts created by this run (F12).
  node -e '
    const fs = require("fs");
    const path = require("path");
    const [outFile, oldd, scriptsDir, agentsDir] = process.argv.slice(1);
    const listNames = (dir) => {
      try { return fs.readdirSync(dir).sort(); } catch { return []; }
    };
    const data = {
      dispatcher: {
        "": listNames(oldd),
        "lib": listNames(path.join(oldd, "lib")),
        "prompts": listNames(path.join(oldd, "prompts")),
        "test": listNames(path.join(oldd, "test")),
        "bin": listNames(path.join(oldd, "bin")),
      },
      scripts: listNames(scriptsDir),
      agents: listNames(agentsDir),
    };
    fs.writeFileSync(outFile, JSON.stringify(data, null, 2) + "\n");
  ' "$backup_dir/preexisting-files.json" "$OLDD" "$OPENBOT_SCRIPTS" "$LAUNCH_AGENTS" || return 1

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

# Removes temporary artifacts created by this run's patchers or atomic swaps, never deleting
# files that already existed before apply (F9, F12).
apply_clean_partial_artifacts() {
  local backup_dir="$1"
  node -e '
    const fs = require("fs");
    const path = require("path");
    const [oldd, newLabel, scriptsDir, agentsDir, preFile] = process.argv.slice(1);

    let pre = { dispatcher: {}, scripts: [], agents: [] };
    if (preFile && fs.existsSync(preFile)) {
      pre = JSON.parse(fs.readFileSync(preFile, "utf8"));
    }

    const unlinkMatch = (dir, preNames, pred) => {
      if (!fs.existsSync(dir)) return;
      const keep = new Set(preNames || []);
      for (const name of fs.readdirSync(dir)) {
        if (keep.has(name)) continue;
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
      const dir = sub ? path.join(oldd, sub) : oldd;
      unlinkMatch(dir, pre.dispatcher && pre.dispatcher[sub], isPatchTmp);
    }
    unlinkMatch(
      path.join(oldd, "bin"),
      pre.dispatcher && pre.dispatcher.bin,
      (name) =>
        isPatchTmp(name) ||
        /^(?:slot-run\.sh|graphify-card\.sh|slots\.conf)\.tmp-[0-9]+$/.test(name),
    );
    const newTplTmpName = `${newLabel}.plist.cf486-tmp`;
    if (!(pre.dispatcher && pre.dispatcher[""] && pre.dispatcher[""].includes(newTplTmpName))) {
      const newTplTmp = path.join(oldd, newTplTmpName);
      if (fs.existsSync(newTplTmp)) fs.unlinkSync(newTplTmp);
    }
    const isAtomicTmp = (name) => /^\..*\.remove-openbot-tmp\.[0-9]+$/.test(name);
    unlinkMatch(scriptsDir, pre.scripts, isAtomicTmp);
    unlinkMatch(agentsDir, pre.agents, isAtomicTmp);
  ' "$OLDD" "$NEW_LABEL" "$OPENBOT_SCRIPTS" "$LAUNCH_AGENTS" "$backup_dir/preexisting-files.json"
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
    # 3. Remove files added by the kit and temp artifacts created by this run under OLDD (F9, F12).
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
    if ! apply_clean_partial_artifacts "$backup_dir"; then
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

  # 8. Re-enable and bootstrap the old job once, sharing one monotonic wait_s deadline through readiness (F5).
  if [ ! -f "$LAUNCH_AGENTS/$OLD_LABEL.plist" ]; then
    apply_rollback_fail "$backup_dir" "rollback error: old plist missing at $LAUNCH_AGENTS/$OLD_LABEL.plist"
    return 2
  fi
  if ! "$LAUNCHCTL" enable "$DOMAIN/$OLD_LABEL" >/dev/null 2>&1; then
    apply_rollback_fail "$backup_dir" "rollback error: launchctl enable $OLD_LABEL failed"
    return 2
  fi
  if ! apply_bootstrap_and_wait_running "$OLD_LABEL" "$LAUNCH_AGENTS/$OLD_LABEL.plist" "$wait_s"; then
    apply_rollback_fail "$backup_dir"
    return 2
  fi
  return 0
}

# Bootstraps <plist> for <label> and polls launchctl print until state = running under one shared wait_s
# monotonic deadline, killing and reaping the launchctl process group to ESRCH on timeout (F5).
apply_bootstrap_and_wait_running() {
  local label="$1" plist="$2" wait_s="$3"
  node -e '
    const { spawn } = require("child_process");

    const [launchctl, domain, target, plist, waitSStr] = process.argv.slice(1);
    const endNs = process.hrtime.bigint() + BigInt(waitSStr) * 1_000_000_000n;
    const leftMs = () => Number(endNs - process.hrtime.bigint()) / 1e6;

    const killAndReapGroup = (pgid) => new Promise((resolve) => {
      if (!pgid) return resolve();
      const sendKill = () => {
        try { process.kill(-pgid, "SIGKILL"); } catch {}
        try { process.kill(pgid, "SIGKILL"); } catch {}
      };
      sendKill();
      const check = () => {
        try {
          process.kill(-pgid, 0);
          sendKill();
          setTimeout(check, 20);
        } catch {
          return resolve();
        }
      };
      setTimeout(check, 10);
    });

    const runLc = (args, captureOut) => new Promise((resolve) => {
      const ms = Math.floor(leftMs());
      if (ms <= 0) return resolve({ timedOut: true, status: null, stdout: "" });

      let timedOut = false;
      let stdout = "";
      const child = spawn(launchctl, args, {
        detached: true,
        stdio: captureOut ? ["ignore", "pipe", "ignore"] : "ignore",
      });
      if (captureOut && child.stdout) {
        child.stdout.on("data", (d) => { stdout += d.toString("utf8"); });
      }
      const timer = setTimeout(() => {
        timedOut = true;
        if (child.pid) {
          try { process.kill(-child.pid, "SIGKILL"); } catch {}
          try { child.kill("SIGKILL"); } catch {}
        }
      }, ms);

      const finish = async (status, signal) => {
        clearTimeout(timer);
        const late = timedOut || signal === "SIGKILL" || leftMs() <= 0;
        if (timedOut || signal === "SIGKILL") {
          await killAndReapGroup(child.pid);
        }
        resolve({ timedOut: late, status, stdout });
      };

      child.on("error", () => finish(null, null));
      child.on("close", (code, signal) => finish(code, signal));
    });

    const sleep = (ms) => new Promise((resolve) => (ms <= 0 ? resolve() : setTimeout(resolve, ms)));

    async function main() {
      const b = await runLc(["bootstrap", domain, plist], false);
      if (b.timedOut) {
        process.stderr.write(`rollback error: launchctl bootstrap ${target} timed out after ${waitSStr}s\n`);
        process.exit(1);
      }
      if (b.status !== 0) {
        process.stderr.write(`rollback error: launchctl bootstrap ${target} failed (exit ${b.status})\n`);
        process.exit(1);
      }
      for (;;) {
        if (leftMs() <= 0) break;
        const r = await runLc(["print", target], true);
        if (!r.timedOut && r.status === 0 && /state = running/.test(r.stdout || "") && leftMs() > 0) {
          process.exit(0);
        }
        const rem = leftMs();
        if (rem <= 50) break;
        await sleep(Math.min(1000, Math.floor(rem - 50)));
      }
      process.stderr.write(`rollback error: ${target} did not reach state = running within ${waitSStr}s\n`);
      process.exit(1);
    }

    main();
  ' "$LAUNCHCTL" "$DOMAIN" "$DOMAIN/$label" "$plist" "$wait_s"
}

apply_post_bootout_steps() {
  local wait_s="$1"
  local tf h real_launchctl wrap_dir boot_meta_file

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

  # 11. Run install.sh live inside one supervised detached process group (F3, F13):
  #     - $wrap_dir/launchctl execs $APPLY_REAL_LAUNCHCTL directly for all non-bootstrap subcommands
  #     - for bootstrap, delegates to a small Node wrapper that spawns realLaunchctl WITHOUT detached:true
  #       so every descendant stays in install.sh's process group, records bootMonoNs (F5) and pre/post
  #       timestamps (F6), and bounds bootstrap with wait_s
  #     - on any non-zero exit or SIGTERM/SIGINT/SIGHUP, the supervisor SIGKILLs -child.pid and polls
  #       process.kill(-child.pid, 0) until ESRCH before returning so no stalled child outlives the call
  APPLY_NEW_JOB_TOUCHED=1
  real_launchctl="$(command -v "$LAUNCHCTL")" || return 1
  wrap_dir="$APPLY_WORK_DIR/lc-wrap"
  boot_meta_file="$APPLY_WORK_DIR/bootstrap-meta.json"
  mkdir -p "$wrap_dir" || return 1
  rm -f "$boot_meta_file" || return 1

  cat <<'HELPER' > "$wrap_dir/bootstrap-helper.mjs" || return 1
import fs from "node:fs";
import { spawn } from "node:child_process";

const realLaunchctl = process.env.APPLY_REAL_LAUNCHCTL;
const metaFile = process.env.APPLY_BOOT_META_FILE;
const stateFile = process.env.APPLY_STATE_FILE || "";
const lockFile = process.env.APPLY_LOCK_FILE || "";
const waitMs = Number(process.env.APPLY_WAIT_S || "90") * 1000;
const args = process.argv.slice(2);

const statNs = (p) => {
  if (!p) return 0n;
  try { return fs.statSync(p, { bigint: true }).mtimeNs; } catch { return 0n; }
};

const fsNowNs = (marker) => {
  fs.writeFileSync(marker, "");
  const ns = fs.statSync(marker, { bigint: true }).mtimeNs;
  fs.unlinkSync(marker);
  return ns;
};

const bootMonoNs = process.hrtime.bigint();
const preStateNs = statNs(stateFile);
const preLockNs = statNs(lockFile);
const markBeforeNs = fsNowNs(`${metaFile}.pre.${process.pid}`);

// Keep realLaunchctl in install.sh's process group (no detached: true) so supervision kills all descendants.
const child = spawn(realLaunchctl, args, { stdio: "inherit" });
let timedOut = false;
const timer = setTimeout(() => {
  timedOut = true;
  try { child.kill("SIGKILL"); } catch {}
}, waitMs);

for (const sig of ["SIGTERM", "SIGINT", "SIGHUP"]) {
  process.on(sig, () => {
    clearTimeout(timer);
    try { child.kill("SIGKILL"); } catch {}
  });
}

child.on("error", () => {
  clearTimeout(timer);
  process.exit(1);
});

child.on("close", (code, signal) => {
  clearTimeout(timer);
  if (!timedOut && code === 0) {
    const markAfterNs = fsNowNs(`${metaFile}.post.${process.pid}`);
    const payload = {
      bootMonoNs: String(bootMonoNs),
      markBeforeNs: String(markBeforeNs),
      markAfterNs: String(markAfterNs),
      preStateNs: String(preStateNs),
      preLockNs: String(preLockNs),
    };
    fs.writeFileSync(metaFile, JSON.stringify(payload));
  }
  if (timedOut || signal) process.exit(128);
  process.exit(code == null ? 1 : code);
});
HELPER

  cat <<'WRAP' > "$wrap_dir/launchctl" || return 1
#!/usr/bin/env bash
if [ "${1:-}" = "bootstrap" ] && [ -n "${APPLY_BOOT_META_FILE:-}" ]; then
  exec node "$APPLY_BOOT_HELPER" "$@"
fi
exec "$APPLY_REAL_LAUNCHCTL" "$@"
WRAP
  chmod 755 "$wrap_dir/launchctl" || return 1

  CF_DISPATCHER_WAIT_S="$wait_s" \
    APPLY_REAL_LAUNCHCTL="$real_launchctl" \
    APPLY_BOOT_HELPER="$wrap_dir/bootstrap-helper.mjs" \
    APPLY_BOOT_META_FILE="$boot_meta_file" \
    APPLY_STATE_FILE="$NEWD/state.json" \
    APPLY_LOCK_FILE="$NEWD/dispatcher.lock" \
    APPLY_WAIT_S="$wait_s" \
    PATH="$wrap_dir:$PATH" \
    apply_run_interruptible node -e '
      const { spawn } = require("child_process");
      const [installSh] = process.argv.slice(1);
      let aborted = false;

      const child = spawn("bash", [installSh, "live"], { detached: true, stdio: "inherit" });

      const killAndReapGroup = (pgid) => new Promise((resolve) => {
        if (!pgid) return resolve();
        const sendKill = () => {
          try { process.kill(-pgid, "SIGKILL"); } catch {}
          try { process.kill(pgid, "SIGKILL"); } catch {}
        };
        sendKill();
        const check = () => {
          try {
            process.kill(-pgid, 0);
            sendKill();
            setTimeout(check, 20);
          } catch {
            return resolve();
          }
        };
        setTimeout(check, 10);
      });

      const onAbort = () => {
        aborted = true;
        if (child.pid) {
          try { process.kill(-child.pid, "SIGKILL"); } catch {}
          try { child.kill("SIGKILL"); } catch {}
        }
      };
      process.on("SIGTERM", onAbort);
      process.on("SIGINT", onAbort);
      process.on("SIGHUP", onAbort);

      child.on("error", () => process.exit(1));
      child.on("close", async (code, signal) => {
        if (aborted || signal || code !== 0) {
          await killAndReapGroup(child.pid);
          process.exit(aborted ? 143 : (signal ? 128 : (code == null ? 1 : code)));
        }
        process.exit(0);
      });
    ' "$NEWD/install.sh" || return 1

  if [ ! -s "$boot_meta_file" ]; then
    echo "apply failed: install.sh live did not complete launchctl bootstrap" >&2
    return 1
  fi

  # Refresh written hashes to include post-live config.json and the rendered LaunchAgents plist (F10).
  apply_record_written_hashes "$APPLY_BACKUP_DIR" || return 1

  # 12. Wait until the new job is running and NEWD/state.json mtime advanced after bootstrap,
  #     sharing the exact monotonic deadline started at bootstrap (F5, F6).
  apply_wait_job_running "$NEW_LABEL" "$NEWD/state.json" "$boot_meta_file" "$wait_s" "$NEWD/dispatcher.lock" || return 1
}

apply_write_lock_pid() {
  local lock_dir="$1"
  local tmp="$lock_dir/.pid.$$"
  if printf '%s\n' "$$" > "$tmp" && mv "$tmp" "$lock_dir/pid"; then
    return 0
  fi
  rm -f "$tmp" 2>/dev/null || true
  return 1
}

# Serializes concurrent apply invocations for the same dispatcher regardless of TMPDIR (F1).
apply_acquire_lock() {
  local key lock_dir recover_dir holder_pid="" acquired=0
  key="$(node -e '
    const fs = require("fs");
    const path = require("path");
    const crypto = require("crypto");
    const canonParent = (p) => {
      const abs = path.resolve(p);
      const dir = path.dirname(abs);
      const base = path.basename(abs);
      let realDir = dir;
      try { realDir = fs.realpathSync(dir); } catch {}
      return path.join(realDir, base);
    };
    const [oldd, cfSupport, domain] = process.argv.slice(1);
    const id = [canonParent(oldd), canonParent(cfSupport), domain].join("\0");
    process.stdout.write(crypto.createHash("sha256").update(id).digest("hex").slice(0, 24));
  ' "$OLDD" "$CF_SUPPORT" "$DOMAIN")" || return 1
  lock_dir="/tmp/remove-openbot-apply-${key}.lock"
  recover_dir="${lock_dir}.recover"

  if mkdir "$lock_dir" 2>/dev/null; then
    if apply_write_lock_pid "$lock_dir"; then
      APPLY_LOCK_DIR="$lock_dir"
      return 0
    fi
    rm -rf "$lock_dir" 2>/dev/null || true
    return 1
  fi

  # Serialize stale-lock recovery with an atomic .recover mutex.
  if mkdir "$recover_dir" 2>/dev/null; then
    if [ ! -f "$lock_dir/pid" ]; then
      sleep 0.1
    fi
    holder_pid="$(tr -d '[:space:]' < "$lock_dir/pid" 2>/dev/null || true)"
    if [[ "$holder_pid" =~ ^[1-9][0-9]*$ ]] && ! kill -0 "$holder_pid" 2>/dev/null; then
      rm -rf "$lock_dir" 2>/dev/null || true
      if mkdir "$lock_dir" 2>/dev/null; then
        if apply_write_lock_pid "$lock_dir"; then
          APPLY_LOCK_DIR="$lock_dir"
          acquired=1
        else
          rm -rf "$lock_dir" 2>/dev/null || true
        fi
      fi
    fi
    rmdir "$recover_dir" 2>/dev/null || true
    if [ "$acquired" -eq 1 ]; then
      return 0
    fi
  fi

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
    if [ "$holder" = "$$" ]; then
      rm -rf "$APPLY_LOCK_DIR" 2>/dev/null || true
    fi
  fi
}

apply_on_signal() {
  trap '' INT TERM HUP
  if [ "${APPLY_IN_ROLLBACK:-0}" = "1" ]; then
    return 0
  fi
  if [ -n "${APPLY_CHILD_PID:-}" ]; then
    # Signal the active Node wait child so it kills and reaps its launchctl process group before exiting (F3).
    kill -TERM "$APPLY_CHILD_PID" 2>/dev/null || true
    wait "$APPLY_CHILD_PID" 2>/dev/null || true
    APPLY_CHILD_PID=""
  fi
  if [ "${APPLY_PAST_BOOTOUT:-0}" = "1" ]; then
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
  local wait_s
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
  if ! apply_launchctl_stop_wait "bootout-wait" "$OLD_LABEL" "$OLDD/dispatcher.lock" "$wait_s" "1"; then
    # Any non-zero bootout or timeout enters the single rollback attempt (F2).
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
