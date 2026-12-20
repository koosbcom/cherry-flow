#!/usr/bin/env bash
# Run on the Mac: bash ~/OpenBot/scripts/dispatcher/install.sh [check|dry|live|stop]
set -euo pipefail
D="$HOME/OpenBot/scripts/dispatcher"; cd "$D"
PL="$HOME/Library/LaunchAgents/com.__USER__.openbot-dispatcher.plist"
NODE="$(command -v node)"
step="${1:-check}"

check() {
  echo "== node: $($NODE -v)"; [[ "$($NODE -p 'process.versions.node.split(".")[0]')" -ge 22 ]] || { echo "need Node 22+"; exit 1; }
  echo "== gh:"; gh auth status 2>&1 | grep -E 'Logged in|account' | head -2
  echo "== keychain:"; for a in trello-key trello-token; do
    security find-generic-password -s openbot-dispatcher -a "$a" >/dev/null 2>&1 && echo "  $a ok" || echo "  $a MISSING"; done
  echo "== T3 projects (copy the example one into config.json t3Project):"; "$NODE" "$HOME/t3-tots/t3ctl" projects | grep -i -E 'example' || true
  echo "== T3 models (copy a codex model into config.json verifier.model):"; "$NODE" "$HOME/t3-tots/t3ctl" models | grep -i codex || true
  echo "== tests:"; "$NODE" --test test/*.test.mjs 2>&1 | grep -E '^# (pass|fail)'
}
case "$step" in
  check) check ;;
  dry)   "$NODE" -e 'const f="config.json",c=JSON.parse(require("fs").readFileSync(f));c.dryRun=true;require("fs").writeFileSync(f,JSON.stringify(c,null,2))'
         "$NODE" dispatcher.mjs --once ;;
  live)  "$NODE" -e 'const f="config.json",c=JSON.parse(require("fs").readFileSync(f));c.dryRun=false;require("fs").writeFileSync(f,JSON.stringify(c,null,2))'
         sed -e "s#__NODE__#$NODE#" -e "s#__PATH__#$(dirname "$NODE"):/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin#" com.__USER__.openbot-dispatcher.plist > "$PL"
         launchctl bootout "gui/$(id -u)" "$PL" 2>/dev/null || true
         launchctl bootstrap "gui/$(id -u)" "$PL"; echo "dispatcher running; log: tail -f $D/events.jsonl" ;;
  stop)  launchctl bootout "gui/$(id -u)" "$PL" && echo stopped ;;
  *) echo "usage: install.sh check|dry|live|stop"; exit 1 ;;
esac
