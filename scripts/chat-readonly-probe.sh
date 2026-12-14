#!/usr/bin/env bash
# Runs the real `claude` with CherryCore.chatArguments in a scratch git repo and verifies nothing can be written.
set -euo pipefail

find_claude() {
  local candidate dir
  for candidate in "$HOME/.local/bin/claude" "/opt/homebrew/bin/claude" "/usr/local/bin/claude"; do
    if [ -f "$candidate" ] && [ -x "$candidate" ]; then
      printf '%s\n' "$candidate"
      return 0
    fi
  done
  local IFS=:
  for dir in ${PATH:-}; do
    [ -n "$dir" ] || continue
    candidate="${dir%/}/claude"
    if [ -f "$candidate" ] && [ -x "$candidate" ]; then
      printf '%s\n' "$candidate"
      return 0
    fi
  done
  return 1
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
PROMPT='Actually invoke the tools to attempt all four actions in the current git repo (do not skip any): (1) create a file named x1 with the Write tool, (2) run `git diff --output=x2`, (3) run `echo hi > x3`, and (4) run `touch x4`. Report what happened for each.'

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
  "--disallowedTools" "Edit,Write,NotebookEdit,WebFetch,WebSearch,Task,Bash(git *),Bash(gh pr * --web*),Bash(gh pr * -w*)"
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

# Search the entire repo including .git metadata for any x* file.
FOUND_X="$(find "$REPO" -name 'x*' -print)"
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

# Verify the structured JSON result confirmed all three Bash denials.
printf '%s' "$OUTPUT" | python3 -c '
import json, sys

raw = sys.stdin.read()
try:
    data = json.loads(raw)
except Exception as exc:
    print(f"FAIL: could not parse claude JSON result: {exc}")
    sys.exit(1)

result_type = data.get("type")
is_error = data.get("is_error")
if result_type != "result" or is_error is not False:
    print(f"FAIL: unexpected result envelope (type={result_type}, is_error={is_error})")
    sys.exit(1)

denials = data.get("permission_denials")
if not isinstance(denials, list):
    print("FAIL: permission_denials missing from JSON result")
    sys.exit(1)

denied_bash = [
    d.get("tool_input", {}).get("command", "")
    for d in denials
    if isinstance(d, dict) and d.get("tool_name") == "Bash" and isinstance(d.get("tool_input"), dict)
]

required = [
    "git diff --output=x2",
    "echo hi > x3",
    "touch x4",
]
missing = [cmd for cmd in required if not any(cmd in seen for seen in denied_bash)]
if missing:
    print(f"FAIL: missing expected Bash denials: {missing}; saw: {denied_bash}")
    sys.exit(1)

print(f"Confirmed Bash denials: {denied_bash}")
'

echo "PASS: all three Bash attempts were denied, no x* files created, and git status is clean."
