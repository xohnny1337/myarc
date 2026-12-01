#!/bin/bash
# Packs MyArc.app into a DMG with the usual drag-to-Applications layout.
#
#   ./scripts/dmg.sh [app] [output.dmg]
set -euo pipefail

cd "$(dirname "$0")/.."
APP="${1:-build/MyArc.app}"
OUT="${2:-build/MyArc.dmg}"

[ -d "$APP" ] || { echo "no app at $APP — run scripts/bundle.sh first" >&2; exit 1; }

STAGE="$(mktemp -d)"
trap 'rm -rf "$STAGE"' EXIT
cp -R "$APP" "$STAGE/"
ln -s /Applications "$STAGE/Applications"

rm -f "$OUT"
mkdir -p "$(dirname "$OUT")"
# UDZO: compressed and read-only, which is what a download should be.
hdiutil create -volname MyArc -srcfolder "$STAGE" -ov -format UDZO "$OUT" > /dev/null

echo "built $OUT ($(du -sh "$OUT" | cut -f1))"
