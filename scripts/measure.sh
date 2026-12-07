#!/bin/bash
# PLAN 7 measurements on the Release build, sandboxed: launches the app binary in --bench mode
# (results are JSON lines on stdout), then opens the fixtures through LaunchServices so the sandbox grants
# access exactly as Finder "Open With" would. After all files are measured, `footprint` samples the process.
# Usage: scripts/measure.sh [output.jsonl] [extra app flags, e.g. --frames 600]
set -euo pipefail
cd "$(dirname "$0")/.."
# As LaunchServices does from LSEnvironment (project.yml): the binary is run directly here.
export MallocSpaceEfficient="${MallocSpaceEfficient:-1}"   # 0 to compare
OUT="${1:-build/measure.jsonl}"
shift || true
APP="build/DerivedData/Build/Products/Release/CleanerEdit.app"
[[ -d "$APP" ]] || scripts/build.sh
scripts/gen-fixtures.sh
mkdir -p "$(dirname "$OUT")"
# Warm the page cache so numbers are "warm disk cache" as PLAN 7 specifies (the container clone still
# starts cold: APFS clones have their own page cache).
FILES=(log-1g.log single-line-500m.json text-2g.txt minified-100m.js utf16le-256m.txt)
for f in "${FILES[@]}"; do cat "Fixtures/$f" > /dev/null; done
"$APP/Contents/MacOS/CleanerEdit" --bench --bench-stay "$@" > "$OUT" 2> build/measure.stderr &
PID=$!
sleep 2
open -a "$PWD/$APP" "${FILES[@]/#/$PWD/Fixtures/}"
for _ in $(seq 1 600); do
  grep -q '"allOpen"' "$OUT" && break
  sleep 0.5
done
# footprint(1): dirty memory with reclaimable graphics memory shown separately.
footprint -p "$PID" | head -8 | sed 's/^/# /' >> "$OUT" || true
kill "$PID" 2>/dev/null || true
wait "$PID" 2>/dev/null || true
cat "$OUT"
