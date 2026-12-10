#!/usr/bin/env bash
# Builds Wallglobe.app from source.
#   scripts/build.sh            build build/app.noindex/Wallglobe.app
#   scripts/build.sh install    build, move to /Applications and launch
#   scripts/build.sh dist       build and package build/Wallglobe-<version>.zip
# Env: VERSION (default: from Resources/Info.plist), BUILD_NUMBER, UNIVERSAL=1 (arm64 + x86_64;
#      default: this Mac's architecture)
set -euo pipefail

cd "$(dirname "$0")/.."
if ! xcrun --find actool >/dev/null 2>&1; then
  echo "error: needs Xcode 26 or later (the Command Line Tools lack SwiftUI's macros and actool)." >&2
  echo "       Install it from the App Store, then: sudo xcode-select -s /Applications/Xcode.app" >&2
  exit 1
fi
# *.noindex: Spotlight and Launchpad ignore the build output, so only /Applications/Wallglobe.app shows up
APP=build/app.noindex/Wallglobe.app
BUNDLE_ID=$(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' Resources/Info.plist)
PLIST=Resources/Info.plist
VERSION=${VERSION:-$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$PLIST")}
BUILD_NUMBER=${BUILD_NUMBER:-$(git rev-list --count HEAD 2>/dev/null || echo 1)}

if [[ "${UNIVERSAL:-0}" == 1 ]]; then archs=(--arch arm64 --arch x86_64); else archs=(--arch "$(uname -m)"); fi

echo "→ Building Wallglobe $VERSION ($BUILD_NUMBER)"
# Swift Build (the default since Swift 6.2) also writes the constant values App Intents need
swift build -c release --build-system swiftbuild --scratch-path .build "${archs[@]}" --product Wallglobe
BIN=$(swift build -c release --build-system swiftbuild --scratch-path .build "${archs[@]}" --show-bin-path)/Wallglobe

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/Wallglobe"
cp "$PLIST" "$APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set CFBundleShortVersionString $VERSION" -c "Set CFBundleVersion $BUILD_NUMBER" "$APP/Contents/Info.plist"

# App icon (Liquid Glass): compiles the Icon Composer file into Assets.car + AppIcon.icns and adds the
# icon keys actool reports (CFBundleIconFile, CFBundleIconName) to Info.plist
xcrun actool Resources/AppIcon.icon --compile "$APP/Contents/Resources" \
  --app-icon AppIcon --platform macosx --minimum-deployment-target 26.0 \
  --output-partial-info-plist build/icon-info.plist --output-format human-readable-text \
  --errors --warnings
/usr/libexec/PlistBuddy -c "Merge build/icon-info.plist" "$APP/Contents/Info.plist"
plutil -lint "$APP/Contents/Info.plist"

# Translations: the String Catalogs become <lang>.lproj/*.strings (UI texts and Siri/Spotlight phrases)
for catalog in Resources/Localizable.xcstrings Resources/AppShortcuts.xcstrings; do
  xcrun xcstringstool compile "$catalog" --output-directory "$APP/Contents/Resources"
done

# Shortcuts actions: Xcode extracts their metadata from the compiler's constant values at build time;
# without Metadata.appintents the system doesn't know the app has any
ARCH=${archs[1]}
# (the intermediates' location differs between Swift Build versions, so it is searched for)
find .build -type f -name '*.swiftconstvalues' -path "*/Release/*" -path "*/Objects-normal/$ARCH/*" \
  -path '*Wallglobe*' ! -path '*Tests*' ! -path '*testable*' > build/constvalues.txt
[[ -s build/constvalues.txt ]] || { echo "error: no .swiftconstvalues for App Intents under .build" >&2; exit 1; }
find "$PWD/Sources/Wallglobe" -name '*.swift' > build/sources.txt
xcrun appintentsmetadataprocessor --force --quiet-warnings \
  --output "$APP/Contents/Resources" --module-name Wallglobe \
  --toolchain-dir "$(dirname "$(dirname "$(dirname "$(xcrun --find swiftc)")")")" \
  --sdk-root "$(xcrun --show-sdk-path)" --xcode-version "$(xcodebuild -version | awk '/Build version/ {print $3}')" \
  --platform-family macOS --deployment-target 26.0 --target-triple "$ARCH-apple-macos26.0" \
  --binary-file "$APP/Contents/MacOS/Wallglobe" \
  --source-file-list build/sources.txt --swift-const-vals-list build/constvalues.txt
for intent in SetImageOfTheDayIntent SetRandomWallpaperIntent RefreshIntent FavoriteCurrentWallpaperIntent \
  GetCurrentWallpaperIntent; do
  grep -q "$intent" "$APP/Contents/Resources/Metadata.appintents/extract.actionsdata" \
    || { echo "error: App Intents metadata is missing $intent" >&2; exit 1; }
done

# Local symbols aren't needed at runtime: about half the binary size
strip -x "$APP/Contents/MacOS/Wallglobe"

# Ad-hoc signature with hardened runtime and the sandbox entitlements (free, no Apple account).
# An ad-hoc signature's default requirement is the code hash, which changes with every build – macOS
# would then treat each update as a different app (sandbox container, folder access, login item).
# Pinning the requirement to the bundle identifier keeps the identity stable across updates.
codesign --force --options runtime --timestamp=none \
  --entitlements Resources/Wallglobe.entitlements \
  --requirements "=designated => identifier \"$BUNDLE_ID\"" --sign - "$APP"
codesign --verify --strict --verbose=1 "$APP"
echo "✓ $APP ($(du -sh "$APP" | cut -f1))"

case "${1:-}" in
  install)
    TARGET=/Applications/Wallglobe.app
    osascript -e "quit app id \"$BUNDLE_ID\"" 2>/dev/null || true
    for _ in {1..20}; do pgrep -qf "$TARGET/Contents/MacOS/Wallglobe" || break; sleep 0.25; done
    # Swap in the new version; put the old one back if that fails
    BACKUP=$(mktemp -d)/Wallglobe.app
    if [[ -d "$TARGET" ]]; then mv "$TARGET" "$BACKUP"; fi
    if ! mv "$APP" "$TARGET"; then
      [[ -d "$BACKUP" ]] && mv "$BACKUP" "$TARGET"
      echo "error: could not install to /Applications" >&2
      exit 1
    fi
    rm -rf "$BACKUP"
    open "$TARGET"
    echo "✓ Installed to /Applications"
    ;;
  dist)
    ZIP="build/Wallglobe-$VERSION.zip"
    rm -f "$ZIP"
    ditto -c -k --keepParent --sequesterRsrc "$APP" "$ZIP"
    (cd build && shasum -a 256 "$(basename "$ZIP")" > "$(basename "$ZIP").sha256")
    echo "✓ $ZIP"
    ;;
esac
