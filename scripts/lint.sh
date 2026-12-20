#!/usr/bin/env bash
# The repo's lint command: SwiftLint with .swiftlint.yml at the root. CI's lint job runs this same script.
# Install SwiftLint first (`brew install swiftlint` on the Mac; CI uses the ghcr.io/realm/swiftlint image).
set -euo pipefail
cd "$(dirname "$0")/.."

if ! command -v swiftlint >/dev/null 2>&1; then
  echo "lint: swiftlint not found; install it with 'brew install swiftlint'" >&2
  exit 2
fi

swiftlint lint --quiet "$@"
