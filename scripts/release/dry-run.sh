#!/bin/bash
# Exercises the release pipeline without credentials: the ad-hoc Release build goes into a DMG, a throwaway EdDSA
# key signs an appcast for it, and the appcast's signature is checked against that key's public half, as Sparkle
# checks it against SUPublicEDKey. Developer ID signing, notarization and stapling are the steps it cannot do
# (docs/RELEASE.md). Output: build/release-dry-run/. Usage: scripts/release/dry-run.sh
set -euo pipefail
source "$(dirname "$0")/common.sh"
APP=build/DerivedData/Build/Products/Release/CleanerEdit.app
[[ -d "$APP" ]] || scripts/build.sh
need_sparkle
OUT=build/release-dry-run
rm -rf "$OUT" && mkdir -p "$OUT/updates"
VERSION=$(plutil -extract CFBundleShortVersionString raw "$APP/Contents/Info.plist")
BUILD=$(plutil -extract CFBundleVersion raw "$APP/Contents/Info.plist")
DMG="$OUT/updates/CleanerEdit-$VERSION.dmg"
swift scripts/tools/ed25519.swift generate "$OUT/ed25519.private" "$OUT/ed25519.public"
# A copy whose SUPublicEDKey is the throwaway key (generate_appcast refuses to sign for an app whose key differs),
# re-signed ad-hoc with its own entitlements, as build-release.sh bakes in CE_SPARKLE_PUBLIC_ED_KEY.
ditto "$APP" "$OUT/CleanerEdit.app"
codesign -d --entitlements - --xml "$APP" > "$OUT/entitlements.plist" 2>/dev/null
plutil -replace SUPublicEDKey -string "$(cat "$OUT/ed25519.public")" "$OUT/CleanerEdit.app/Contents/Info.plist"
codesign --force --sign - --options runtime --entitlements "$OUT/entitlements.plist" "$OUT/CleanerEdit.app"
codesign --verify --strict "$OUT/CleanerEdit.app"
scripts/release/make-dmg.sh "$OUT/CleanerEdit.app" "$DMG"
CE_ED_KEY_FILE="$OUT/ed25519.private" CE_DOWNLOAD_URL_PREFIX="https://example.invalid/releases/" \
  scripts/release/make-appcast.sh "$OUT/updates"
FEED="$OUT/updates/appcast.xml"
SIG=$(sed -n 's/.*sparkle:edSignature="\([^"]*\)".*/\1/p' "$FEED" | head -1)
LEN=$(sed -n 's/.*length="\([0-9]*\)".*/\1/p' "$FEED" | head -1)
grep -q "<sparkle:version>$BUILD</sparkle:version>" "$FEED" || { echo "error: sparkle:version is not $BUILD" >&2; exit 1; }
grep -q "<sparkle:minimumSystemVersion>26.0</sparkle:minimumSystemVersion>" "$FEED" \
  || { echo "error: minimumSystemVersion is not 26.0" >&2; exit 1; }
grep -q "url=\"https://example.invalid/releases/CleanerEdit-$VERSION.dmg\"" "$FEED" || { echo "error: enclosure URL" >&2; exit 1; }
[[ "$LEN" == "$(stat -f %z "$DMG")" ]] || { echo "error: enclosure length $LEN" >&2; exit 1; }
swift scripts/tools/ed25519.swift verify "$(cat "$OUT/ed25519.public")" "$SIG" "$DMG"
echo "Dry run OK: $DMG, $FEED (throwaway key; not for publishing)"
