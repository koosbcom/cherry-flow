#!/usr/bin/env bash
# Step 8 (2026-12-11): builds a local, code-only graphify graph for one card worktree. No model calls, no network, no query log.
# Usage: graphify-card.sh <worktree>. Exit 3 when graphify is missing or not the pinned version (the builder then reports
# BLOCKED access). On success it writes graphify-out/.cherry-graphify.json, which the dispatcher looks for.
set -uo pipefail
wt="${1:?usage: graphify-card.sh <worktree>}"
cfg="$HOME/OpenBot/scripts/dispatcher/config.json"
pin="$(node -e 'try{const c=require(process.argv[1]);process.stdout.write((c.graphify&&c.graphify.version)||"")}catch{}' "$cfg" 2>/dev/null)"
pin="${pin:-${GRAPHIFY_PIN:-0.9.129}}"
[ -d "$wt" ] || { echo "No worktree at $wt"; exit 2; }
command -v graphify >/dev/null 2>&1 || { echo "graphify missing. Install: uv tool install \"graphifyy[terraform]==$pin\""; exit 3; }
have="$( (graphify --version 2>/dev/null; uv tool list 2>/dev/null | grep -i '^graphifyy') | grep -Eo '[0-9]+\.[0-9]+\.[0-9]+' | head -1)"
[ "$have" = "$pin" ] || { echo "graphify ${have:-of unknown version} is not version $pin. Install: uv tool install --force \"graphifyy[terraform]==$pin\""; exit 3; }

# Keep graphify-out/ out of every diff: the clone's shared exclude file covers all its worktrees.
common="$(git -C "$wt" rev-parse --git-common-dir 2>/dev/null)" || { echo "$wt is not a git worktree"; exit 2; }
case "$common" in /*) ;; *) common="$wt/$common" ;; esac
mkdir -p "$common/info"
grep -qxF 'graphify-out/' "$common/info/exclude" 2>/dev/null || echo 'graphify-out/' >> "$common/info/exclude"

export GRAPHIFY_BACKEND=none GRAPHIFY_QUERY_LOG_DISABLE=1
start=$(date +%s)
cd "$wt" || exit 2
if [ -f graphify-out/graph.json ]; then graphify update .; else graphify extract . --code-only; fi
rc=$?
secs=$(( $(date +%s) - start ))
[ $rc -eq 0 ] && [ -f graphify-out/graph.json ] || { echo "graphify failed (exit $rc)"; exit 1; }
nodes="$(node -e 'try{const g=require(process.argv[1]);process.stdout.write(String((g.nodes||[]).length))}catch{process.stdout.write("null")}' "$PWD/graphify-out/graph.json")"
printf '{"version":"%s","seconds":%s,"nodes":%s,"at":"%s"}\n' "$pin" "$secs" "$nodes" "$(date -u +%FT%TZ)" > graphify-out/.cherry-graphify.json
echo "graphify $pin: $nodes nodes in ${secs}s"
