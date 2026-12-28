#!/usr/bin/env bash
# Checks a built Wallglobe.app – or the app inside a release zip, exactly as shipped:
#   ARCHS="$(uname -m)" scripts/verify-app.sh build/app.noindex/Wallglobe.app   # local native build
#   scripts/verify-app.sh [--launch] build/Wallglobe-<version>.zip
# Architectures, signature (ad hoc, hardened runtime, designated requirement pinned to the bundle
# identifier, entitlements exactly as in Resources/Wallglobe.entitlements), Info.plist, resources,
# App Intents metadata and the translations of the Siri/Spotlight phrases.
# --launch also starts the app (a menu bar item appears), checks that it keeps running for 30 s and
# can be stopped – meant for CI.
# Env: ARCHS (default: "arm64 x86_64"), VERSION (if set, CFBundleShortVersionString must match)
set -euo pipefail

launch=0
if [[ "${1:-}" == --launch ]]; then launch=1; shift; fi
if [[ $# -ne 1 || ! -e "$1" ]]; then
  echo "usage: $0 [--launch] <Wallglobe.app | Wallglobe-<version>.zip>" >&2
  exit 2
fi
# Physical paths (no symlinks such as /tmp → /private/tmp)
input=$(cd "$(dirname "$1")" && pwd -P)/$(basename "$1")
cd "$(cd "$(dirname "$0")/.." && pwd -P)"

fail() { echo "error: $*" >&2; exit 1; }

if [[ "$input" == *.zip ]]; then
  # *.noindex: Spotlight and Launchpad ignore the extracted copy
  extract=$PWD/build/verify.noindex
  rm -rf "$extract"
  mkdir -p "$extract"
  trap 'rm -rf "$extract"' EXIT
  ditto -x -k "$input" "$extract"
  [[ "$(ls -A "$extract")" == Wallglobe.app ]] || fail "$(basename "$input") must contain only Wallglobe.app"
  app=$extract/Wallglobe.app
else
  app=$input
fi
[[ -d "$app" && "$(basename "$app")" == Wallglobe.app ]] || fail "$app is not Wallglobe.app"
contents=$app/Contents

# Bundle layout
for file in MacOS/Wallglobe Info.plist _CodeSignature/CodeResources Resources/AppIcon.icns Resources/Assets.car \
  Resources/Metadata.appintents/extract.actionsdata Resources/Metadata.appintents/version.json; do
  [[ -f "$contents/$file" ]] || fail "missing Contents/$file"
done

# Exactly the languages in Info.plist (their texts are checked by scripts/check-translations.py). English texts
# are their own keys: only the plural forms and the phrases have a file
languages=$(plutil -extract CFBundleLocalizations json -o - "$contents/Info.plist" | python3 -c 'import json, sys; print(*json.load(sys.stdin), sep="\n")')
[[ "$(sort <<<"$languages")" == "$(find "$contents/Resources" -name '*.lproj' -exec basename {} .lproj \; | sort)" ]] \
  || fail "the .lproj folders aren't the languages in CFBundleLocalizations"
while read -r language; do
  tables=(AppShortcuts.strings Localizable.stringsdict)
  [[ "$language" == en ]] || tables+=(Localizable.strings)
  for table in "${tables[@]}"; do
    [[ -s "$contents/Resources/$language.lproj/$table" ]] || fail "missing $language.lproj/$table"
  done
done <<<"$languages"

# Info.plist
bundle_id=$(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' Resources/Info.plist)
plist() { /usr/libexec/PlistBuddy -c "Print $1" "$contents/Info.plist" 2>/dev/null || true; }
[[ "$(plist CFBundleIdentifier)" == "$bundle_id" ]] || fail "CFBundleIdentifier is '$(plist CFBundleIdentifier)'"
[[ "$(plist CFBundleExecutable)" == Wallglobe ]] || fail "CFBundleExecutable is '$(plist CFBundleExecutable)'"
[[ -n "$(plist CFBundleIconName)" ]] || fail "Info.plist lacks CFBundleIconName"
if [[ -n "${VERSION:-}" && "$(plist CFBundleShortVersionString)" != "$VERSION" ]]; then
  fail "CFBundleShortVersionString is '$(plist CFBundleShortVersionString)', expected '$VERSION'"
fi

# Architectures: exactly the expected ones
read -r -a expected_archs <<<"${ARCHS:-arm64 x86_64}"
for arch in "${expected_archs[@]}"; do
  xcrun lipo "$contents/MacOS/Wallglobe" -verify_arch "$arch" || fail "binary lacks $arch"
done
actual_archs=$(xcrun lipo -archs "$contents/MacOS/Wallglobe")
[[ $(wc -w <<<"$actual_archs") -eq ${#expected_archs[@]} ]] \
  || fail "binary has architectures '$actual_archs', expected '${expected_archs[*]}'"

# Signature – each architecture's slice has its own; `codesign -d` shows only one unless asked
codesign --verify --strict --deep --verbose=2 "$app"
for arch in "${expected_archs[@]}"; do
  info=$(codesign -d --verbose=2 --architecture "$arch" "$app" 2>&1)
  grep -Fxq "Identifier=$bundle_id" <<<"$info" || fail "$arch: signing identifier is not $bundle_id"
  grep -Fxq "Signature=adhoc" <<<"$info" || fail "$arch: not signed ad hoc"
  flags=$(sed -n 's/^CodeDirectory .* flags=0x[0-9a-f]*(\([^)]*\)).*/\1/p' <<<"$info")
  [[ ",$flags," == *,runtime,* ]] || fail "$arch: hardened runtime is off (flags: $flags)"
  requirement=$(codesign -d -r- --architecture "$arch" "$app" 2>&1 | sed -n 's/^designated => //p')
  [[ "$requirement" == "identifier \"$bundle_id\"" ]] \
    || fail "$arch: designated requirement is '$requirement', expected 'identifier \"$bundle_id\"'"
  SIGNED_ENTITLEMENTS=$(codesign -d --entitlements - --xml --architecture "$arch" "$app" 2>/dev/null) \
    python3 - Resources/Wallglobe.entitlements <<'EOF' || fail "$arch: entitlements differ from Resources/Wallglobe.entitlements"
import os, plistlib, sys
signed = os.environ["SIGNED_ENTITLEMENTS"]
signed = plistlib.loads(signed.encode()) if signed else {}
expected = plistlib.load(open(sys.argv[1], "rb"))
if signed != expected:
    print(f"signed:   {signed}\nexpected: {expected}", file=sys.stderr)
    sys.exit(1)
EOF
done

# App Intents metadata: every intent is there, and every Siri/Spotlight phrase names the app and is
# translated (with the app name) in every language the bundle ships
python3 - "$contents/Resources" <<'EOF' || fail "App Intents metadata or phrase translations are incomplete"
import glob, json, os, plistlib, sys
resources = sys.argv[1]
metadata = json.load(open(os.path.join(resources, "Metadata.appintents/extract.actionsdata")))
errors = []
actions = metadata.get("actions", {})
for intent in ["SetImageOfTheDayIntent", "SetRandomWallpaperIntent", "RefreshIntent",
               "FavoriteCurrentWallpaperIntent", "GetCurrentWallpaperIntent"]:
    if intent not in actions:
        errors.append(f"App Intents metadata is missing {intent}")
phrases = [template["key"] for shortcut in metadata.get("autoShortcuts", [])
           for template in shortcut.get("phraseTemplates", [])]
if not phrases:
    errors.append("App Intents metadata has no App Shortcut phrases")
languages = sorted(glob.glob(os.path.join(resources, "*.lproj")))
for lproj in languages:
    path = os.path.join(lproj, "AppShortcuts.strings")
    table = plistlib.load(open(path, "rb")) if os.path.exists(path) else {}
    for phrase in phrases:
        translation = table.get(phrase)
        if not translation:
            errors.append(f"{os.path.basename(lproj)}: no translation of '{phrase}' (Resources/AppShortcuts.xcstrings)")
        elif "${applicationName}" not in translation:
            errors.append(f"{os.path.basename(lproj)}: '{translation}' lacks ${{applicationName}}")
for phrase in phrases:
    if "${applicationName}" not in phrase:
        errors.append(f"phrase '{phrase}' lacks ${{applicationName}}")
for error in errors:
    print("error: " + error, file=sys.stderr)
sys.exit(1 if errors else 0)
EOF

echo "✓ $(basename "$input") (${expected_archs[*]}, ad hoc, runtime, $bundle_id)"

if [[ "$launch" == 1 ]]; then
  # The packaged app starts and keeps running for 30 s (catches crashes and an app that quits by itself).
  # Its executable is started directly, so the process is known by its PID – never an installed Wallglobe
  # found by name or bundle identifier – and stopped with SIGTERM; it must be gone within 5 s.
  binary=$contents/MacOS/Wallglobe
  # A zombie (exited, not yet reaped) is not running
  running() { local stat; stat=$(ps -o stat= -p "$1" 2>/dev/null) && [[ -n "$stat" && "$stat" != Z* ]]; }
  "$binary" >/dev/null 2>&1 &
  pid=$!
  sleep 30
  if ! running "$pid"; then
    echo "error: Wallglobe is not running 30 s after launch" >&2
    log show --last 2m --predicate 'process == "Wallglobe"' --style compact | tail -40 || true
    find ~/Library/Logs/DiagnosticReports -iname "*wallglobe*" -print 2>/dev/null || true
    exit 1
  fi
  kill -TERM "$pid"
  for _ in {1..20}; do running "$pid" || break; sleep 0.25; done
  if running "$pid"; then
    kill -KILL "$pid" 2>/dev/null || true
    fail "Wallglobe could not be stopped within 5 s of SIGTERM"
  fi
  wait "$pid" 2>/dev/null || true
  echo "✓ launched and stopped $(basename "$input")"
fi
