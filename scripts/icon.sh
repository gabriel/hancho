#!/bin/bash
# Regenerate the checked-in macOS icon from the vector source with librsvg.
set -euo pipefail
cd -P "$(dirname "$0")/.."
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
mkdir "$work/Hancho.iconset"
for size in 16 32 128 256 512; do
  rsvg-convert -w "$size" -o "$work/Hancho.iconset/icon_${size}x${size}.png" Resources/Hancho.svg
  rsvg-convert -w "$((size * 2))" -o "$work/Hancho.iconset/icon_${size}x${size}@2x.png" Resources/Hancho.svg
done
iconutil --convert icns "$work/Hancho.iconset" -o Resources/Hancho.icns
