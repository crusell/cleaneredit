# Shared by scripts/release/*.sh (sourced). Runs from the repository root; `abspath` resolves a path argument
# against the directory the script was started from.
CALLER_DIR="$PWD"
abspath() { if [[ "$1" == /* ]]; then echo "$1"; else echo "$CALLER_DIR/$1"; fi; }
cd "$(dirname "${BASH_SOURCE[0]}")/../.."
SPARKLE_BIN="build/DerivedData/SourcePackages/artifacts/sparkle/Sparkle/bin"
need_sparkle() {
  [[ -x "$SPARKLE_BIN/generate_appcast" ]] || { echo "Sparkle tools missing: run scripts/build.sh first (SwiftPM fetches them)" >&2; exit 1; }
}
need_env() {
  for v in "$@"; do
    [[ -n "${!v:-}" ]] || { echo "error: $v is not set (see docs/RELEASE.md)" >&2; exit 1; }
  done
}
