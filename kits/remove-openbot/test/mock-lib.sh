# Shared helpers for remove-openbot mock steps. Sourced by test/mock-steps/*.sh.
set -euo pipefail

KIT="${KIT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
MOCK_FAKE_BIN="$KIT/test/fake-bin"
ORIG_PATH="${ORIG_PATH:-$PATH}"
MOCK_ROOT="${MOCK_ROOT:-}"

cleanup_tree() {
  if [ -n "${FAKE_LAUNCHCTL_DIR:-}" ] && [ -d "$FAKE_LAUNCHCTL_DIR" ]; then
    local pid
    if [ -f "$FAKE_LAUNCHCTL_DIR/pids" ]; then
      while IFS= read -r pid; do
        [ -n "$pid" ] || continue
        kill -TERM "$pid" 2>/dev/null || true
      done < "$FAKE_LAUNCHCTL_DIR/pids"
      sleep 0.1
      while IFS= read -r pid; do
        [ -n "$pid" ] || continue
        kill -KILL "$pid" 2>/dev/null || true
      done < "$FAKE_LAUNCHCTL_DIR/pids"
    fi
  fi
  if [ -n "${MOCK_ROOT:-}" ] && [ -d "$MOCK_ROOT" ]; then
    rm -rf "$MOCK_ROOT"
  fi
  MOCK_ROOT=""
}

new_tree() {
  cleanup_tree
  unset FAKE_OTHER_VOLUME FAKE_SLOW_BOOTOUT FAKE_NEVER_RUNS FAKE_NO_GUI

  MOCK_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/cf remove-openbot mock.XXXXXX")"
  trap cleanup_tree EXIT

  export HOME="$MOCK_ROOT/fake home"
  export DISPATCHER="$HOME/OpenBot/scripts/dispatcher"
  export OLDD="$DISPATCHER"
  export OPENBOT_SCRIPTS="$HOME/OpenBot/scripts"
  export CF_SUPPORT="$HOME/Library/Application Support/Cherry Flow"
  export NEWD="$CF_SUPPORT/dispatcher"
  export LAUNCH_AGENTS="$HOME/Library/LaunchAgents"
  export LAUNCHCTL="$MOCK_FAKE_BIN/launchctl"
  export STAT="$MOCK_FAKE_BIN/stat"
  export OLD_LABEL="com.__USER__.openbot-dispatcher"
  export NEW_LABEL="com.__USER__.cherry-flow-dispatcher"
  export FAKE_LAUNCHCTL_DIR="$MOCK_ROOT/fake-launchctl"
  export FAKE_LAUNCHCTL_LOG="$FAKE_LAUNCHCTL_DIR/log"
  export PATH="$MOCK_FAKE_BIN:$ORIG_PATH"

  mkdir -p "$DISPATCHER" "$OPENBOT_SCRIPTS" "$CF_SUPPORT" "$LAUNCH_AGENTS" "$FAKE_LAUNCHCTL_DIR"
  cp -R "$KIT/fixtures/dispatcher/." "$DISPATCHER/"
  cp -R "$KIT/fixtures/scripts/." "$OPENBOT_SCRIPTS/"
}

start_old_job() {
  local node_bin plist
  node_bin="$(command -v node)"
  plist="$LAUNCH_AGENTS/$OLD_LABEL.plist"
  node -e '
    const fs = require("fs");
    const [tpl, out, nodeBin, pathEnv, oldDir] = process.argv.slice(1);
    const esc = (s) => s.replace(/&/g,"&amp;").replace(/</g,"&lt;").replace(/>/g,"&gt;");
    let xml = fs.readFileSync(tpl, "utf8");
    xml = xml.split("__NODE__").join(esc(nodeBin));
    xml = xml.split("__PATH__").join(esc(pathEnv));
    xml = xml.split("/Users/__USER__/OpenBot/scripts/dispatcher").join(esc(oldDir));
    fs.writeFileSync(out, xml);
  ' "$DISPATCHER/$OLD_LABEL.plist" "$plist" "$node_bin" "$PATH" "$DISPATCHER"
  "$LAUNCHCTL" bootstrap "gui/$(id -u)" "$plist"
  if [ "${FAKE_NEVER_RUNS:-0}" != "1" ]; then
    local i=0
    while [ "$i" -lt 30 ] && { [ ! -f "$DISPATCHER/dispatcher.lock" ] || [ ! -f "$DISPATCHER/events.jsonl" ]; }; do
      sleep 0.1
      i=$((i + 1))
    done
  fi
}

