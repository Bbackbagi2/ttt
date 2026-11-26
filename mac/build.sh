#!/bin/zsh
set -euo pipefail

repo="$(cd "$(dirname "$0")/.." && pwd)"
destination="${1:-$repo/dist}"
app="$destination/TTT Sync.app"
mkdir -p "$destination"
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp "$repo/mac/Info.plist" "$app/Contents/Info.plist"
cp "$repo/tools/local_sync.py" "$app/Contents/Resources/local_sync.py"
CLANG_MODULE_CACHE_PATH=/private/tmp/ttt-clang-cache \
SWIFT_MODULE_CACHE_PATH=/private/tmp/ttt-swift-cache \
xcrun swiftc -parse-as-library -O -target "$(uname -m)-apple-macos13.0" -framework AppKit \
  "$repo/mac/TTTSync.swift" -o "$app/Contents/MacOS/TTTSync"

cp "$repo/mac/TTTSync.icns" "$app/Contents/Resources/TTTSync.icns"
codesign --force --sign - "$app"
ditto -c -k --sequesterRsrc --keepParent "$app" "$destination/TTT Sync.zip"
echo "$app"
echo "$destination/TTT Sync.zip"
