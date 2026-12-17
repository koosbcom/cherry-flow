#!/usr/bin/env bash
# Lists the Node dispatcher's tests, one "file :: title" line per test() call, so the Swift port can count what is left.
# Usage: scripts/list-node-tests.sh <folder with *.test.mjs>. Reads the files only.
# Tests whose title starts with "PI-34" stay out of the port: their lines start with "# PI-34 :: ".
# A title written as a template literal (a test made in a loop) is printed once, as written.
set -euo pipefail
dir="${1:?usage: list-node-tests.sh <folder with *.test.mjs>}"
[ -d "$dir" ] || { echo "No such folder: $dir" >&2; exit 2; }
shopt -s nullglob
files=("$dir"/*.test.mjs)
[ ${#files[@]} -gt 0 ] || { echo "No *.test.mjs in $dir" >&2; exit 2; }
for f in "${files[@]}"; do
  FILE="$(basename "$f")" perl -ne '
    next unless /^\s*test\(\s*("((?:[^"\\]|\\.)*)"|\x27((?:[^\x27\\]|\\.)*)\x27|`((?:[^`\\]|\\.)*)`)/;
    my $t = defined $2 ? $2 : defined $3 ? $3 : $4;
    $t =~ s/\\(.)/$1/g;
    my $line = "$ENV{FILE} :: $t";
    print(($t =~ /^PI-34\b/ ? "# PI-34 :: " : ""), $line, "\n");
  ' "$f"
done
