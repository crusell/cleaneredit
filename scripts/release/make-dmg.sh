#!/bin/bash
# Packs an app into a compressed DMG with an Applications link (PLAN 4). With CE_SIGN_IDENTITY set (e.g.
# "Developer ID Application: Name (TEAMID)"), the DMG itself is signed too, as notarization of a DMG expects.
# Usage: scripts/release/make-dmg.sh APP OUT.dmg
set -euo pipefail
source "$(dirname "$0")/common.sh"
APP=$(abspath "${1:?usage: make-dmg.sh APP OUT.dmg}")
OUT=$(abspath "${2:?usage: make-dmg.sh APP OUT.dmg}")
STAGE=$(mktemp -d)
trap 'rm -rf "$STAGE"' EXIT
ditto "$APP" "$STAGE/CleanerEdit.app"
ln -s /Applications "$STAGE/Applications"
mkdir -p "$(dirname "$OUT")"
rm -f "$OUT"
hdiutil create -volname CleanerEdit -srcfolder "$STAGE" -fs APFS -format UDZO -quiet "$OUT"
if [[ -n "${CE_SIGN_IDENTITY:-}" ]]; then codesign --sign "$CE_SIGN_IDENTITY" --timestamp "$OUT"; fi
hdiutil verify -quiet "$OUT"
echo "Wrote $OUT ($(du -h "$OUT" | cut -f1))"
