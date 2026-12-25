#!/usr/bin/env bash
# Builds "Cherry Flow.app" into ~/Applications. Use --open to start it, --sample for the invented board,
# --dest <dir> to build into another folder (a test run that leaves the installed app alone).
set -euo pipefail
DEST="$HOME/Applications"
ACTION=""
while [ $# -gt 0 ]; do
  case "$1" in
    --dest) [ $# -ge 2 ] || { echo "--dest needs a folder"; exit 2; }; DEST="$2"; shift 2 ;;
    --open|--sample) ACTION="$1"; shift ;;
    *) echo "Unknown option: $1"; exit 2 ;;
  esac
done
# A relative --dest is the caller's folder, so resolve it before moving to the repo root.
case "$DEST" in /*) ;; *) DEST="$PWD/$DEST" ;; esac
cd "$(dirname "$0")/.."
# One version for the app and the agent (CF-365): the stamp reads VERSION once, writes appVersion and prints the value for the plist.
VERSION="$(scripts/stamp-version.sh)"
LOG=.build/last-build.log
mkdir -p .build
echo "Building. The first time takes a few minutes."
# The cherry-flow CLI too: it ships inside the app, and the app links it at a fixed path for agents (CF-302).
# And cherry-agent, which `cherry-agent install` (scripts/install-agent.sh) copies out of the app (CF-370).
if ! { swift build -c release --product CherryFlow && swift build -c release --product cherry-flow && swift build -c release --product cherry-agent && swift build -c release --product cherry-risk; } > "$LOG" 2>&1; then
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
cp "$BIN/cherry-agent" "$APP/Contents/MacOS/cherry-agent"
# The risk CLI the dispatcher calls, next to the app binary so the one ad hoc signature covers it.
cp "$BIN/cherry-risk" "$APP/Contents/MacOS/cherry-risk"
# The string catalogs. Inside Contents/Resources, because a bundle at the .app root breaks codesign; Bundle.cherry looks here.
cp -R "$BIN/CherryFlow_CherryFlow.bundle" "$APP/Contents/Resources/"
mkdir -p "$APP/Contents/Resources/kits"
for kit in task-clone native-agents; do
  cp -R "kits/$kit" "$APP/Contents/Resources/kits/"
  echo "Bundled kits/$kit"
done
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
# Step 13: the commit and repo it was built from, so the app can say when main has moved past it.
# The shared git folder, not a work tree: a worktree folder is often deleted after its card, and with --separate-git-dir
# the folder next to it can be another repo. The app runs git inside it.
if COMMIT="$(git rev-parse HEAD 2>/dev/null)"; then
  REPO="$(git rev-parse --path-format=absolute --git-common-dir 2>/dev/null || echo "$PWD/.git")"
  plutil -insert CherryFlowCommit -string "$COMMIT" "$APP/Contents/Info.plist"
  plutil -insert CherryFlowRepo -string "$REPO" "$APP/Contents/Info.plist"
  # CF-355: the same rule as the app's buildIsStale, so the warning and the banner agree. Main is the newer of the
  # remote and local refs, read by exact name (show-ref, never a tag of that name); each git answer counts only as 0 (yes) or 1 (no), anything else says nothing.
  anc() { local s=0; git merge-base --is-ancestor "$1" "$2" 2>/dev/null || s=$?; echo "$s"; }
  REMOTE="$(git show-ref --verify --hash refs/remotes/origin/main 2>/dev/null || true)"
  LOCAL="$(git show-ref --verify --hash refs/heads/main 2>/dev/null || true)"
  MAIN="${REMOTE:-$LOCAL}"
  if [ -n "$REMOTE" ] && [ -n "$LOCAL" ] && [ "$REMOTE" != "$LOCAL" ] && [ "$(anc "$REMOTE" "$LOCAL")" = 0 ]; then MAIN="$LOCAL"; fi
  STALE=no
  if [ -n "$MAIN" ] && [ "$MAIN" != "$COMMIT" ] && [ "$(anc "$MAIN" "$COMMIT")" = 1 ]; then
    IN_MAIN="$(anc "$COMMIT" "$MAIN")"
    if [ "$IN_MAIN" = 1 ]; then STALE=yes
    elif [ "$IN_MAIN" = 0 ] && [ "$(anc "$COMMIT" "$MAIN^1")" = 0 ]; then STALE=yes
    fi
  fi
  if [ "$STALE" = yes ]; then
    echo "Warning: this build ($(git rev-parse --abbrev-ref HEAD) at ${COMMIT:0:7}) lacks commits on main (${MAIN:0:7}), so the app will show \"Newer code is merged\"."
    echo "         To build main: git switch main && git pull --ff-only, then run this again."
  fi
fi
# The helpers get the same ad hoc signature as the app, signed first so the app's seal covers them.
codesign --force --sign - "$APP/Contents/MacOS/cherry-flow"
codesign --force --sign - "$APP/Contents/MacOS/cherry-agent"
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
