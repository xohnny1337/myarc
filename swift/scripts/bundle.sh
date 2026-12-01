#!/bin/bash
# Builds MyArc.app from the Swift package.
#   ./scripts/bundle.sh            release build
#   ./scripts/bundle.sh debug      debug build (faster)
# The app is ad-hoc signed, which is enough to run it locally and to get the
# WebKit entitlements. Distribution signing/notarization is a separate step.
set -euo pipefail

cd "$(dirname "$0")/.."
CONFIG="${1:-release}"
APP="build/MyArc.app"

swift build -c "$CONFIG"
BIN="$(swift build -c "$CONFIG" --show-bin-path)/MyArc"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/MyArc"
cp Resources/Info.plist "$APP/Contents/Info.plist"
[ -f ../build/icon.icns ] && cp ../build/icon.icns "$APP/Contents/Resources/icon.icns"
printf 'APPL????' > "$APP/Contents/PkgInfo"

codesign --force --sign - --entitlements Resources/MyArc.entitlements --timestamp=none "$APP" 2>/dev/null \
  || codesign --force --sign - --timestamp=none "$APP"

echo "built $APP ($(du -sh "$APP" | cut -f1))"
