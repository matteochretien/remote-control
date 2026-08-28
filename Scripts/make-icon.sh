#!/usr/bin/env bash
#
# Render Resources/AppIcon.icns from Scripts/AppIconArt.swift.
#
# The icon is drawn in code, so it is regenerated rather than edited. Three
# designs live in the art file; pass the one you want:
#
#   Scripts/make-icon.sh            # folder over the network (default)
#   Scripts/make-icon.sh transfer   # upload / download arrows
#   Scripts/make-icon.sh remote     # the app's name, literally
#
# make-app.sh copies the result into the bundle; re-run that to see it change.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CONCEPT="${1:-folder}"
cd "$ROOT"

WORK="$(mktemp -d)/AppIcon.iconset"
trap 'rm -rf "$(dirname "$WORK")"' EXIT
mkdir -p "$WORK" Resources

echo "▸ Drawing icon ($CONCEPT)…"
swift Scripts/AppIconArt.swift "$CONCEPT" "$WORK"

echo "▸ Packing .icns…"
iconutil --convert icns "$WORK" --output Resources/AppIcon.icns

echo "✓ Wrote Resources/AppIcon.icns"
