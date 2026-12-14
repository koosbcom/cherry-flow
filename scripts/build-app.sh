#!/usr/bin/env bash
# Builds "Cherry Flow.app" into ~/Applications. Use --open to start it, --sample for the invented board.
set -euo pipefail
cd "$(dirname "$0")/.."
LOG=.build/last-build.log
mkdir -p .build
echo "Building. The first time takes a few minutes."
if ! swift build -c release --product CherryFlow > "$LOG" 2>&1; then
  grep -E '^/.*error:' "$LOG" | sort -u | head -20 || true
  echo "Build failed. Full log: $LOG"
  exit 1
fi
# Assembled in a temporary folder, because signing fails in folders that iCloud syncs.
WORK="$(mktemp -d)"
APP="$WORK/Cherry Flow.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$(swift build -c release --show-bin-path)/CherryFlow" "$APP/Contents/MacOS/CherryFlow"
# The icon: Assets/AppIcon.icns, made from Assets/AppIcon-source.png by scripts/make-icon.py.
cp Assets/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleName</key><string>Cherry Flow</string>
<key>CFBundleDisplayName</key><string>Cherry Flow</string>
<key>CFBundleIdentifier</key><string>app.cherryflow.mac</string>
<key>CFBundleExecutable</key><string>CherryFlow</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleIconFile</key><string>AppIcon</string>
<key>CFBundleShortVersionString</key><string>0.1.0</string>
<key>CFBundleVersion</key><string>1</string>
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
codesign --force --sign - "$APP"
mkdir -p "$HOME/Applications"
rm -rf "$HOME/Applications/Cherry Flow.app"
mv "$APP" "$HOME/Applications/"
rmdir "$WORK"
APP="$HOME/Applications/Cherry Flow.app"
touch "$APP" # so Finder and the Dock pick up a new icon
echo "Built Cherry Flow.app in ~/Applications"
case "${1:-}" in
  --open) open "$APP" ;;
  --sample) open -n "$APP" --args --sample ;;
esac
