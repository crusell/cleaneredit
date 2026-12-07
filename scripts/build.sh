#!/bin/bash
# Generate the Xcode project from project.yml and build the app (Release by default).
# Usage: scripts/build.sh [Debug|Release]
set -euo pipefail
cd "$(dirname "$0")/.."
CONFIG="${1:-Release}"
XCODEGEN="${XCODEGEN:-$(command -v xcodegen || echo "$HOME/.local/bin/xcodegen")}"
"$XCODEGEN" generate --quiet
xcodebuild -project CleanerEdit.xcodeproj -scheme CleanerEdit -configuration "$CONFIG" \
  -derivedDataPath build/DerivedData -destination "platform=macOS,arch=$(uname -m)" build -quiet
APP="build/DerivedData/Build/Products/$CONFIG/CleanerEdit.app"
codesign --verify --strict "$APP"
# Release must stay sandboxed (PLAN 4); Debug turns the hardened runtime off for hosted tests but keeps the sandbox.
if ! codesign -d --entitlements - --xml "$APP" 2>/dev/null | grep -q com.apple.security.app-sandbox; then
  echo "error: $APP is not sandboxed" >&2
  exit 1
fi
scripts/tools/forget-builds.sh
echo "Built $APP"
