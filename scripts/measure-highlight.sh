#!/bin/bash
# Phase 6 highlighting measurements (PLAN 8: keystroke budget in a 10 MB source file) on the Release build,
# sandboxed: the regular per-file bench (open, scroll, keystrokes) plus the highlighting bench (full parse, tree
# footprint, paced typing with background reparses, query frames, scrolling) for 10 MB Swift, C and JS files.
# Also reports the app bundle size (PLAN 7: < 20 MB). JSON lines on stdout and in the output file.
# Usage: scripts/measure-highlight.sh [output.jsonl]
set -euo pipefail
cd "$(dirname "$0")/.."
# As LaunchServices does from LSEnvironment (project.yml): the binary is run directly here.
export MallocSpaceEfficient="${MallocSpaceEfficient:-1}"   # 0 to compare
OUT="${1:-build/measure-highlight.jsonl}"
APP="build/DerivedData/Build/Products/Release/CleanerEdit.app"
[[ -d "$APP" ]] || scripts/build.sh
scripts/gen-fixtures.sh > /dev/null
mkdir -p "$(dirname "$OUT")"
FILES=(source-10m.swift source-10m.c source-10m.js)
for f in "${FILES[@]}"; do cat "Fixtures/$f" > /dev/null; done
"$APP/Contents/MacOS/CleanerEdit" --bench --bench-stay > "$OUT" 2> build/measure-highlight.stderr &
PID=$!
sleep 2
open -a "$PWD/$APP" "${FILES[@]/#/$PWD/Fixtures/}"
for _ in $(seq 1 600); do
  grep -q '"allOpen"' "$OUT" && break
  sleep 0.5
done
footprint -p "$PID" | head -8 | sed 's/^/# /' >> "$OUT" || true
kill "$PID" 2>/dev/null || true
wait "$PID" 2>/dev/null || true
echo "{\"event\":\"bundle\",\"bundleKB\":$(du -sk "$APP" | cut -f1),\"binaryKB\":$(du -sk "$APP/Contents/MacOS" | cut -f1)}" >> "$OUT"
cat "$OUT"
