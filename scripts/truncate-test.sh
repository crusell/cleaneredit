#!/bin/bash
# Truncation safety (PLAN 8 Phase 3 exit criterion: truncating the original from another process does not crash
# the app). Runs the sandboxed Release build in --truncate-probe mode (App/Sources/TruncationProbe.swift) on:
#   1. apfs-clone:     a 1 GB file on APFS, cloned into the container as usual,
#   2. apfs-in-place:  the same with --no-clone (the fallback path, mapped in place),
#   3. exfat-in-place: a 300 MB file on an ExFAT disk image (cloning fails across volumes, the real fallback; the
#                      image is remounted first so no page is cached, which makes vanished pages fault: SIGBUS
#                      without the map guard).
# For each, the file is opened by Apple Event, the probe edits it and reports ready, this script truncates the file
# to 0 bytes from the shell, and the probe then reads the whole buffer, counts matches, and tries to save.
# Pass: the probe reports probeDone (no crash); in the ExFAT case the buffer reports lost pages and refuses to save.
# Usage: scripts/truncate-test.sh [output.jsonl]
set -euo pipefail
cd "$(dirname "$0")/.."
# As LaunchServices does from LSEnvironment (project.yml): the binary is run directly here.
export MallocSpaceEfficient="${MallocSpaceEfficient:-1}"   # 0 to compare
OUT="${1:-build/truncate.jsonl}"
APP="build/DerivedData/Build/Products/Release/CleanerEdit.app"
BIN="$APP/Contents/MacOS/CleanerEdit"
[[ -d "$APP" ]] || scripts/build.sh
scripts/gen-fixtures.sh > /dev/null
mkdir -p "$(dirname "$OUT")" Fixtures/truncate
: > "$OUT"
FAIL=0

probe() {   # name file [app flags]
  local name="$1" file="$2"; shift 2
  local log="build/truncate-$name.jsonl"
  "$BIN" --truncate-probe "$@" > "$log" 2> "build/truncate-$name.stderr" &
  local pid=$!
  sleep 1.5
  open -a "$PWD/$APP" "$file"
  for _ in $(seq 1 300); do grep -q probeReady "$log" && break; sleep 0.1; done
  : > "$file"                                   # truncate from another process
  local status=0
  wait "$pid" || status=$?
  local done_line
  done_line=$(grep probeDone "$log" || true)
  if [[ -z "$done_line" || $status -ne 0 ]]; then
    echo "{\"case\":\"$name\",\"pass\":false,\"exit\":$status}" | tee -a "$OUT"
    FAIL=1
  else
    echo "{\"case\":\"$name\",\"pass\":true,\"exit\":$status,\"ready\":$(grep probeReady "$log"),\"done\":$done_line}" | tee -a "$OUT"
  fi
}

cp -c Fixtures/log-1g.log Fixtures/truncate/apfs-clone.log
probe apfs-clone "$PWD/Fixtures/truncate/apfs-clone.log"
cp -c Fixtures/log-1g.log Fixtures/truncate/apfs-in-place.log
probe apfs-in-place "$PWD/Fixtures/truncate/apfs-in-place.log" --no-clone

IMG="build/truncate-exfat.sparseimage"
rm -f "$IMG"
hdiutil create -quiet -size 400m -fs ExFAT -type SPARSE -volname CETRUNC "$IMG"
MNT=$(hdiutil attach -nobrowse "$IMG" | tail -1 | awk -F'\t' '{print $NF}')
head -c 314572800 Fixtures/log-1g.log > "$MNT/exfat.log"
hdiutil detach -quiet "$MNT"
MNT=$(hdiutil attach -nobrowse "$IMG" | tail -1 | awk -F'\t' '{print $NF}')
probe exfat-in-place "$MNT/exfat.log"
hdiutil detach -quiet "$MNT" || hdiutil detach -force -quiet "$MNT"
rm -f "$IMG" Fixtures/truncate/*.log
exit $FAIL
