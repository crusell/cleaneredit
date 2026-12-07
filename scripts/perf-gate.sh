#!/bin/bash
# Release perf gate (PLAN 7 "Gate"): every PLAN 7 budget, measured on the sandboxed Release build, judged and written
# to docs/perf-results.md (pass/fail per budget). A missed budget blocks the release (PLAN 3.12).
# Runs: build, fixtures, scripts/measure.sh (+ idle), measure-folder.sh, measure-highlight.sh, measure-markdown.sh,
# measure-windows.sh, measure-restore.sh, the hot-exit harness (autosave main-thread time) and the EditorCore
# benchmarks. Raw files go to build/perf-gate/. Takes about 20-30 minutes; the fixtures need about 6 GB of disk.
# Usage: scripts/perf-gate.sh [report=docs/perf-results.md] [harness-runs=5]
# CE_BENCH_OFFSCREEN=1 renders offscreen (frames timed by GPU completion), for example over Screen Sharing.
# Exit status: 0 if every budget passes, 1 otherwise (the report is written either way).
set -uo pipefail
cd "$(dirname "$0")/.."
REPORT="${1:-docs/perf-results.md}"
RUNS="${2:-5}"
D=build/perf-gate
rm -rf "$D"
mkdir -p "$D"
step() { echo "== $*" >&2; }

step build;            scripts/build.sh || exit 1
step fixtures;         scripts/gen-fixtures.sh > /dev/null || exit 1
step measure;          scripts/measure.sh "$D/measure.jsonl" --bench-idle 10 > /dev/null
step folders;          scripts/measure-folder.sh "$D/folder.jsonl" > /dev/null
step highlighting;     scripts/measure-highlight.sh "$D/highlight.jsonl" > /dev/null
# Baseline for find in files: grep over the same files, and whether an on-access scanner slows every open.
step "grep baseline"
SCANNER=""; pgrep -q wdavdaemon && SCANNER="Microsoft Defender"
T0=$(python3 -c 'import time; print(time.time())')
grep -rF "cleaneredit-baseline-needle" Fixtures/folder-50k-1g > /dev/null
GREP_MS=$(python3 -c "import time; print(round((time.time() - $T0) * 1000, 1))")
echo "{\"event\": \"baseline\", \"grepMs\": $GREP_MS, \"scanner\": \"$SCANNER\"}" > "$D/baseline.jsonl"
step markdown;         scripts/measure-markdown.sh "$D/markdown.jsonl" > /dev/null
step windows;          scripts/measure-windows.sh "$D/windows.jsonl" 4 > /dev/null
step restore;          scripts/measure-restore.sh "$D/restore.jsonl" 3 > /dev/null
step "hot-exit harness ($RUNS runs)"
scripts/hotexit-harness.sh "$RUNS" 1 > "$D/hotexit.log" 2>&1
cp build/hotexit/results.jsonl "$D/hotexit.jsonl" 2>/dev/null
step "EditorCore benchmarks"
(cd Packages/EditorCore && EDITORCORE_PERF=1 swift test -c release --filter CorePerfTests) > "$D/core.log" 2>&1

MACHINE="$(sysctl -n hw.model) ($(sysctl -n machdep.cpu.brand_string)), macOS $(sw_vers -productVersion)"
scripts/tools/forget-builds.sh
step report
/usr/bin/python3 -I scripts/tools/perf_gate.py "$D" "$REPORT" --machine "$MACHINE"
