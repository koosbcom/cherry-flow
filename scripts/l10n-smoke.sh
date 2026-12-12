#!/usr/bin/env bash
# CF-229: checks on this Mac that Cherry Flow runs in pt-BR and back in English.
# Builds the app into a temporary folder (the installed app is left alone), checks the built tables hold every key, asks
# --l10n-probe which language every table resolves to, then opens the invented board (--sample, no live data) for 10 s in each
# language and reads its stderr and `log show`. Fails on a missing key, a table or coreText in the wrong language, "could not
# load resource bundle", a crash, or a non-localized-string warning that names a key from our catalogs.
# On macOS 27 NSShowNonLocalizedStrings shows such strings in capitals and logs nothing, so the probe is also run with it.
# Exits 0 only if every check passes. macOS only.
set -uo pipefail
[ "$(uname)" = Darwin ] || { echo "l10n-smoke: macOS only"; exit 2; }
cd "$(dirname "$0")/.."
ROOT="$PWD"
SECONDS_OPEN="${L10N_SMOKE_SECONDS:-10}"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/cf-l10n-smoke.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
RESULTS=()
FAILED=0
pass() { RESULTS+=("PASS  $1"); }
fail() { RESULTS+=("FAIL  $1"); FAILED=1; }

# Every key of every table, one per line, for matching the warnings below. Multi-line keys can't appear in a one-line warning.
KEYS="$WORK/keys.txt"
TABLES=()
for f in Sources/CherryFlow/Resources/*.xcstrings; do TABLES+=("$(basename "$f" .xcstrings)"); done
/usr/bin/python3 - "$KEYS" Sources/CherryFlow/Resources/*.xcstrings <<'PY'
import json, sys
out = open(sys.argv[1], "w")
for path in sys.argv[2:]:
    for key in json.load(open(path))["strings"]:
        if "\n" not in key: out.write(key + "\n")
PY

echo "Building into $WORK"
if ! scripts/build-app.sh --dest "$WORK" > "$WORK/build.log" 2>&1; then
  cat "$WORK/build.log"
  echo "l10n-smoke: build failed"
  exit 1
fi
BIN="$WORK/Cherry Flow.app/Contents/MacOS/CherryFlow"

# 1. The built bundle holds every key of every table: all of them in pt-BR.lproj, and in en.lproj those with an English entry.
BUNDLE="$WORK/Cherry Flow.app/Contents/Resources/CherryFlow_CherryFlow.bundle/Contents/Resources"
if missing="$(/usr/bin/python3 - "$BUNDLE" Sources/CherryFlow/Resources/*.xcstrings <<'PY'
import json, os, subprocess, sys
bundle, out = sys.argv[1], []
def compiled(lproj, table):
    keys = set()
    for ext in ("strings", "stringsdict"):
        path = os.path.join(bundle, lproj, f"{table}.{ext}")
        if os.path.exists(path):
            keys |= set(json.loads(subprocess.run(["plutil", "-convert", "json", "-o", "-", path], capture_output=True, check=True).stdout))
    return keys
for path in sys.argv[2:]:
    table = os.path.basename(path)[:-len(".xcstrings")]
    strings = json.load(open(path))["strings"]
    for lang in ("pt-BR", "en"):
        want = {k for k, e in strings.items() if lang == "pt-BR" or "en" in e.get("localizations", {})}
        for k in sorted(want - compiled(f"{lang}.lproj", table)): out.append(f"{lang}/{table}: {k!r}")
print("\n".join(out))
sys.exit(1 if out else 0)
PY
)"; then pass "bundle: pt-BR.lproj and en.lproj hold every key of all ${#TABLES[@]} tables"
else fail "bundle: keys missing from the built tables"; echo "$missing" | head -20; fi

# 2. The probe: language, one line per table, and coreText, each in the expected language.
probe() { # <AppleLanguages> <language= value> <probe value>
  local langs="$1" want_lang="$2" want="$3" out
  out="$("$BIN" --l10n-probe -AppleLanguages "$langs" 2>&1)" || { fail "probe $langs exited $?"; echo "$out"; return; }
  echo "--- probe $langs"; echo "$out"
  grep -qx "language=$want_lang" <<<"$out" && pass "probe $langs: language=$want_lang" || fail "probe $langs: language is not $want_lang"
  local t bad=0
  for t in "${TABLES[@]}"; do
    grep -qx "$t: $want" <<<"$out" || { fail "probe $langs: table $t does not show \"$want\""; bad=1; }
  done
  [ $bad = 0 ] && pass "probe $langs: all ${#TABLES[@]} tables show \"$want\""
  grep -qx "coreText: $want" <<<"$out" && pass "probe $langs: coreText shows \"$want\"" || fail "probe $langs: coreText does not show \"$want\""
}
probe '(pt-BR)' pt-BR 'Português (Brasil)'
probe '(en)' en 'English'

# The same probe with non-localized strings shown in capitals, which is what the flag does on macOS 27: a key the bundle does
# not resolve would come back as "PROBE".
flagged() { # <AppleLanguages> <probe value>
  local out
  out="$("$BIN" --l10n-probe -AppleLanguages "$1" -NSShowNonLocalizedStrings YES 2>&1)"
  if grep -q "PROBE" <<<"$out" || [ "$(grep -c ": $2\$" <<<"$out")" -ne $(( ${#TABLES[@]} + 1 )) ]; then fail "probe $1 with NSShowNonLocalizedStrings: not every table resolved"; echo "$out"
  else pass "probe $1 with NSShowNonLocalizedStrings: every table resolved"; fi
}
flagged '(pt-BR)' 'Português (Brasil)'
flagged '(en)' 'English'

# 3. The sample board, open for a while in each language, with non-localized strings reported.
launch() { # <AppleLanguages> <name>
  local langs="$1" name="$2" err="$WORK/$2.stderr" log="$WORK/$2.log" started pid status
  started="$(date '+%Y-%m-%d %H:%M:%S')"
  "$BIN" --sample -AppleLanguages "$langs" -NSShowNonLocalizedStrings YES 2> "$err" > /dev/null &
  pid=$!
  sleep "$SECONDS_OPEN"
  if kill -0 "$pid" 2>/dev/null; then
    kill "$pid"; wait "$pid" 2>/dev/null
    pass "launch $langs: still running after ${SECONDS_OPEN} s"
  else
    wait "$pid"; status=$?
    fail "launch $langs: quit on its own (exit $status) within ${SECONDS_OPEN} s"
  fi
  /usr/bin/log show --style compact --predicate 'process == "CherryFlow"' --start "$started" > "$log" 2>/dev/null || true
  cat "$err" >> "$log"
  echo "--- launch $langs: $(wc -l < "$err" | tr -d ' ') stderr lines, $(wc -l < "$log" | tr -d ' ') log lines"
  if grep -qi "could not load resource bundle" "$log"; then fail "launch $langs: could not load resource bundle"; grep -i "could not load resource bundle" "$log" | head -5
  else pass "launch $langs: resource bundle loaded"; fi
  if ls "$HOME/Library/Logs/DiagnosticReports"/CherryFlow* >/dev/null 2>&1 \
     && [ -n "$(find "$HOME/Library/Logs/DiagnosticReports" -name 'CherryFlow*' -newer "$KEYS" 2>/dev/null)" ]; then
    fail "launch $langs: crash report written"
  elif grep -Eqi "Fatal error|EXC_|Thread [0-9]+ Crashed" "$log"; then fail "launch $langs: crashed"
  else pass "launch $langs: no crash"; fi
  # Older macOS versions log, for each string NSShowNonLocalizedStrings catches: Localizable string "<key>" not found in strings table "<table>" of bundle …
  local hits="$WORK/$name.hits" key
  : > "$hits"
  { grep -oE 'Localizable string "[^"]*" not found' "$log" || true; } | sed -E 's/^Localizable string "(.*)" not found$/\1/' | sort -u | while IFS= read -r key; do
    grep -Fxq -- "$key" "$KEYS" && echo "$key" >> "$hits"
  done
  if [ -s "$hits" ]; then fail "launch $langs: $(wc -l < "$hits" | tr -d ' ') of our keys not localized"; sed 's/^/        /' "$hits" | head -20
  else pass "launch $langs: no non-localized key from our tables ($(grep -c 'Localizable string' "$log" || true) warnings in all)"; fi
}
launch '(pt-BR)' ptBR
launch '(en)' en

echo
echo "l10n-smoke summary"
printf '  %s\n' "${RESULTS[@]}"
if [ $FAILED = 0 ]; then echo "l10n-smoke: all checks passed"; else echo "l10n-smoke: FAILED"; fi
exit $FAILED
