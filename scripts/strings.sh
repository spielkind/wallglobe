#!/usr/bin/env bash
# Updates Resources/Localizable.xcstrings from the source code: new strings are added, unused ones
# marked stale. Translate new entries in Xcode or in the JSON. Needs Xcode.
# The Siri/Spotlight phrases (AppShortcutsProvider) are translated by hand in
# Resources/AppShortcuts.xcstrings; scripts/build.sh fails if one is missing there.
set -euo pipefail
cd "$(dirname "$0")/.."
OUT=$(mktemp -d)
trap 'rm -rf "$OUT"' EXIT
xcrun swift build -c release --build-system swiftbuild \
  -Xswiftc -emit-localized-strings -Xswiftc -emit-localized-strings-path -Xswiftc "$OUT" >/dev/null
xcrun xcstringstool sync Resources/Localizable.xcstrings --stringsdata "$OUT"/*.stringsdata
echo "✓ Resources/Localizable.xcstrings"
