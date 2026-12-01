#!/bin/bash
# Builds the app and checks the things that quietly break:
# that the window draws, that a page loads, and that the ad blocker blocks.
#
#   ./scripts/smoke-test.sh
set -euo pipefail

cd "$(dirname "$0")/.."
OUT="${TMPDIR:-/tmp}/myarc-smoke"
mkdir -p "$OUT"

./scripts/bundle.sh debug
APP="build/MyArc.app/Contents/MacOS/MyArc"

echo
echo "--- blocking and wiring ---"
"$APP" --selftest

echo
echo "--- the window draws ---"
"$APP" https://example.com --snapshot "$OUT/window.png" 6

echo
echo "--- split view draws ---"
"$APP" --split https://example.com https://developer.mozilla.org --snapshot "$OUT/split.png" 8

echo
echo "pictures in $OUT"
