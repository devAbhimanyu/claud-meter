#!/bin/bash
# Build ClaudeMeter.app without Xcode: SwiftPM release build + hand-assembled bundle.
set -euo pipefail
cd "$(dirname "$0")/.."

swift build -c release

APP="build/ClaudeMeter.app"
BIN=".build/release/ClaudeMeter"
RES_BUNDLE=".build/release/ClaudeMeter_ClaudeMeter.bundle"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/ClaudeMeter"
cp scripts/Info.plist "$APP/Contents/Info.plist"
# Bundle.module resolves against Contents/Resources/ in a bundled app.
if [ -d "$RES_BUNDLE" ]; then
	cp -R "$RES_BUNDLE" "$APP/Contents/Resources/"
fi
# Hardened Runtime: no Developer ID on this machine, so the signature stays ad-hoc
# and none of this is notarizable — but the flag costs nothing, doesn't block the
# /usr/bin/security spawn, and leaves the bundle correct if a cert ever appears.
codesign --force --options runtime --sign - "$APP"
echo "Built $APP"
