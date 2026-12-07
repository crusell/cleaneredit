#!/bin/bash
# Notarizes a signed DMG (or zip) with Apple and staples the ticket (PLAN 4). Needs a notarytool keychain profile:
#   xcrun notarytool store-credentials "$CE_NOTARY_PROFILE" --apple-id ... --team-id ... --password <app-specific>
# Usage (after `source scripts/release/env.sh`): scripts/release/notarize.sh build/release/CleanerEdit-1.0.0.dmg
set -euo pipefail
source "$(dirname "$0")/common.sh"
FILE=$(abspath "${1:?usage: notarize.sh FILE.dmg}")
need_env CE_NOTARY_PROFILE
xcrun notarytool submit "$FILE" --keychain-profile "$CE_NOTARY_PROFILE" --wait
xcrun stapler staple "$FILE"
xcrun stapler validate "$FILE"
# Gatekeeper's view of the app inside, as on a user's machine.
MNT=$(mktemp -d)
hdiutil attach -nobrowse -readonly -mountpoint "$MNT" "$FILE" -quiet
spctl --assess --type execute --verbose=2 "$MNT/CleanerEdit.app" || { hdiutil detach "$MNT" -quiet; exit 1; }
hdiutil detach "$MNT" -quiet
echo "Notarized and stapled $FILE"
