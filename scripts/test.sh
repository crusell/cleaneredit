#!/bin/bash
# Run all tests: Swift packages (swift test) and the app's hosted unit + perf tests (xcodebuild test).
# Usage: scripts/test.sh [--perf]   (--perf also runs the EditorCore benchmarks in release)
set -euo pipefail
cd "$(dirname "$0")/.."
XCODEGEN="${XCODEGEN:-$(command -v xcodegen || echo "$HOME/.local/bin/xcodegen")}"

echo "== EditorCore (swift test)"
(cd Packages/EditorCore && swift test)

echo "== Perf gate evaluator (python)"
/usr/bin/python3 -I scripts/tools/test_perf_gate.py

if [[ "${1:-}" == "--perf" ]]; then
  echo "== EditorCore benchmarks (release)"
  (cd Packages/EditorCore && EDITORCORE_PERF=1 swift test -c release --filter CorePerfTests)
fi

echo "== App (xcodebuild test)"
"$XCODEGEN" generate --quiet
# Loopback probe for the Markdown preview's remote-load tests (counts requests; MarkdownTests reads it).
PROBE_PORT=$(python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')
python3 scripts/tools/fetch_probe.py "$PROBE_PORT" &
PROBE_PID=$!
trap 'kill $PROBE_PID 2>/dev/null' EXIT
TEST_RUNNER_CE_FETCH_PROBE_PORT=$PROBE_PORT xcodebuild -project CleanerEdit.xcodeproj -scheme CleanerEdit -configuration Debug \
  -derivedDataPath build/DerivedData -destination "platform=macOS,arch=$(uname -m)" test -quiet
echo "All tests passed"
