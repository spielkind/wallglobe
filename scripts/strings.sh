#!/usr/bin/env bash
# Updates Resources/Localizable.xcstrings from the source code: new strings are added, unused ones
# marked stale. Translate new entries in Xcode or in the JSON. Needs Xcode.
set -euo pipefail
cd "$(dirname "$0")/.."
OUT=$(mktemp -d)
trap 'rm -rf "$OUT"' EXIT
swift build -c release --build-system swiftbuild \
  -Xswiftc -emit-localized-strings -Xswiftc -emit-localized-strings-path -Xswiftc "$OUT" >/dev/null
xcrun xcstringstool sync Resources/Localizable.xcstrings --stringsdata "$OUT"/*.stringsdata
echo "✓ Resources/Localizable.xcstrings"
