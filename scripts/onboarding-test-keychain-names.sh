#!/usr/bin/env bash
# CF-650 AC8: the names of the Keychain items the onboarding's CLIs could use, with when each was last changed.
# Run it before and after an `--onboarding-test` run and compare the two lists. It prints only each item's service name
# and modification date: never a value, an account or any other attribute. `security dump-keychain` without `-d`
# reads attributes only, so no secret is read and no permission prompt opens.
# Usage: scripts/onboarding-test-keychain-names.sh > before.txt; (test run); scripts/onboarding-test-keychain-names.sh > after.txt; diff before.txt after.txt
set -euo pipefail

if [[ "$(uname -s)" != "Darwin" ]]; then
  echo "onboarding-test-keychain-names: macOS only" >&2
  exit 2
fi

/usr/bin/security dump-keychain 2>/dev/null | /usr/bin/awk '
  function flush() {
    if (svce != "" && tolower(svce) ~ /claude|anthropic|codex|openai|chatgpt|^gh:|github|antigravity|gemini|google/) {
      print svce "\t" (mdat == "" ? "-" : mdat)
    }
    svce = ""; mdat = ""
  }
  /^keychain: / { flush() }
  /"svce"<blob>=/ {
    line = $0
    if (match(line, /="[^"]*"/)) { svce = substr(line, RSTART + 2, RLENGTH - 3) }
    else if (match(line, /  "[^"]*"$/)) { svce = substr(line, RSTART + 3, RLENGTH - 4) }
  }
  /"mdat"<timedate>=/ {
    line = $0
    if (match(line, /"[0-9]+Z/)) { mdat = substr(line, RSTART + 1, RLENGTH - 1) }
  }
  END { flush() }
' | /usr/bin/sort -u
