#!/usr/bin/env bash
# Runs the test-link kit's tests: every *_test.py and *_test.mjs, one process per file, from the file's own folder.
# Usage: scripts/test-link-tests.sh [folder...]   (default: kits/test-link, plus samples/test-link-app when it exists)
# One process per file because the kit has no __init__.py and two folders hold a handler.py each.
# Exits 1 when a file fails, a file runs 0 tests, or no test file is found. Needs python3 and node; no AWS account.
set -uo pipefail
# Leave no __pycache__ behind in the kit folders.
export PYTHONDONTWRITEBYTECODE=1

repo="$(cd "$(dirname "$0")/.." && pwd)"
defaults=0
folders=()
if [ "$#" -eq 0 ]; then
  defaults=1
  folders+=("$repo/kits/test-link")
  [ -d "$repo/samples/test-link-app" ] && folders+=("$repo/samples/test-link-app")
else
  for arg in "$@"; do
    if [ ! -d "$arg" ]; then
      echo "FAIL $arg is not a folder" >&2
      exit 1
    fi
    folders+=("$(cd "$arg" && pwd)")
  done
fi

failed=0
files=0

work="$(mktemp -d)" || exit 1
trap 'rm -rf "$work"' EXIT

# node --test reports a file that declares no test as one test named after the file, so the TAP total cannot tell
# "no tests" from "one test". This reporter sums the test:summary events that the file's own run emits (they carry
# data.file); a file with no test, or one that fails to load, emits none and counts 0.
cat > "$work/count-reporter.mjs" <<'EOF'
export default async function* countReporter(source) {
  let count = 0;
  for await (const event of source) {
    if (event.type === 'test:summary' && event.data.file) count += event.data.counts.tests;
  }
  yield `${count}\n`;
}
EOF

# Prints the path relative to the repo when it is inside it.
show() {
  case "$1" in
    "$repo"/*) printf '%s' "${1#"$repo"/}" ;;
    *) printf '%s' "$1" ;;
  esac
}

run_one() {
  local file="$1" dir base out status count
  dir="$(dirname "$file")"
  base="$(basename "$file")"
  case "$base" in
    *_test.py)
      out="$(cd "$dir" && python3 -m unittest -v "${base%.py}" 2>&1)"
      status=$?
      count="$(printf '%s\n' "$out" | sed -n 's/^Ran \([0-9][0-9]*\) tests\{0,1\} in .*/\1/p' | tail -n 1)"
      ;;
    *_test.mjs)
      rm -f "$work/count"
      out="$(cd "$dir" && node --test --test-reporter=tap --test-reporter-destination=stdout \
        --test-reporter="$work/count-reporter.mjs" --test-reporter-destination="$work/count" "./$base" 2>&1)"
      status=$?
      count="$(tr -dc '0-9' < "$work/count" 2>/dev/null)"
      ;;
  esac
  printf '%s\n' "$out"
  count="${count:-0}"
  echo "RAN $(show "$file") $count tests"
  if [ "$count" -eq 0 ]; then
    echo "FAIL $(show "$file") ran 0 tests"
    failed=1
  elif [ "$status" -ne 0 ]; then
    echo "FAIL $(show "$file") exited with $status"
    failed=1
  fi
}

for folder in "${folders[@]}"; do
  # A folder find cannot read could hide tests, so a find error fails the run instead of being skipped.
  if ! find "$folder" -type d -name node_modules -prune -o -type f \( -name '*_test.py' -o -name '*_test.mjs' \) \
      -print0 > "$work/found"; then
    echo "FAIL could not list every test file under $(show "$folder")"
    failed=1
  fi
  while IFS= read -r -d '' file; do
    files=$((files + 1))
    run_one "$file"
  done < <(sort -z "$work/found")
done

if [ "$files" -eq 0 ]; then
  echo "FAIL no *_test.py or *_test.mjs file under: ${folders[*]}"
  failed=1
fi

if [ "$defaults" -eq 1 ]; then
  templates=()
  for t in "$repo"/kits/test-link/shared-*.json; do
    [ -f "$t" ] && templates+=("$t")
  done
  [ -f "$repo/samples/test-link-app/infra/template.json" ] && templates+=("$repo/samples/test-link-app/infra/template.json")
  if [ "${#templates[@]}" -gt 0 ]; then
    if python3 "$repo/kits/test-link/tools/cfn_check.py" "${templates[@]}"; then
      echo "CHECKED ${#templates[@]} template(s)"
    else
      echo "FAIL cfn_check.py"
      failed=1
    fi
  fi
fi

if [ "$failed" -ne 0 ]; then
  echo "test-link tests: FAILED"
  exit 1
fi
echo "test-link tests: OK ($files files)"
