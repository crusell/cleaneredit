#!/bin/bash
# Phase 5 folder measurements (PLAN 7 folder budgets) on the Release build, sandboxed: launches the app in --bench
# mode, then opens the folder fixtures through LaunchServices (sandbox grant as from Finder). Per folder: top level
# shown, index time, footprint above the settled baseline, quick-open ranking, external create/rename/delete latency,
# find in files ("needle"). JSON lines on stdout and in the output file.
# Usage: scripts/measure-folder.sh [output.jsonl]
set -euo pipefail
cd "$(dirname "$0")/.."
# As LaunchServices does from LSEnvironment (project.yml): the binary is run directly here.
export MallocSpaceEfficient="${MallocSpaceEfficient:-1}"   # 0 to compare
OUT="${1:-build/measure-folder.jsonl}"
APP="build/DerivedData/Build/Products/Release/CleanerEdit.app"
[[ -d "$APP" ]] || scripts/build.sh
scripts/gen-fixtures.sh > /dev/null
mkdir -p "$(dirname "$OUT")"
FOLDERS=(folder-100k folder-50k-1g)
# Warm disk cache (PLAN 7): the fixtures were just written or read by earlier runs; run the script twice and use
# the second run when in doubt. (Reading 150k files with cat here took minutes on the reference machine.)
"$APP/Contents/MacOS/CleanerEdit" --bench --bench-stay > "$OUT" 2> build/measure-folder.stderr &
PID=$!
sleep 2
# One Apple Event per folder, in order (each replaces the window's folder after it is measured).
for f in "${FOLDERS[@]}"; do open -a "$PWD/$APP" "$PWD/Fixtures/$f"; sleep 1; done
for _ in $(seq 1 600); do
  grep -q '"allOpen"' "$OUT" && break
  sleep 0.5
done
footprint -p "$PID" | head -8 | sed 's/^/# /' >> "$OUT" || true
kill "$PID" 2>/dev/null || true
wait "$PID" 2>/dev/null || true
cat "$OUT"
