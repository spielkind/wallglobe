#!/usr/bin/env bash
# Makes the web-sized images in site/images from docs/images. Run it after changing the icon or the
# screenshots there. Needs macOS (sips) and cwebp (Homebrew: webp).
set -euo pipefail
cd "$(dirname "$0")/../docs/images"
OUT=../../site/images
mkdir -p "$OUT"

for mode in light dark; do
  cwebp -quiet -q 82 "menu-$mode.png" -o "$OUT/menu-$mode.webp"
  # Without the General section below, which shows the version the screenshot was made with
  cwebp -quiet -q 85 -crop 0 0 960 1296 "settings-$mode.png" -o "$OUT/settings-$mode.webp"
done
cwebp -quiet -q 72 eye-of-the-sahara.jpg -o "$OUT/desktop-light.webp"
cwebp -quiet -q 72 iss-night.jpg -o "$OUT/desktop-dark.webp"
cwebp -quiet -q 90 -resize 256 256 icon.png -o "$OUT/icon.webp"
sips -z 180 180 icon.png --out "$OUT/icon.png" >/dev/null
sips -c 630 1200 -s formatOptions 65 eye-of-the-sahara.jpg --out "$OUT/og.jpg" >/dev/null
echo "✓ site/images"