_write_manifest() {
  local out_file="$1"
  node -e '
    const fs = require("fs");
    const path = require("path");
    const crypto = require("crypto");

    const [outFile, oldd, newd, scripts, agents, cfSupport] = process.argv.slice(1);
    const IGNORE_FILES = new Set(["events.jsonl", "state.json", "dispatcher.lock"]);
    const IGNORE_DIRS = [
      path.join(cfSupport, "backups"),
      path.join(cfSupport, "slots"),
    ];
    const lines = [];

    const isIgnoredDir = (full) => IGNORE_DIRS.some((d) => full === d || full.startsWith(d + path.sep));

    function walk(tag, root, skipTopEntry) {
      if (!fs.existsSync(root)) {
        try {
          const target = fs.readlinkSync(root);
          lines.push(`${tag}: SYMLINK -> ${target}`);
          return;
        } catch {
          lines.push(`${tag}: ABSENT`);
          return;
        }
      }
      const rootSt = fs.lstatSync(root);
      if (rootSt.isSymbolicLink()) {
        lines.push(`${tag}: SYMLINK -> ${fs.readlinkSync(root)}`);
        return;
      }
      lines.push(`${tag}: DIR`);
      function rec(dir, relBase) {
        const names = fs.readdirSync(dir).sort();
        for (const name of names) {
          if (relBase === "" && skipTopEntry && name === skipTopEntry) continue;
          const full = path.join(dir, name);
          if (isIgnoredDir(full)) continue;
          const rel = relBase ? `${relBase}/${name}` : name;
          if ((tag === "OLDD" || tag === "NEWD") && relBase === "" && IGNORE_FILES.has(name)) continue;
          const st = fs.lstatSync(full);
          if (st.isSymbolicLink()) {
            lines.push(`${tag}/${rel}: SYMLINK -> ${fs.readlinkSync(full)}`);
          } else if (st.isDirectory()) {
            lines.push(`${tag}/${rel}: DIR`);
            rec(full, rel);
          } else {
            const hash = crypto.createHash("sha256").update(fs.readFileSync(full)).digest("hex");
            lines.push(`${tag}/${rel}: FILE ${(st.mode & 0o777).toString(8)} ${hash}`);
          }
        }
      }
      rec(root, "");
    }

    walk("OLDD", oldd, null);
    walk("NEWD", newd, null);
    walk("OPENBOT_SCRIPTS", scripts, "dispatcher");
    walk("LAUNCH_AGENTS", agents, null);
    fs.writeFileSync(outFile, lines.join("\n") + "\n");
  ' "$out_file" "$DISPATCHER" "$NEWD" "$OPENBOT_SCRIPTS" "$LAUNCH_AGENTS" "$CF_SUPPORT"
}

snapshot() {
  local name="${1:-default}"
  _write_manifest "$MOCK_ROOT/snapshot-${name}.txt"
}

same_as_snapshot() {
  local name="${1:-default}"
  local before="$MOCK_ROOT/snapshot-${name}.txt"
  local after="$MOCK_ROOT/snapshot-${name}.now.txt"
  if [ ! -f "$before" ]; then
    echo "FAIL: snapshot '$name' does not exist" >&2
    return 1
  fi
  _write_manifest "$after"
  if ! diff -u "$before" "$after" >&2; then
    echo "FAIL: tree changed compared to snapshot '$name'" >&2
    return 1
  fi
}

assert_eq() {
  local actual="$1" expected="$2" msg="${3:-assert_eq failed}"
  if [ "$actual" != "$expected" ]; then
    printf 'FAIL: %s\n  expected: %q\n  actual:   %q\n' "$msg" "$expected" "$actual" >&2
    return 1
  fi
}

assert_contains() {
  local haystack="$1" needle="$2" msg="${3:-expected substring missing}"
  case "$haystack" in
    *"$needle"*) return 0 ;;
    *)
      printf 'FAIL: %s\n  missing: %q\n  in:      %q\n' "$msg" "$needle" "$haystack" >&2
      return 1
      ;;
  esac
}

step_ok() {
  echo "ok: ${1:-step}"
}
