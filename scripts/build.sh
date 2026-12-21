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

if [[ "${1:-}" == install ]]; then
  INSTALL_LOCK=/Applications/.Wallglobe-install.lock
  shlock -p "$$" -f "$INSTALL_LOCK" || { echo "error: install already running or /Applications not writable" >&2; exit 1; }
  trap 'rm -f "$INSTALL_LOCK"' EXIT
fi

if [[ "${UNIVERSAL:-0}" == 1 ]]; then arch_names=(arm64 x86_64); else arch_names=("$(uname -m)"); fi
archs=()
for arch in "${arch_names[@]}"; do archs+=(--arch "$arch"); done

echo "→ Building Wallglobe $VERSION ($BUILD_NUMBER)"
# Swift Build (opt-in before Swift 6.4) also writes the constant values App Intents need
xcrun swift build -c release --build-system swiftbuild --scratch-path .build "${archs[@]}" --product Wallglobe
BIN=$(xcrun swift build -c release --build-system swiftbuild --scratch-path .build "${archs[@]}" --show-bin-path)/Wallglobe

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
ARCH=${arch_names[0]}
# (the intermediates' location differs between Swift Build versions, so it is searched for). The
# optimized build compiles the whole module at once, so there must be exactly one file – more means
# leftovers of another Swift Build version, which may not match the binary.
find .build -type f -name '*.swiftconstvalues' -path "*/Release/*" -path "*/Objects-normal/$ARCH/*" \
  -path '*Wallglobe*' ! -path '*Tests*' ! -path '*testable*' > build/constvalues.txt
case $(wc -l < build/constvalues.txt | tr -d ' ') in
  1) ;;
  0) echo "error: no .swiftconstvalues for App Intents under .build" >&2; exit 1 ;;
  *) echo "error: several .swiftconstvalues for App Intents under .build (run: rm -rf .build):" >&2
     cat build/constvalues.txt >&2; exit 1 ;;
esac
find "$PWD/Sources/Wallglobe" -name '*.swift' > build/sources.txt
xcrun appintentsmetadataprocessor --force --quiet-warnings \
  --output "$APP/Contents/Resources" --module-name Wallglobe \
  --toolchain-dir "$(dirname "$(dirname "$(dirname "$(xcrun --find swiftc)")")")" \
  --sdk-root "$(xcrun --show-sdk-path)" --xcode-version "$(xcodebuild -version | awk '/Build version/ {print $3}')" \
  --platform-family macOS --deployment-target 26.0 --target-triple "$ARCH-apple-macos26.0" \
  --binary-file "$APP/Contents/MacOS/Wallglobe" \
  --source-file-list build/sources.txt --swift-const-vals-list build/constvalues.txt
# Local symbols aren't needed at runtime: about half the binary size
xcrun strip -x "$APP/Contents/MacOS/Wallglobe"

# Ad-hoc signature with hardened runtime and the sandbox entitlements (free, no Apple account).
# An ad-hoc signature's default requirement is the code hash, which changes with every build – macOS
# would then treat each update as a different app (sandbox container, folder access, login item).
# Pinning the requirement to the bundle identifier keeps the identity stable across updates.
codesign --force --options runtime --timestamp=none \
  --entitlements Resources/Wallglobe.entitlements \
  --requirements "=designated => identifier \"$BUNDLE_ID\"" --sign - "$APP"
# Fails unless signature, designated requirement, entitlements, architectures, resources, App Intents
# metadata and phrase translations are as expected
ARCHS="${arch_names[*]}" VERSION="$VERSION" scripts/verify-app.sh "$APP"
echo "✓ $APP ($(du -sh "$APP" | cut -f1))"

case "${1:-}" in
  install)
    # Unlike mv, never put a bundle inside an existing target directory.
    move_bundle() {
      xcrun swift - "$1" "$2" <<'SWIFT'
import Darwin
if renamex_np(CommandLine.arguments[1], CommandLine.arguments[2], UInt32(RENAME_EXCL)) != 0 {
    perror("rename")
    exit(1)
}
SWIFT
    }
    TARGET=/Applications/Wallglobe.app
    BINARY="$TARGET/Contents/MacOS/Wallglobe"
    osascript -e "quit app id \"$BUNDLE_ID\"" 2>/dev/null || true
    for _ in {1..40}; do pgrep -qf "$BINARY" || break; sleep 0.25; done
    if pgrep -qf "$BINARY"; then
      echo "error: Wallglobe is still running – quit it, then try again" >&2
      exit 1
    fi
    # Copy the new version next to the target first (same volume), so that swapping it in is a rename;
    # the old version stays as a backup until the new one has started
    STAGE=$(mktemp -d "$(dirname "$TARGET")/.Wallglobe-install.XXXXXX")
    ditto "$APP" "$STAGE/Wallglobe.app"
    installed_id=$(stat -f '%d:%i' "$STAGE/Wallglobe.app")
    if [[ -d "$TARGET" ]]; then move_bundle "$TARGET" "$STAGE/Wallglobe-previous.app"; fi
    if ! move_bundle "$STAGE/Wallglobe.app" "$TARGET"; then
      if [[ ! -e "$TARGET" && -d "$STAGE/Wallglobe-previous.app" ]]; then
        move_bundle "$STAGE/Wallglobe-previous.app" "$TARGET"
      fi
      echo "error: could not install to /Applications; staging directory: $STAGE" >&2
      exit 1
    fi
    # An open error can also mean a launch is still in progress. Never replace a running bundle.
    open "$TARGET" || echo "warning: open failed, checking whether Wallglobe started" >&2
    for _ in {1..40}; do pid=$(pgrep -of "$BINARY") && break; sleep 0.25; done
    # Keep the backup through early launch failures, not just the first sighting of the process.
    if [[ -n "$pid" ]]; then sleep 3; fi
    if [[ "$(stat -f '%d:%i' "$TARGET" 2>/dev/null)" != "$installed_id" ]]; then
      echo "error: installation changed meanwhile; staging directory: $STAGE" >&2
      exit 1
    fi
    if running=$(pgrep -of "$BINARY"); then
      if [[ "$running" != "$pid" ]]; then
        echo "error: Wallglobe process changed during launch; backup retained in $STAGE" >&2
        exit 1
      fi
      echo "✓ Installed to /Applications"
    else
      result=$?
      echo "error: could not confirm launch; staging directory: $STAGE" >&2
      if [[ "$result" -eq 1 && -d "$STAGE/Wallglobe-previous.app" ]]; then
        move_bundle "$TARGET" "$STAGE/Wallglobe-failed.app"
        # The target could have changed between the process check and the move.
        if [[ "$(stat -f '%d:%i' "$STAGE/Wallglobe-failed.app" 2>/dev/null)" != "$installed_id" ]]; then
          echo "error: another installer changed the app; not restoring the previous version" >&2
          move_bundle "$STAGE/Wallglobe-failed.app" "$TARGET"
          exit 1
        fi
        move_bundle "$STAGE/Wallglobe-previous.app" "$TARGET"
        echo "Restored the previous Wallglobe.app" >&2
      fi
      exit 1
    fi
    rm -rf "$STAGE"
    ;;
  dist)
    ZIP="build/Wallglobe-$VERSION.zip"
    rm -f "$ZIP"
    ditto -c -k --keepParent --sequesterRsrc "$APP" "$ZIP"
    (cd build && shasum -a 256 "$(basename "$ZIP")" > "$(basename "$ZIP").sha256")
    echo "✓ $ZIP"
    ;;
esac
