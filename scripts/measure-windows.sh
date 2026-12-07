#!/bin/bash
# PLAN 8 Phase 8 memory check on the Release build, sandboxed: the first empty window's settled footprint, then
# N more empty windows one at a time (footprint after each settles), then all extra windows minimized (drawables
# released) and shown again. JSON lines on stdout; `footprint` samples the process at the end.
# Usage: scripts/measure-windows.sh [output.jsonl] [windows=4]
set -euo pipefail
cd "$(dirname "$0")/.."
# As LaunchServices does from LSEnvironment (project.yml): the binary is run directly here.
export MallocSpaceEfficient="${MallocSpaceEfficient:-1}"   # 0 to compare
OUT="${1:-build/measure-windows.jsonl}"
N="${2:-4}"
APP="build/DerivedData/Build/Products/Release/CleanerEdit.app"
[[ -d "$APP" ]] || scripts/build.sh
mkdir -p "$(dirname "$OUT")"
"$APP/Contents/MacOS/CleanerEdit" --bench --bench-stay --bench-windows "$N" > "$OUT" 2> build/measure-windows.stderr &
PID=$!
for _ in $(seq 1 240); do
  grep -q '"allOpen"' "$OUT" && break
  sleep 0.5
done
footprint -p "$PID" | head -8 | sed 's/^/# /' >> "$OUT" || true
kill "$PID" 2>/dev/null || true
wait "$PID" 2>/dev/null || true
cat "$OUT"
