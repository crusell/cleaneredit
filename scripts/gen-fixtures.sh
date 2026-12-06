#!/bin/bash
# Write test fixtures to Fixtures/ (gitignored, PLAN 7): 1 GB log, 500 MB single-line JSON, encoding corpus.
# Existing files of the right size are kept. Usage: scripts/gen-fixtures.sh [--force]
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p Fixtures
exec /usr/bin/python3 -I scripts/gen_fixtures.py Fixtures "$@"
