#!/bin/bash
# Phase 0 measurements (PLAN 7) on the Release build, sandboxed: launches the app binary in --bench mode
# (results are JSON lines on stdout), then opens the fixtures through LaunchServices so the sandbox grants
# access exactly as Finder "Open With" would. After all files are measured, `footprint` samples the process.
# Usage: scripts/measure.sh [output.jsonl] [extra app flags, e.g. --frames 600]
set -euo pipefail
cd "$(dirname "$0")/.."
OUT="${1:-build/measure.jsonl}"
shift || true
APP="build/DerivedData/Build/Products/Release/CleanerEdit.app"
[[ -d "$APP" ]] || scripts/build.sh
scripts/gen-fixtures.sh
mkdir -p "$(dirname "$OUT")"
# Warm the page cache so numbers are "warm disk cache" as PLAN 7 specifies (the container clone still
# starts cold: APFS clones have their own page cache).
cat Fixtures/log-1g.log Fixtures/single-line-500m.json > /dev/null
"$APP/Contents/MacOS/CleanerEdit" --bench --bench-stay "$@" > "$OUT" 2> build/measure.stderr &
PID=$!
sleep 2
open -a "$PWD/$APP" "$PWD/Fixtures/log-1g.log" "$PWD/Fixtures/single-line-500m.json"
for _ in $(seq 1 240); do
  grep -q '"allOpen"' "$OUT" && break
  sleep 0.5
done
# footprint(1): dirty memory with reclaimable graphics memory shown separately.
footprint -p "$PID" | head -8 | sed 's/^/# /' >> "$OUT" || true
kill "$PID" 2>/dev/null || true
wait "$PID" 2>/dev/null || true
cat "$OUT"
