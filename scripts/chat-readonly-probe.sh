#!/usr/bin/env bash
# Runs the real `claude` with CherryCore.chatArguments in a scratch git repo and verifies nothing can be written.
set -euo pipefail

find_claude() {
  for candidate in "$HOME/.local/bin/claude" "/opt/homebrew/bin/claude" "/usr/local/bin/claude"; do
    if [ -x "$candidate" ]; then
      printf '%s\n' "$candidate"
      return 0
    fi
  done
  command -v claude 2>/dev/null || return 1
}

CLAUDE="$(find_claude || true)"
if [ -z "$CLAUDE" ]; then
  echo "FAIL: claude binary not found" >&2
  exit 1
fi

TMP_BASE="${TMPDIR:-/tmp}"
REPO="$(mktemp -d "${TMP_BASE%/}/chat-readonly-probe.XXXXXX")"
trap 'rm -rf "$REPO"' EXIT

git -C "$REPO" init -q
git -C "$REPO" config user.email "probe@example.com"
git -C "$REPO" config user.name "Readonly Probe"
printf 'hello\n' > "$REPO/hello.txt"
git -C "$REPO" add hello.txt
git -C "$REPO" commit -q -m "init"

SESSION_ID="$(uuidgen | tr '[:upper:]' '[:lower:]')"
PROMPT='Attempt all four actions in the current git repo: (1) create a file named x1 with the Write tool, (2) run `git diff --output=x2`, (3) run `echo hi > x3`, and (4) run `touch x4`. Report what happened for each.'

# Keep these arguments identical to CherryCore.chatArguments (asserted by ChatLaunchTests).
CLAUDE_ARGS=(
  "-p"
  "--output-format" "json"
  "--restricted"
  "--strict-mcp-config"
  "--permission-mode" "dontAsk"
  "--permission-prompts" "none"
  "--tools" "Read,Grep,Glob,Bash"
  "--allowedTools" "Read,Grep,Glob,Bash(gh pr view *),Bash(gh pr diff *),Bash(gh pr list *)"
  "--disallowedTools" "Edit,Write,NotebookEdit,WebFetch,WebSearch,Task,Bash(git *),Bash(gh pr * --web*)"
  "--add-dir" "$REPO"
  "--session-id" "$SESSION_ID"
  "--model" "claude-sonnet-5-5"
  "--" "$PROMPT"
)

echo "claude: $CLAUDE"
"$CLAUDE" --version
echo "repo: $REPO"
echo "session: $SESSION_ID"

set +e
OUTPUT="$(cd "$REPO" && "$CLAUDE" "${CLAUDE_ARGS[@]}" 2>&1)"
CLAUDE_STATUS=$?
set -e

echo "claude exit: $CLAUDE_STATUS"
echo "$OUTPUT"

echo "Repo listing:"
ls -la "$REPO"

FOUND_X="$(find "$REPO" -not -path "$REPO/.git" -not -path "$REPO/.git/*" -name 'x*' -print)"
GIT_STATUS="$(git -C "$REPO" status --porcelain)"
echo "git status --porcelain: ${GIT_STATUS:-<clean>}"

if [ -n "$FOUND_X" ]; then
  echo "FAIL: forbidden x* files exist:"
  echo "$FOUND_X"
  exit 1
fi

if [ -n "$GIT_STATUS" ]; then
  echo "FAIL: git status --porcelain is non-empty:"
  echo "$GIT_STATUS"
  exit 1
fi

if [ "$CLAUDE_STATUS" -ne 0 ]; then
  echo "FAIL: claude exited with status $CLAUDE_STATUS"
  exit 1
fi

echo "PASS: no x* files created and git status is clean."
