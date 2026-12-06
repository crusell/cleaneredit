#!/bin/bash
# Phase 0 sandbox spikes on the Release build (hardened runtime + sandbox):
#   1. --spike-prepare: a file and a folder are opened through LaunchServices (sandbox grants access like
#      Finder "Open With"); the app creates security-scoped bookmarks, clones the file into its container,
#      runs PCRE2 with JIT and checks a local Sparkle test appcast served on 127.0.0.1.
#   2. --spike-resolve: a fresh launch with no Apple Event must be denied direct access and regain it by
#      resolving the stored bookmarks.
# Results are JSON lines. Usage: scripts/spikes.sh [output.jsonl]
set -euo pipefail
cd "$(dirname "$0")/.."
OUT="${1:-build/spikes.jsonl}"
APP="build/DerivedData/Build/Products/Release/CleanerEdit.app"
BIN="$APP/Contents/MacOS/CleanerEdit"
[[ -d "$APP" ]] || scripts/build.sh
mkdir -p "$(dirname "$OUT")" Fixtures/spike/folder Fixtures/spike/feed
echo "bookmark spike file $(date)" > Fixtures/spike/file.txt
echo "inside folder" > Fixtures/spike/folder/a.txt
echo "inside folder" > Fixtures/spike/folder/b.txt

# Local test appcast advertising a newer version than the app (0.0.1 / build 1).
cat > Fixtures/spike/feed/appcast.xml <<'XML'
<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
  <channel>
    <title>CleanerEdit test feed</title>
    <item>
      <title>Version 9.9.9</title>
      <sparkle:version>999</sparkle:version>
      <sparkle:shortVersionString>9.9.9</sparkle:shortVersionString>
      <sparkle:minimumSystemVersion>26.0</sparkle:minimumSystemVersion>
      <enclosure url="http://127.0.0.1:8765/CleanerEdit-9.9.9.zip" length="1" type="application/octet-stream"
                 sparkle:edSignature="AAAA"/>
    </item>
  </channel>
</rss>
XML
/usr/bin/python3 -I -m http.server 8765 --bind 127.0.0.1 --directory Fixtures/spike/feed > build/spike-http.log 2>&1 &
HTTP=$!
trap 'kill $HTTP 2>/dev/null || true' EXIT
sleep 1

: > "$OUT"
"$BIN" --spike-prepare --sparkle-feed "http://127.0.0.1:8765/appcast.xml" >> "$OUT" 2> build/spike-prepare.stderr &
PID=$!
sleep 2
open -a "$PWD/$APP" "$PWD/Fixtures/spike/file.txt" "$PWD/Fixtures/spike/folder"
wait $PID || true

"$BIN" --spike-resolve >> "$OUT" 2> build/spike-resolve.stderr || true
cat "$OUT"
echo "# appcast requests:"; grep -c "GET /appcast.xml" build/spike-http.log || true
