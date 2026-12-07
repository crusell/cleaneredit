#!/bin/bash
# Generates the Sparkle appcast (PLAN 4: EdDSA-signed, attached to the GitHub release) for the update archives in
# DIR (notarized DMGs, optionally with same-named .md/.html release notes). Sparkle's generate_appcast signs each
# archive with the private EdDSA key (keychain account CE_SPARKLE_ACCOUNT, or CE_ED_KEY_FILE) and writes
# DIR/appcast.xml.
#   CE_DOWNLOAD_URL_PREFIX   where the DMGs are downloaded from, e.g.
#                            https://github.com/<owner>/CleanerEdit/releases/download/v1.0.0/
#   CE_SPARKLE_ACCOUNT       keychain account of the private key (scripts/release/env.sh)
#   CE_ED_KEY_FILE           optional: private key file (generate_keys -x), used instead of the keychain
# Usage: scripts/release/make-appcast.sh DIR
set -euo pipefail
source "$(dirname "$0")/common.sh"
DIR=$(abspath "${1:?usage: make-appcast.sh DIR}")
need_env CE_DOWNLOAD_URL_PREFIX
need_sparkle
KEY=()
if [[ -n "${CE_ED_KEY_FILE:-}" ]]; then KEY=(--ed-key-file "$CE_ED_KEY_FILE")
else need_env CE_SPARKLE_ACCOUNT; KEY=(--account "$CE_SPARKLE_ACCOUNT"); fi
# ${KEY[@]+...}: bash 3.2 (macOS /bin/bash) treats an empty array as unbound under set -u.
# Release notes (.md) are uploaded next to the DMG, so they share its URL prefix.
"$SPARKLE_BIN/generate_appcast" ${KEY[@]+"${KEY[@]}"} --download-url-prefix "$CE_DOWNLOAD_URL_PREFIX" \
  --release-notes-url-prefix "$CE_DOWNLOAD_URL_PREFIX" --maximum-deltas 0 "$DIR"
grep -q 'sparkle:edSignature' "$DIR/appcast.xml" || { echo "error: appcast has no EdDSA signatures" >&2; exit 1; }
echo "Wrote $DIR/appcast.xml"
