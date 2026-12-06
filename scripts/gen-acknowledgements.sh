#!/bin/bash
# Writes App/Resources/Acknowledgements.txt (Settings › Acknowledgements, PLAN 4): the license of every third-party
# component compiled into the app. Vendored code (PCRE2, sljit, tree-sitter grammars) is read from Vendor/; SwiftPM
# packages (tree-sitter, swift-cmark, Sparkle) from their resolved checkouts, so run scripts/build.sh first.
# Re-run after changing a dependency; App tests check every component is listed. Usage: scripts/gen-acknowledgements.sh
set -euo pipefail
cd "$(dirname "$0")/.."
exec /usr/bin/python3 -I scripts/tools/gen_acknowledgements.py "$PWD" App/Resources/Acknowledgements.txt
