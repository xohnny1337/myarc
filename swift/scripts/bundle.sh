#!/bin/bash
# Builds MyArc.app from the Swift package.
#
#   ./scripts/bundle.sh                 release build for this Mac
#   ./scripts/bundle.sh debug           faster build, for working
#   ./scripts/bundle.sh release arm64   build for one architecture
#   ./scripts/bundle.sh release universal
#
# Signing: ad-hoc by default, which is enough to run it here. Set IDENTITY to
# a Developer ID to sign properly; that also turns on the hardened runtime,
# which notarization requires.
set -euo pipefail

cd "$(dirname "$0")/.."
CONFIG="${1:-release}"
ARCH="${2:-$(uname -m)}"
IDENTITY="${IDENTITY:--}"
APP="${APP:-build/MyArc.app}"

case "$ARCH" in
  arm64) FLAGS=(--arch arm64) ;;
  x86_64 | x64) FLAGS=(--arch x86_64) ;;
  universal) FLAGS=(--arch arm64 --arch x86_64) ;;
  *) echo "unknown architecture: $ARCH (arm64, x86_64 or universal)" >&2; exit 1 ;;
esac

swift build -c "$CONFIG" "${FLAGS[@]}"
BIN="$(swift build -c "$CONFIG" "${FLAGS[@]}" --show-bin-path)/MyArc"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/MyArc"
cp Resources/Info.plist "$APP/Contents/Info.plist"
[ -f ../build/icon.icns ] && cp ../build/icon.icns "$APP/Contents/Resources/icon.icns"
printf 'APPL????' > "$APP/Contents/PkgInfo"

# A release carries the version the workflow set; a local build says 0.0.0 so
# it never looks newer than what's published.
if [ -n "${MYARC_VERSION:-}" ]; then
  /usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $MYARC_VERSION" "$APP/Contents/Info.plist"
  /usr/libexec/PlistBuddy -c "Set :CFBundleVersion $MYARC_VERSION" "$APP/Contents/Info.plist"
fi

if [ "$IDENTITY" = "-" ]; then
  codesign --force --sign - --timestamp=none "$APP"
else
  # Hardened runtime and a secure timestamp: both are required before Apple
  # will notarize it.
  codesign --force --options runtime --timestamp \
    --entitlements Resources/MyArc.entitlements \
    --sign "$IDENTITY" "$APP"
  codesign --verify --strict --verbose=2 "$APP"
fi

echo "built $APP ($(du -sh "$APP" | cut -f1), $ARCH, $(codesign -dv "$APP" 2>&1 | grep -c Authority || true) signing authorities)"
