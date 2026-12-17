#!/usr/bin/env bash
# Packages a release: builds "Cherry Flow.app" from one commit in a fresh clone, zips it with ditto and writes the
# SHA-256 next to it. It publishes nothing; `gh release create` is a separate, manual step.
# Usage: scripts/package-release.sh [--commit <sha>] [--out <dir>]
# The clone lives in a temporary folder because build-app.sh writes the build folder into Info.plist and SwiftPM
# compiles source paths into the binaries: a build from your own checkout would ship your home folder's path.
set -euo pipefail
COMMIT="HEAD"
OUT="$PWD/release-out"
while [ $# -gt 0 ]; do
  case "$1" in
    --commit) [ $# -ge 2 ] || { echo "--commit needs a commit"; exit 2; }; COMMIT="$2"; shift 2 ;;
    --out) [ $# -ge 2 ] || { echo "--out needs a folder"; exit 2; }; OUT="$2"; shift 2 ;;
    *) echo "Unknown option: $1"; exit 2 ;;
  esac
done
case "$OUT" in /*) ;; *) OUT="$PWD/$OUT" ;; esac
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SHA="$(git -C "$ROOT" rev-parse --verify "$COMMIT^{commit}")"
WORK="$(mktemp -d)"
SRC="$WORK/cherry-flow"
git clone --quiet --no-local "$ROOT" "$SRC"
git -C "$SRC" checkout --quiet --detach "$SHA"
VERSION="$(tr -d '[:space:]' < "$SRC/VERSION")"
NAME="CherryFlow-$VERSION-macos-arm64.zip"
"$SRC/scripts/build-app.sh" --dest "$WORK/dist"
APP="$WORK/dist/Cherry Flow.app"
# The release is for Apple Silicon only; say so if the build came out otherwise.
lipo -archs "$APP/Contents/MacOS/CherryFlow" | grep -qx arm64 || { echo "CherryFlow is not arm64 only"; exit 1; }
# No path from this Mac's home folder may ship.
if grep -rlaF "$HOME" "$APP" >/dev/null; then echo "The app holds a path under $HOME; not packaged"; exit 1; fi
mkdir -p "$OUT"
rm -f "$OUT/$NAME" "$OUT/$NAME.sha256"
ditto -c -k --keepParent "$APP" "$OUT/$NAME"
# The file name only, so `shasum -a 256 -c` works in the download folder.
(cd "$OUT" && shasum -a 256 "$NAME" > "$NAME.sha256")
rm -rf "$WORK"
echo "Commit $SHA, version $VERSION"
cat "$OUT/$NAME.sha256"
echo "Packaged into $OUT"
