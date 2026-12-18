#!/usr/bin/env bash
# CF-419: Create, and Create anyway on a plan the check objects to, with and without a card open in the inspector.
# Builds the app into $TMPDIR/cf (scripts/build-app.sh --dest), runs variants T1-T7 five times each on the sample board,
# prints PASS <variant> or FAIL <variant> exit=<n> per variant, and exits 0 only if every variant passed.
# --no-build reuses the app already in $TMPDIR/cf. --runs <n> changes the five runs per variant.
# Variants may be added; the existing ones and their checks stay as they are (the card's test lock).
set -uo pipefail
cd "$(dirname "$0")/.."
BUILD=1
RUNS=5
while [ $# -gt 0 ]; do
  case "$1" in
    --no-build) BUILD=0; shift ;;
    --runs) [ $# -ge 2 ] || { echo "--runs needs a number"; exit 2; }; RUNS="$2"; shift 2 ;;
    *) echo "Unknown option: $1"; exit 2 ;;
  esac
done
DEST="${TMPDIR:-/tmp}/cf"
APP="$DEST/Cherry Flow.app/Contents/MacOS/CherryFlow"
if [ "$BUILD" = 1 ]; then
  scripts/build-app.sh --dest "$DEST" > /dev/null || { echo "build failed"; exit 1; }
fi
[ -x "$APP" ] || { echo "no app at $APP"; exit 1; }
LOGS="$(mktemp -d)"
P=(--sample --fly-probe 24)

# The order: line's three times: prints "t1 t2 t3", "none" for one not recorded.
order() { sed -n 's/^order: inspector-collapsed=\([^ ]*\) flight-start=\([^ ]*\) toolbar-shown=\([^ ]*\)$/\1 \2 \3/p' "$1" | head -1; }
# a < b, both numbers.
before() { [ "$1" != none ] && [ "$2" != none ] && awk -v a="$1" -v b="$2" 'BEGIN { exit !(a < b) }'; }

# One run: the variant's flags. Leaves the exit code in $CODE and the output in $OUT / $ERR. A run is cut off after 90 s.
run() {
  OUT="$LOGS/$V.$N.out"; ERR="$LOGS/$V.$N.err"
  perl -e 'alarm shift; exec @ARGV' 90 "$APP" "${P[@]}" "$@" > "$OUT" 2> "$ERR"
  CODE=$?
}

# Checks for one run; return 0 when the run passed.
check() {
  local t
  case "$V" in
    T1|T2|T4)
      [ "$CODE" = 0 ] || return 1
      grep -qx "flow closed" "$OUT" || return 1
      t=($(order "$OUT")); [ ${#t[@]} = 3 ] || return 1
      before "${t[0]}" "${t[1]}" && before "${t[1]}" "${t[2]}" ;;
    T3)
      [ "$CODE" = 0 ] || return 1
      t=($(order "$OUT")); [ ${#t[@]} = 3 ] || return 1
      [ "${t[0]}" = none ] && before "${t[1]}" "${t[2]}" ;;
    T5)
      [ "$CODE" = 0 ] && grep -q "^flight: " "$OUT" ;;
    T6)
      [ "$CODE" = 0 ] && grep -qx "create started after dialog dismissed" "$OUT" ;;
    T7)
      [ "$CODE" = 1 ] && grep -q "Create did not succeed" "$ERR" ;;
  esac
}

flags() {
  case "$1" in
    T1) echo "--fly-probe-objections --fly-probe-editor D1" ;;
    T2) echo "--fly-probe-objections --fly-probe-editor D1 --fly-probe-still" ;;
    T3) echo "--fly-probe-objections" ;;
    T4) echo "--fly-probe-editor D1" ;;
    T5) echo "" ;;
    T6) echo "--fly-probe-objections" ;;
    T7) echo "--fly-probe-refuse --fly-probe-editor D1" ;;
  esac
}

ALL=0
for V in T1 T2 T3 T4 T5 T6 T7; do
  BAD=""
  for N in $(seq 1 "$RUNS"); do
    # shellcheck disable=SC2046
    run $(flags "$V")
    if ! check; then BAD="$CODE"; echo "  $V run $N failed: exit=$CODE (output in $LOGS/$V.$N.out, .err)"; fi
    if grep -q "inspector wait timed out" "$OUT" "$ERR"; then echo "  $V run $N: inspector wait timed out"; fi
  done
  if [ -z "$BAD" ]; then echo "PASS $V"; else echo "FAIL $V exit=$BAD"; ALL=1; fi
done
exit $ALL
