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
# Each launch is watched for at least 10 s; a longer wait may be asked for, a shorter one is refused.
[[ "$SECONDS_OPEN" =~ ^[0-9]+$ ]] && [ "$SECONDS_OPEN" -ge 10 ] || { echo "l10n-smoke: L10N_SMOKE_SECONDS must be a whole number of seconds, 10 or more"; exit 2; }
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

# 2. The probe prints exactly: its language, one line per table in name order, and coreText, each in the expected language.
# Any other line, a missing one or a failed exit fails. It runs once plainly and once with NSShowNonLocalizedStrings, which on
# macOS 27 shows a string the bundle does not resolve in capitals ("PROBE") instead of logging it.
expected() { # <language= value> <probe value>
  echo "language=$1"
  printf '%s\n' "${TABLES[@]}" | LC_ALL=C sort | sed "s/\$/: $2/"
  echo "coreText: $2"
}
probe() { # <AppleLanguages> <language= value> <probe value> [extra arguments…]
  local langs="$1" want_lang="$2" want="$3" out status label="probe $1"
  shift 3
  [ $# -gt 0 ] && label="$label with $*"
  out="$("$BIN" --l10n-probe -AppleLanguages "$langs" "$@" 2>&1)"; status=$?
  echo "--- $label (exit $status)"; echo "$out"
  [ $status = 0 ] && pass "$label: exit 0" || fail "$label: exit $status"
  if [ "$out" = "$(expected "$want_lang" "$want")" ]; then pass "$label: language=$want_lang, all ${#TABLES[@]} tables and coreText show \"$want\", nothing else"
  else fail "$label: output is not exactly language=$want_lang, ${#TABLES[@]} tables and coreText in \"$want\""
    diff <(expected "$want_lang" "$want") <(printf '%s\n' "$out") | sed 's/^/        /'; fi
}
probe '(pt-BR)' pt-BR 'Português (Brasil)'
probe '(en)' en 'English'
probe '(pt-BR)' pt-BR 'Português (Brasil)' -NSShowNonLocalizedStrings YES
probe '(en)' en 'English' -NSShowNonLocalizedStrings YES

# 3. The sample board, open for a while in each language, with non-localized strings reported. It must stay up for the whole
# time and stop only because it was told to: exit 0 or 143 (SIGTERM).
launch() { # <AppleLanguages> <name>
  local langs="$1" name="$2" err="$WORK/$2.stderr" log="$WORK/$2.log" started pid status
  started="$(date '+%Y-%m-%d %H:%M:%S')"
  "$BIN" --sample -AppleLanguages "$langs" -NSShowNonLocalizedStrings YES 2> "$err" > /dev/null &
  pid=$!
  if ! sleep "$SECONDS_OPEN"; then fail "launch $langs: could not wait ${SECONDS_OPEN} s"; kill "$pid" 2>/dev/null; wait "$pid" 2>/dev/null; return; fi
  if kill -0 "$pid" 2>/dev/null; then
    kill -TERM "$pid"; wait "$pid"; status=$?
    case $status in
      0|143) pass "launch $langs: ran ${SECONDS_OPEN} s, then stopped on TERM (exit $status)" ;;
      *) fail "launch $langs: exit $status after TERM" ;;
    esac
  else
    wait "$pid"; status=$?
    fail "launch $langs: quit on its own (exit $status) within ${SECONDS_OPEN} s"
  fi
  if /usr/bin/log show --style compact --predicate 'process == "CherryFlow"' --start "$started" > "$log" 2> "$WORK/$name.logerr"; then
    pass "launch $langs: unified log read"
  else
    fail "launch $langs: log show failed"; sed 's/^/        /' "$WORK/$name.logerr" | head -5
  fi
  cat "$err" >> "$log"
  echo "--- launch $langs: $(wc -l < "$err" | tr -d ' ') stderr lines, $(wc -l < "$log" | tr -d ' ') log lines"
  if grep -qi "could not load resource bundle" "$log"; then fail "launch $langs: could not load resource bundle"; grep -i "could not load resource bundle" "$log" | head -5
  else pass "launch $langs: resource bundle loaded"; fi
  if [ -n "$(find "$HOME/Library/Logs/DiagnosticReports" -name 'CherryFlow*' -newer "$KEYS" 2>/dev/null)" ]; then
    fail "launch $langs: crash report written"
  elif grep -Eqi "Fatal error|EXC_|Thread [0-9]+ Crashed" "$log"; then fail "launch $langs: crashed"
  else pass "launch $langs: no crash"; fi
  # Older macOS versions log, for each string NSShowNonLocalizedStrings catches: Localizable string "<key>" not found in …
  # Each whole key is looked for, so a key with quotes in it is found too.
  local hits
  hits="$(/usr/bin/python3 - "$KEYS" "$log" <<'PY'
import sys
keys = open(sys.argv[1], encoding="utf-8").read().split("\n")
log = open(sys.argv[2], encoding="utf-8", errors="replace").read()
for k in keys:
    if k and f'Localizable string "{k}" not found' in log: print(k)
PY
)"
  if [ -n "$hits" ]; then fail "launch $langs: $(printf '%s\n' "$hits" | wc -l | tr -d ' ') of our keys not localized"; printf '%s\n' "$hits" | sed 's/^/        /' | head -20
  else pass "launch $langs: no non-localized key from our tables ($(grep -c 'Localizable string' "$log" || true) warnings in all)"; fi
}
launch '(pt-BR)' ptBR
launch '(en)' en

echo
echo "l10n-smoke summary"
printf '  %s\n' "${RESULTS[@]}"
if [ $FAILED = 0 ]; then echo "l10n-smoke: all checks passed"; else echo "l10n-smoke: FAILED"; fi
exit $FAILED
