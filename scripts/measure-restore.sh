#!/bin/bash
# PLAN 7 restored-session budgets on the Release build, sandboxed: cold start to first frame and footprint with 30
# restored tabs, one active. Writes a session of the 30 files in Fixtures/restore-30 (opened by Apple Event, as from
# Finder, so each tab gets a security-scoped bookmark), then relaunches RUNS times; each relaunch restores it and
# reports process start to first presented frame and the settled footprint. Uses its own session
# (Application Support/CleanerEdit-perf), never the user's. JSON lines on stdout and in the output file.
# Usage: scripts/measure-restore.sh [output.jsonl] [runs=3]
set -euo pipefail
cd "$(dirname "$0")/.."
# As LaunchServices does from LSEnvironment (project.yml): the binary is run directly here.
export MallocSpaceEfficient="${MallocSpaceEfficient:-1}"   # 0 to compare
OUT="${1:-build/measure-restore.jsonl}"
RUNS="${2:-3}"
APP="build/DerivedData/Build/Products/Release/CleanerEdit.app"
BIN="$APP/Contents/MacOS/CleanerEdit"
[[ -d "$APP" ]] || scripts/build.sh
scripts/gen-fixtures.sh > /dev/null
mkdir -p "$(dirname "$OUT")"
FILES=(Fixtures/restore-30/*)
for f in "${FILES[@]}"; do cat "$f" > /dev/null; done
: > "$OUT"

# Wait (up to $2 s) for process $1 to exit.
wait_exit() { for _ in $(seq 1 $(( $2 * 10 ))); do kill -0 "$1" 2>/dev/null || return 0; sleep 0.1; done; kill "$1" 2>/dev/null; return 1; }

"$BIN" --bench --session-name perf --session-reset --bench-session-make "${#FILES[@]}" >> "$OUT" 2> build/measure-restore.stderr &
PID=$!
sleep 2
# One Apple Event; a sandboxed app gets the files exactly as from Finder.
open -a "$PWD/$APP" "${FILES[@]/#/$PWD/}"
wait_exit "$PID" 60 || echo '{"event":"restoreFailed","reason":"session not written"}' >> "$OUT"

for _ in $(seq 1 "$RUNS"); do
  sleep 2
  "$BIN" --bench --session-name perf --bench-session-restore >> "$OUT" 2>> build/measure-restore.stderr &
  PID=$!
  wait_exit "$PID" 60 || echo '{"event":"restoreFailed","reason":"timeout"}' >> "$OUT"
done
cat "$OUT"
