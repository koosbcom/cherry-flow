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
      out="$(cd "$dir" && node --test --test-reporter=tap "./$base" 2>&1)"
      status=$?
      count="$(printf '%s\n' "$out" | sed -n 's/^# tests \([0-9][0-9]*\)$/\1/p' | tail -n 1)"
      # A file that declares no test (or fails to load) shows up as one top-level result named after the file.
      if printf '%s\n' "$out" | grep -Eq "^(not )?ok [0-9]+ - (\./)?${base//./\\.}\$"; then
        count=0
      fi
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
  while IFS= read -r -d '' file; do
    files=$((files + 1))
    run_one "$file"
  done < <(find "$folder" -type d -name node_modules -prune -o -type f \( -name '*_test.py' -o -name '*_test.mjs' \) -print0 | sort -z)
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
