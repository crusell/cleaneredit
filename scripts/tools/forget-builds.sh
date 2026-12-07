#!/bin/bash
# Unregisters this checkout's app builds from LaunchServices, so they do not show up in Finder's Open With
# or Quick Look next to the installed app (Xcode and `open -a` register every build they touch).
cd "$(dirname "$0")/../.."
LSR=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
find "$PWD/build" -name CleanerEdit.app -type d -prune 2>/dev/null | while read -r app; do
  pluginkit -r "$app/Contents/PlugIns/CleanerEditQuickLook.appex" 2>/dev/null
  "$LSR" -u "$app" 2>/dev/null
done
exit 0
