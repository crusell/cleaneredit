#!/bin/bash
# Run all tests: Swift packages (swift test) and the app's hosted unit + perf tests (xcodebuild test).
# Usage: scripts/test.sh [--perf]   (--perf also runs the EditorCore benchmarks in release)
set -euo pipefail
cd "$(dirname "$0")/.."
XCODEGEN="${XCODEGEN:-$(command -v xcodegen || echo "$HOME/.local/bin/xcodegen")}"

echo "== EditorCore (swift test)"
(cd Packages/EditorCore && swift test)

if [[ "${1:-}" == "--perf" ]]; then
  echo "== EditorCore benchmarks (release)"
  (cd Packages/EditorCore && EDITORCORE_PERF=1 swift test -c release --filter CorePerfTests)
fi

echo "== App (xcodebuild test)"
"$XCODEGEN" generate --quiet
xcodebuild -project CleanerEdit.xcodeproj -scheme CleanerEdit -configuration Debug \
  -derivedDataPath build/DerivedData -destination "platform=macOS,arch=$(uname -m)" test -quiet
echo "All tests passed"
