#!/usr/bin/env bash
# Builds "Cherry Flow.app" into ~/Applications. Use --open to start it, --sample for the invented board,
# --dest <dir> to build into another folder (a test run that leaves the installed app alone).
# --release-repo <owner/name> (or CHERRY_FLOW_RELEASE_REPO) names the GitHub repo whose releases the app offers (CF-371);
# without it the app checks for no update.
set -euo pipefail
DEST="$HOME/Applications"
ACTION=""
RELEASE_REPO="${CHERRY_FLOW_RELEASE_REPO:-}"
while [ $# -gt 0 ]; do
  case "$1" in
    --dest) [ $# -ge 2 ] || { echo "--dest needs a folder"; exit 2; }; DEST="$2"; shift 2 ;;
    --release-repo) [ $# -ge 2 ] || { echo "--release-repo needs owner/name"; exit 2; }; RELEASE_REPO="$2"; shift 2 ;;
    --open|--sample) ACTION="$1"; shift ;;
    *) echo "Unknown option: $1"; exit 2 ;;
  esac
done
# A relative --dest is the caller's folder, so resolve it before moving to the repo root.
case "$DEST" in /*) ;; *) DEST="$PWD/$DEST" ;; esac
# Only a plain owner/name: never a URL, so no login can end up in the app.
if [ -n "$RELEASE_REPO" ] && ! [[ "$RELEASE_REPO" =~ ^[A-Za-z0-9_.][A-Za-z0-9_.-]*/[A-Za-z0-9_.][A-Za-z0-9_.-]*$ ]]; then
  echo "--release-repo must be owner/name, for example acme/cherry-flow"; exit 2
fi
cd "$(dirname "$0")/.."
# One version for the app and the agent (CF-365): the stamp reads VERSION once, writes appVersion and prints the value for the plist.
VERSION="$(scripts/stamp-version.sh)"
LOG=.build/last-build.log
mkdir -p .build
echo "Building. The first time takes a few minutes."
# The cherry-flow CLI too: it ships inside the app, and the app links it at a fixed path for agents (CF-302).
if ! { swift build -c release --product CherryFlow && swift build -c release --product cherry-flow; } > "$LOG" 2>&1; then
  grep -E '^/.*error:' "$LOG" | sort -u | head -20 || true
  echo "Build failed. Full log: $LOG"
  exit 1
fi
# Assembled in a temporary folder, because signing fails in folders that iCloud syncs.
WORK="$(mktemp -d)"
APP="$WORK/Cherry Flow.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
BIN="$(swift build -c release --show-bin-path)"
cp "$BIN/CherryFlow" "$APP/Contents/MacOS/CherryFlow"
cp "$BIN/cherry-flow" "$APP/Contents/MacOS/cherry-flow"
# The string catalogs. Inside Contents/Resources, because a bundle at the .app root breaks codesign; Bundle.cherry looks here.
cp -R "$BIN/CherryFlow_CherryFlow.bundle" "$APP/Contents/Resources/"
# The icon: Assets/AppIcon.icns, made from Assets/AppIcon-source.png by scripts/make-icon.py.
cp Assets/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleName</key><string>Cherry Flow</string>
<key>CFBundleDisplayName</key><string>Cherry Flow</string>
<key>CFBundleIdentifier</key><string>app.cherryflow.mac</string>
<key>CFBundleDevelopmentRegion</key><string>en</string>
<key>CFBundleLocalizations</key><array><string>en</string><string>pt-BR</string></array>
<key>CFBundleAllowMixedLocalizations</key><true/>
<key>CFBundleExecutable</key><string>CherryFlow</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleIconFile</key><string>AppIcon</string>
<key>CFBundleShortVersionString</key><string>$VERSION</string>
<key>CFBundleVersion</key><string>$VERSION</string>
<key>LSMinimumSystemVersion</key><string>26.0</string>
<key>NSHighResolutionCapable</key><true/>
<key>NSAppTransportSecurity</key><dict><key>NSAllowsLocalNetworking</key><true/></dict>
</dict></plist>
PLIST
# Step 13: the commit and folder it was built from, so the app can say when main has moved past it.
if COMMIT="$(git rev-parse HEAD 2>/dev/null)"; then
  plutil -insert CherryFlowCommit -string "$COMMIT" "$APP/Contents/Info.plist"
  plutil -insert CherryFlowRepo -string "$PWD" "$APP/Contents/Info.plist"
fi
# CF-371: the repo whose releases the app offers, from the packaging options, never from origin (a fork's or an alias's).
if [ -n "$RELEASE_REPO" ]; then
  plutil -insert CherryFlowGitHubRepo -string "$RELEASE_REPO" "$APP/Contents/Info.plist"
else
  echo "No --release-repo: this copy will not check for updates."
fi
# The CLI gets the same ad hoc signature as the app, signed first so the app's seal covers it.
codesign --force --sign - "$APP/Contents/MacOS/cherry-flow"
codesign --force --sign - "$APP"
mkdir -p "$DEST"
rm -rf "$DEST/Cherry Flow.app"
mv "$APP" "$DEST/"
rmdir "$WORK"
APP="$DEST/Cherry Flow.app"
touch "$APP" # so Finder and the Dock pick up a new icon
echo "Built Cherry Flow.app in $DEST"
case "$ACTION" in
  --open) open "$APP" ;;
  --sample) open -n "$APP" --args --sample ;;
esac
