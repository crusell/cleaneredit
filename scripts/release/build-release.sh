#!/bin/bash
# Builds the Developer ID-signed, sandboxed, hardened Release app (Distribution configuration, PLAN 4) into
# build/release/CleanerEdit.app. Needs a "Developer ID Application" certificate in the keychain and:
#   CE_TEAM_ID                 Apple Developer Team ID
#   CE_FEED_URL                appcast URL, e.g. https://<owner>.github.io/CleanerEdit/appcast.xml
#   CE_SPARKLE_PUBLIC_ED_KEY   public EdDSA key printed by Sparkle's generate_keys
#   CE_SIGN_IDENTITY           optional: full identity name if the keychain has more than one Developer ID
# Usage: scripts/release/build-release.sh VERSION BUILD     e.g. 1.0.0 100 (BUILD must grow with every release)
set -euo pipefail
source "$(dirname "$0")/common.sh"
VERSION="${1:?usage: build-release.sh VERSION BUILD}"
BUILD="${2:?usage: build-release.sh VERSION BUILD}"
need_env CE_TEAM_ID CE_FEED_URL CE_SPARKLE_PUBLIC_ED_KEY
security find-identity -v -p codesigning | grep -q "Developer ID Application" \
  || { echo "error: no Developer ID Application identity in the keychain" >&2; exit 1; }
XCODEGEN="${XCODEGEN:-$(command -v xcodegen || echo "$HOME/.local/bin/xcodegen")}"
"$XCODEGEN" generate --quiet
ARCHIVE=build/release/CleanerEdit.xcarchive
rm -rf build/release && mkdir -p build/release
xcodebuild -project CleanerEdit.xcodeproj -scheme CleanerEdit -configuration Distribution \
  -derivedDataPath build/DerivedData -destination "generic/platform=macOS" -archivePath "$ARCHIVE" archive \
  CE_TEAM_ID="$CE_TEAM_ID" CE_FEED_URL="$CE_FEED_URL" CE_SPARKLE_PUBLIC_ED_KEY="$CE_SPARKLE_PUBLIC_ED_KEY" \
  MARKETING_VERSION="$VERSION" CURRENT_PROJECT_VERSION="$BUILD" -quiet
cp -R "$ARCHIVE/Products/Applications/CleanerEdit.app" build/release/
APP=build/release/CleanerEdit.app
# Sparkle's nested helpers, signed inside out with our identity as Sparkle's sandboxing docs prescribe, then the app
# with the entitlements Xcode expanded for it (App/CleanerEdit.entitlements).
ID="${CE_SIGN_IDENTITY:-Developer ID Application}"
S="$APP/Contents/Frameworks/Sparkle.framework/Versions/B"
codesign -d --entitlements - --xml "$APP" > build/release/entitlements.plist 2>/dev/null
codesign -f -s "$ID" -o runtime --timestamp "$S/XPCServices/Installer.xpc"
codesign -f -s "$ID" -o runtime --timestamp --preserve-metadata=entitlements "$S/XPCServices/Downloader.xpc"
codesign -f -s "$ID" -o runtime --timestamp "$S/Autoupdate"
codesign -f -s "$ID" -o runtime --timestamp "$S/Updater.app"
codesign -f -s "$ID" -o runtime --timestamp "$APP/Contents/Frameworks/Sparkle.framework"
codesign -f -s "$ID" -o runtime --timestamp --entitlements build/release/entitlements.plist "$APP"
codesign --verify --deep --strict --verbose=2 "$APP"
codesign -d --entitlements - --xml "$APP" 2>/dev/null | grep -q com.apple.security.app-sandbox \
  || { echo "error: not sandboxed" >&2; exit 1; }
if codesign -d --entitlements - --xml "$APP" 2>/dev/null | grep -q -e get-task-allow -e disable-library-validation; then
  echo "error: debug or ad-hoc entitlements in a Distribution build" >&2; exit 1
fi
[[ "$(plutil -extract SUPublicEDKey raw "$APP/Contents/Info.plist")" == "$CE_SPARKLE_PUBLIC_ED_KEY" ]] \
  || { echo "error: SUPublicEDKey does not match CE_SPARKLE_PUBLIC_ED_KEY" >&2; exit 1; }
echo "Built $APP ($VERSION, build $BUILD). Next: scripts/release/make-dmg.sh, notarize.sh, make-appcast.sh"
