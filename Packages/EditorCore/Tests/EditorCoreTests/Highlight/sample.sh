#!/bin/bash
# Comment
set -euo pipefail

NAME="world"
readonly COUNT=3

greet() {
  local who=$1
  echo "Hello, ${who}!" > /dev/null
}

for i in $(seq 1 "$COUNT"); do
  if [[ -n "$NAME" && $i -gt 1 ]]; then
    greet "$NAME" | grep -q 'x' || true
  fi
done
exit 0
