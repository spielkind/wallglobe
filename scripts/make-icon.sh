#!/usr/bin/env bash
# Renders Resources/AppIcon.icon (Icon Composer) to docs/images/icon.png for the README.
# The app itself gets the icon from actool in scripts/build.sh. Needs Xcode.
set -euo pipefail
cd "$(dirname "$0")/.."

ICTOOL="$(xcode-select -p)/../Applications/Icon Composer.app/Contents/Executables/ictool"
"$ICTOOL" Resources/AppIcon.icon --export-image --output-file docs/images/icon.png --platform macOS \
  --rendition Default --width 256 --height 256 --scale 2 >/dev/null
echo "✓ docs/images/icon.png"
