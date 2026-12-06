#!/bin/bash
# Phase 7 Markdown measurements (PLAN 8: keystroke budget in a 1 MB Markdown file with the preview on) on the
# Release build, sandboxed: the regular per-file bench and the highlighting bench with the preview off, then the
# Markdown bench (Bench+Markdown.swift: preview open, typing with the preview on, list Return, footprint with the
# preview open and after closing it). Also reports the app bundle size. JSON lines on stdout and in the output file.
# Usage: scripts/measure-markdown.sh [output.jsonl]
set -euo pipefail
cd "$(dirname "$0")/.."
OUT="${1:-build/measure-markdown.jsonl}"
APP="build/DerivedData/Build/Products/Release/CleanerEdit.app"
[[ -d "$APP" ]] || scripts/build.sh
scripts/gen-fixtures.sh > /dev/null
mkdir -p "$(dirname "$OUT")"
FILES=(markdown-1m.md)
for f in "${FILES[@]}"; do cat "Fixtures/$f" > /dev/null; done
"$APP/Contents/MacOS/CleanerEdit" --bench --bench-stay > "$OUT" 2> build/measure-markdown.stderr &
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
