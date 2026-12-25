# Sourced by the test executables. All paths and environment values are synthetic.
set -eu
log="$FAKE_LOG/${0##*/}"
fixtures="$FAKE_FIXTURES"
mode="${FAKE_MODE:-logged-in}"
if [ -f "$FAKE_LOG/mode" ]; then
    IFS= read -r mode < "$FAKE_LOG/mode"
fi
{
    printf '%s\n' '--- invocation ---'
    printf 'arg: %s\n' "$@"
} >> "$log.args"
/usr/bin/env >> "$log.env"
trap 'printf "SIGINT\n" >> "$log.signals"; exit 130' INT
