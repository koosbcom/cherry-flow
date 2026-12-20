#!/usr/bin/env bash
# Fake launchctl for the kit tests. Logs every call with its exit code to $FAKE_LC_DIR/log.
# A label is loaded while $FAKE_LC_DIR/<label> exists; bootout leaves it registered for $FAKE_LC_LINGER seconds,
# as launchd does while the job exits. print says 113 (not found) once it is gone.
# $FAKE_LC_BOOTOUT_RC makes bootout fail with that code and leave the job loaded; $FAKE_LC_PRINT_DELAY slows print;
# $FAKE_LC_IGNORE_TERM=1 makes it ignore SIGTERM, as a stuck launchctl might.
set -u
[[ "${FAKE_LC_IGNORE_TERM:-}" == 1 ]] && trap '' TERM
dir="${FAKE_LC_DIR:?}"; linger="${FAKE_LC_LINGER:-0}"; now=$(date +%s)
verb="${1:-}"; target="${2:-}"; label="${target#gui/*/}"
loaded() { [[ -f "$dir/$1" ]] && { local until; until=$(cat "$dir/$1"); [[ -z "$until" || $now -lt $until ]]; }; }
rc=0
case "$verb" in
  print)     sleep "${FAKE_LC_PRINT_DELAY:-0}"; loaded "$label" && echo "state = running" || rc=113 ;;
  bootout)   if [[ -n "${FAKE_LC_BOOTOUT_RC:-}" ]]; then rc=$FAKE_LC_BOOTOUT_RC; elif loaded "$label"; then echo $((now + linger)) > "$dir/$label"; else rc=3; fi ;;
  bootstrap) label=$(sed -n 's#.*<key>Label</key><string>\([^<]*\)</string>.*#\1#p' "${3:?}")
             # launchd refuses to bootstrap a label that is still registered (error 37 or 5).
             if loaded "$label"; then rc=37; else : > "$dir/$label"; fi ;;
  enable|disable) ;;
  *) rc=64 ;;
esac
echo "$verb ${*:2} -> $rc" >> "$dir/log"
exit $rc
