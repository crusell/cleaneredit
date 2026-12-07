#!/bin/bash
# Hot-exit kill -9 harness (PLAN 8, Phase 2): 20 tabs incl. Untitled and dirty, SIGKILL at a random moment,
# relaunch, verify tabs, text, selections, scroll, lost typing <= one debounce interval, saves without a panel.
# Uses the sandboxed Release build and its own session (Application Support/CleanerEdit-harness), never the user's.
# Usage: scripts/hotexit-harness.sh [runs=100] [first-seed=1] [--debounce-override S] [--large FILE] [--folder]
#        [--windows W]
# Results: build/hotexit/results.jsonl (--debounce-override is a negative control: with a debounce longer than 1 s,
# runs must fail. --large Fixtures/log-1g.log adds a dirty 1 GB buffer to every run, PLAN 8 Phase 3. --folder also
# opens the files' directory as the window's folder and checks it returns, PLAN 8 Phase 5. --windows 3 opens three
# folders in three windows, moves tabs between them during the run and checks every window returns, PLAN 8 Phase 8.)
set -euo pipefail
cd "$(dirname "$0")/.."
# As LaunchServices does from LSEnvironment (project.yml): the binary is run directly here.
export MallocSpaceEfficient="${MallocSpaceEfficient:-1}"   # 0 to compare
APP="build/DerivedData/Build/Products/Release/CleanerEdit.app"
[[ -d "$APP" ]] || scripts/build.sh
mkdir -p build/hotexit Fixtures
exec /usr/bin/python3 -I scripts/hotexit_harness.py --runs "${1:-100}" --first-seed "${2:-1}" \
  --app "$PWD/$APP" --fixtures "$PWD/Fixtures" --out build/hotexit/results.jsonl "${@:3}"
