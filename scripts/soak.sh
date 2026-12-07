#!/bin/bash
# Soak test (PLAN 7): scripted editing, scrolling, tab switching, searching and Markdown preview for DURATION seconds
# on the sandboxed Release build, with autosave on (its own session, Application Support/CleanerEdit-soak). The app
# samples its footprint about every SAMPLE seconds and ends with a verdict: "soakEnd" ... "flat": true when the
# footprint after warm-up grew less than TOLERANCE MB (see EditorCore FootprintTrend). Release gate: 8 hours.
# Usage: scripts/soak.sh [duration-seconds=28800] [output.jsonl] [sample-seconds=60] [tolerance-MB=3]
# Example (15 minutes): scripts/soak.sh 900 build/soak-15m.jsonl 30
set -euo pipefail
cd "$(dirname "$0")/.."
# As LaunchServices does from LSEnvironment (project.yml): the binary is run directly here.
export MallocSpaceEfficient="${MallocSpaceEfficient:-1}"   # 0 to compare
DURATION="${1:-28800}"
OUT="${2:-build/soak.jsonl}"
SAMPLE="${3:-60}"
TOLERANCE="${4:-3}"
APP="build/DerivedData/Build/Products/Release/CleanerEdit.app"
[[ -d "$APP" ]] || scripts/build.sh
scripts/gen-fixtures.sh > /dev/null
mkdir -p "$(dirname "$OUT")"
# Large (mapped), long-line, Markdown and highlighted source files: every cache the editor has gets exercised.
# Not the 10 MB sources: their syntax trees are hundreds of MB of malloc (Phase 6), which is returned to malloc but
# not to the system when dropped, so footprint samples would measure malloc's high-water mark, not leaks.
FILES=(Fixtures/log-1g.log Fixtures/markdown-1m.md Fixtures/minified-100m.js Fixtures/restore-30/file-05.swift
       Fixtures/restore-30/file-11.c Fixtures/restore-30/file-02.js Fixtures/restore-30/file-08.md
       Fixtures/restore-30/file-09.log)
"$APP/Contents/MacOS/CleanerEdit" --bench --session-name soak --session-reset --soak "$DURATION" \
  --soak-files "${#FILES[@]}" --soak-sample "$SAMPLE" --soak-tolerance "$TOLERANCE" > "$OUT" 2> build/soak.stderr &
PID=$!
sleep 2
open -a "$PWD/$APP" "${FILES[@]/#/$PWD/}"
# The app quits by itself after DURATION; allow generous slack for the final sample and slow cycles.
DEADLINE=$(( $(date +%s) + DURATION + 600 ))
while kill -0 "$PID" 2>/dev/null; do
  if (( $(date +%s) > DEADLINE )); then echo '{"event":"soakFailed","reason":"timeout"}' >> "$OUT"; kill "$PID"; break; fi
  sleep 5
done
wait "$PID" 2>/dev/null || true
grep '"soakEnd"' "$OUT" || { echo "soak: no verdict" >&2; exit 1; }
grep -q '"flat":true' "$OUT"
