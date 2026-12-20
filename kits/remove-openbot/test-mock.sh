#!/usr/bin/env bash
# Runs every mock step under test/mock-steps/*.sh in order, each in its own subshell.
set -euo pipefail

KIT="$(cd "$(dirname "$0")" && pwd)"
export KIT

steps=()
for s in "$KIT"/test/mock-steps/*.sh; do
  [ -e "$s" ] || continue
  steps+=("$s")
done

if [ "${#steps[@]}" -eq 0 ]; then
  echo "no mock steps found in $KIT/test/mock-steps" >&2
  exit 1
fi

for s in "${steps[@]}"; do
  name="$(basename "$s")"
  echo "== step: $name =="
  ( bash "$s" )
done

echo "all steps passed"
