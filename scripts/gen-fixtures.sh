#!/bin/bash
# Write test fixtures to Fixtures/ (gitignored, PLAN 7): 1 GB log, 500 MB single-line JSON, 2 GB text, 100 MB
# minified JS, 256 MB UTF-16 LE, 10 MB Swift/C/JS sources, encoding corpus, folder trees (100k small files; 50k
# files, ~1 GB).
# Existing files of the right size are kept. Usage: scripts/gen-fixtures.sh [--force]
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p Fixtures
exec /usr/bin/python3 -I scripts/gen_fixtures.py Fixtures "$@"
