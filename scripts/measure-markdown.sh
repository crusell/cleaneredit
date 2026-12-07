#!/bin/bash
# Phase 7 Markdown measurements (PLAN 8: keystroke budget in a 1 MB Markdown file with the preview on) on the
# Release build, sandboxed: the regular per-file bench and the highlighting bench with the preview off, then the
# Markdown bench (Bench+Markdown.swift: preview open, typing with the preview on, list Return, footprint with the
# preview open and after closing it). Also reports the app bundle size. JSON lines on stdout and in the output file.
# Usage: scripts/measure-markdown.sh [output.jsonl]
set -euo pipefail
cd "$(dirname "$0")/.."
# As LaunchServices does from LSEnvironment (project.yml): the binary is run directly here.
export MallocSpaceEfficient="${MallocSpaceEfficient:-1}"   # 0 to compare
OUT="${1:-build/measure-markdown.jsonl}"
APP="build/DerivedData/Build/Products/Release/CleanerEdit.app"
[[ -d "$APP" ]] || scripts/build.sh
scripts/gen-fixtures.sh > /dev/null
mkdir -p "$(dirname "$OUT")"
FILES=(markdown-1m.md)
for f in "${FILES[@]}"; do cat "Fixtures/$f" > /dev/null; done
webkit_pids() { pgrep -f 'com.apple.WebKit.(WebContent|Networking|GPU)' | sort; }
BEFORE=$(webkit_pids)
EXTRA=$(mktemp)          # our lines; the app still writes to $OUT at its own offset
"$APP/Contents/MacOS/CleanerEdit" --bench --bench-stay > "$OUT" 2> build/measure-markdown.stderr &
PID=$!
sleep 2
open -a "$PWD/$APP" "${FILES[@]/#/$PWD/Fixtures/}"
# While the preview is open: footprint of the WebKit processes that started with it (not in the app's own number).
for _ in $(seq 1 600); do
  grep -q '"previewOpen"' "$OUT" && break
  sleep 0.5
done
NEW=$(comm -13 <(echo "$BEFORE") <(webkit_pids) | tr '\n' ' ')
for p in $NEW; do
  echo "{\"event\":\"webkitProcess\",\"pid\":$p,\"name\":\"$(ps -o comm= -p "$p" | xargs basename)\",\"footprint\":\"$(footprint -p "$p" 2>/dev/null | grep -o 'Footprint: [0-9.]* [KMG]B' | head -1)\"}" >> "$EXTRA"
done
for _ in $(seq 1 600); do
  grep -q '"allOpen"' "$OUT" && break
  sleep 0.5
done
LEFT=""
for p in $NEW; do kill -0 "$p" 2>/dev/null && LEFT="$LEFT $p"; done
echo "{\"event\":\"webkitAfterClose\",\"stillRunning\":\"${LEFT# }\"}" >> "$EXTRA"
footprint -p "$PID" | head -8 | sed 's/^/# /' >> "$OUT" || true
kill "$PID" 2>/dev/null || true
wait "$PID" 2>/dev/null || true
cat "$EXTRA" >> "$OUT"
rm -f "$EXTRA"
echo "{\"event\":\"bundle\",\"bundleKB\":$(du -sk "$APP" | cut -f1),\"binaryKB\":$(du -sk "$APP/Contents/MacOS" | cut -f1)}" >> "$OUT"
cat "$OUT"
