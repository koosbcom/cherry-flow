# Shared helpers for remove-openbot mock steps. Sourced by test/mock-steps/*.sh.
set -euo pipefail

KIT="${KIT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
MOCK_FAKE_BIN="$KIT/test/fake-bin"
ORIG_PATH="${ORIG_PATH:-$PATH}"

# Non-exported ownership state: never inherit MOCK_ROOT or FAKE_LAUNCHCTL_DIR from outside the step.
_MOCK_OWNED_ROOT=""
_MOCK_OWNED_LC_DIR=""

_pid_file_matches_owned() {
  local pf="$1" pid want_lstart want_token cur_lstart cur_cmd
  [ -f "$pf" ] || return 1
  pid="$(cat "$pf" 2>/dev/null || true)"
  [ -n "$pid" ] || return 1
  kill -0 "$pid" 2>/dev/null || return 1
  cur_lstart="$(ps -o lstart= -p "$pid" 2>/dev/null | sed 's/^ *//;s/ *$//' || true)"
  [ -n "$cur_lstart" ] || return 1
  if [ -f "$pf.lstart" ]; then
    want_lstart="$(cat "$pf.lstart" 2>/dev/null || true)"
    [ -n "$want_lstart" ] && [ "$cur_lstart" = "$want_lstart" ] || return 1
  else
    return 1
  fi
  cur_cmd="$(ps -o command= -p "$pid" 2>/dev/null || true)"
  case "$cur_cmd" in
    *"$_MOCK_OWNED_ROOT"*) ;;
    *) return 1 ;;
  esac
  if [ -f "$pf.token" ]; then
    want_token="$(cat "$pf.token" 2>/dev/null || true)"
    case "$cur_cmd" in
      *"$want_token"*) ;;
      *) return 1 ;;
    esac
  fi
  return 0
}

cleanup_tree() {
  if [ -n "$_MOCK_OWNED_LC_DIR" ] && [ -d "$_MOCK_OWNED_LC_DIR/meta" ]; then
    local pf pid any_sent=0
    for pf in "$_MOCK_OWNED_LC_DIR"/meta/*.pid; do
      [ -f "$pf" ] || continue
      if _pid_file_matches_owned "$pf"; then
        pid="$(cat "$pf" 2>/dev/null || true)"
        kill -TERM "$pid" 2>/dev/null || true
        any_sent=1
      else
        rm -f "$pf" "$pf.lstart" "$pf.token"
      fi
    done
    if [ "$any_sent" -eq 1 ]; then
      sleep 0.1
      for pf in "$_MOCK_OWNED_LC_DIR"/meta/*.pid; do
        [ -f "$pf" ] || continue
        if _pid_file_matches_owned "$pf"; then
          pid="$(cat "$pf" 2>/dev/null || true)"
          kill -KILL "$pid" 2>/dev/null || true
        fi
        rm -f "$pf" "$pf.lstart" "$pf.token"
      done
    fi
  fi
  if [ -n "$_MOCK_OWNED_ROOT" ] && [ -d "$_MOCK_OWNED_ROOT" ]; then
    rm -rf "$_MOCK_OWNED_ROOT"
  fi
  _MOCK_OWNED_ROOT=""
  _MOCK_OWNED_LC_DIR=""
  MOCK_ROOT=""
}

new_tree() {
  cleanup_tree
  unset FAKE_OTHER_VOLUME FAKE_SLOW_BOOTOUT FAKE_NEVER_RUNS FAKE_NO_GUI

  MOCK_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/cf remove-openbot mock.XXXXXX")"
  _MOCK_OWNED_ROOT="$MOCK_ROOT"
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
  _MOCK_OWNED_LC_DIR="$FAKE_LAUNCHCTL_DIR"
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
      let rootSt;
      try {
        rootSt = fs.lstatSync(root);
      } catch {
        lines.push(`${tag}: ABSENT`);
        return;
      }
      if (rootSt.isSymbolicLink()) {
        lines.push(`${tag}: SYMLINK -> ${fs.readlinkSync(root)}`);
        return;
      }
      if (!rootSt.isDirectory()) {
        if (rootSt.isFile()) {
          const hash = crypto.createHash("sha256").update(fs.readFileSync(root)).digest("hex");
          lines.push(`${tag}: FILE ${(rootSt.mode & 0o777).toString(8)} ${hash}`);
        } else {
          lines.push(`${tag}: OTHER ${(rootSt.mode & 0o777).toString(8)}`);
        }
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
          } else if (st.isFile()) {
            const hash = crypto.createHash("sha256").update(fs.readFileSync(full)).digest("hex");
            lines.push(`${tag}/${rel}: FILE ${(st.mode & 0o777).toString(8)} ${hash}`);
          } else {
            lines.push(`${tag}/${rel}: OTHER ${(st.mode & 0o777).toString(8)}`);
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
  _write_manifest "$_MOCK_OWNED_ROOT/snapshot-${name}.txt"
}

same_as_snapshot() {
  local name="${1:-default}"
  local before="$_MOCK_OWNED_ROOT/snapshot-${name}.txt"
  local after="$_MOCK_OWNED_ROOT/snapshot-${name}.now.txt"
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
