#!/usr/bin/env bash
# Builds the release zip of Cherry Flow (CF-378): tests, private-word check, app build, arm64 check, zip, a signature check on
# an extracted copy, SHA-256 and notes. It publishes nothing: uploading the zip is a separate, manual step.
# --dest <dir> puts the app, the zip and the notes there (default .build/release). --skip-tests is only for the script's own test.
# CHERRY_FLOW_BUILD_APP names another build script, for the same test.
set -euo pipefail
DEST=".build/release"
SKIP_TESTS=0
while [ $# -gt 0 ]; do
  case "$1" in
    --dest) [ $# -ge 2 ] || { echo "--dest needs a folder"; exit 2; }; DEST="$2"; shift 2 ;;
    --skip-tests) SKIP_TESTS=1; shift ;;
    *) echo "Unknown option: $1"; echo "Usage: scripts/release.sh [--dest <folder>]"; exit 2 ;;
  esac
done
# A relative --dest is the caller's folder, so resolve it before moving to the repo root.
case "$DEST" in /*) ;; *) DEST="$PWD/$DEST" ;; esac
cd "$(dirname "$0")/.."
BUILD_APP="${CHERRY_FLOW_BUILD_APP:-scripts/build-app.sh}"

VERSION="$(tr -d '[:space:]' < VERSION)"
[ -n "$VERSION" ] || { echo "VERSION is empty"; exit 1; }
ZIP_NAME="Cherry-Flow-$VERSION.zip"

step() { echo; echo "==> $*"; }

if [ "$SKIP_TESTS" = 1 ]; then
  step "swift test skipped (--skip-tests)"
else
  step "swift test"
  swift test
fi

step "Private-word check"
scripts/check-private.sh

step "Building the app into $DEST"
mkdir -p "$DEST"
"$BUILD_APP" --dest "$DEST"
APP="$DEST/Cherry Flow.app"
[ -d "$APP" ] || { echo "No Cherry Flow.app in $DEST after the build"; exit 1; }

# 0.1.0 ships for Apple Silicon only, so both binaries must be exactly arm64.
step "Architecture"
for BIN in CherryFlow cherry-flow; do
  ARCHS="$(lipo -archs "$APP/Contents/MacOS/$BIN")"
  if [ "$ARCHS" != "arm64" ]; then
    echo "$BIN is \"$ARCHS\", expected exactly arm64"
    exit 1
  fi
done
echo "Architecture: arm64"

# --keepParent makes the .app the zip's root; ditto keeps symlinks and metadata that zip(1) would lose.
step "Zipping $ZIP_NAME"
ZIP="$DEST/$ZIP_NAME"
rm -f "$ZIP"
ditto -c -k --sequesterRsrc --keepParent "$APP" "$ZIP"

# Checks what a colleague gets: the zip extracted in a clean folder, not the app that was zipped.
step "Checking the signature of an extracted copy"
CHECK="$(mktemp -d)"
trap 'rm -rf "$CHECK"' EXIT
ditto -x -k "$ZIP" "$CHECK"
if ! codesign --verify --deep --strict --verbose=2 "$CHECK/Cherry Flow.app"; then
  echo "codesign --verify --deep --strict failed on the extracted copy"
  rm -f "$ZIP"
  exit 1
fi
echo "codesign --verify --deep --strict passed on the extracted copy"

step "Notes"
NOTES="$DEST/Cherry-Flow-$VERSION-notes.md"
if LAST_TAG="$(git describe --tags --abbrev=0 2>/dev/null)"; then
  RANGE="$LAST_TAG..HEAD"
  echo "Changes since $LAST_TAG:"
else
  RANGE="HEAD"
  echo "Changes since the first commit:"
fi
git log "$RANGE" --format='- %s' | tee "$NOTES"

SUM="$(shasum -a 256 "$ZIP" | cut -d' ' -f1)"
echo
echo "Version: $VERSION"
echo "Architecture: arm64"
echo "Zip: $ZIP"
echo "SHA-256: $SUM"
echo "Notes: $NOTES"
echo "Nothing was published."
