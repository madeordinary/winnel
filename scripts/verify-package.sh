#!/bin/bash
# Verify the standalone development archive, including resources without build-tree access.
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/version.env
winnel_extract=$(mktemp -d "${TMPDIR:-/tmp}/winnel-package-check.XXXXXX")
trap 'rm -rf "$winnel_extract"' EXIT
/usr/bin/ditto -x -k build/distribution/Winnel-$WINNEL_VERSION-development.zip "$winnel_extract"
winnel_app="$winnel_extract/Winnel.app"
/usr/bin/codesign --verify --strict "$winnel_app"
# Sparkle: nested code signed, sandbox-only XPC services absent, reviewed update keys shipped,
# and no runtime search path into the build tree.
framework="$winnel_app/Contents/Frameworks/Sparkle.framework"
/usr/bin/codesign --verify --deep --strict "$framework"
test ! -e "$framework/Versions/B/XPCServices"
sparkle_dirs=(.build/artifacts/*/Sparkle)
cmp "${sparkle_dirs[0]}/LICENSE" "$winnel_app/Contents/Resources/ThirdPartyLicenses/Sparkle.txt"
plist="$winnel_app/Contents/Info.plist"
test "$(/usr/libexec/PlistBuddy -c 'Print NSAppleScriptEnabled' "$plist")" = true
test "$(/usr/libexec/PlistBuddy -c 'Print OSAScriptingDefinition' "$plist")" = "Winnel.sdef"
if /usr/libexec/PlistBuddy -c 'Print NSAppleEventsUsageDescription' "$plist" >/dev/null 2>&1; then
  echo "Unexpected NSAppleEventsUsageDescription key in Info.plist" >&2; exit 1
fi
cmp packaging/automation/Winnel.sdef "$winnel_app/Contents/Resources/Winnel.sdef"
/usr/bin/xmllint --noout "$winnel_app/Contents/Resources/Winnel.sdef"
# Compile-only check: verify all 6 .sdef commands resolve cleanly with AppleScript without launching Winnel.
for stmt in \
  "tell application \"$winnel_app\" to pause capture for minutes 15" \
  "tell application \"$winnel_app\" to resume capture" \
  "tell application \"$winnel_app\" to save text \"hello\" into stack \"Inbox\"" \
  "tell application \"$winnel_app\" to copy latest clip" \
  "tell application \"$winnel_app\" to run snippet \"Greeting\"" \
  "tell application \"$winnel_app\" to search clips \"test\" limit 5"; do
  /usr/bin/osacompile -o "$winnel_extract/sdef-check.scpt" -e "$stmt"
done
test "$(/usr/libexec/PlistBuddy -c 'Print SUPublicEDKey' "$plist")" = "$(tr -d '[:space:]' < scripts/sparkle-public-key.txt)"
test "$(/usr/libexec/PlistBuddy -c 'Print SUFeedURL' "$plist")" = "https://github.com/madeordinary/winnel/releases/latest/download/appcast.xml"
for key in SURequireSignedFeed SUVerifyUpdateBeforeExtraction; do test "$(/usr/libexec/PlistBuddy -c "Print $key" "$plist")" = true; done
for key in SUEnableAutomaticChecks SUAllowsAutomaticUpdates SUEnableSystemProfiling; do test "$(/usr/libexec/PlistBuddy -c "Print $key" "$plist")" = false; done
if /usr/bin/otool -l "$winnel_app/Contents/MacOS/Winnel" | grep -A2 LC_RPATH | grep -q "$PWD/.build"; then echo "Build-tree rpath found" >&2; exit 1; fi
# Verify Mach-O minimum deployment target and SDK metadata (catches SwiftBuild SDK 14.0 stamping regression).
vtool_out="$(xcrun vtool -show-build "$winnel_app/Contents/MacOS/Winnel")"
echo "$vtool_out" | grep -qE 'minos 14\.0' || { echo "Expected minos 14.0 in Mach-O build version:" >&2; echo "$vtool_out" >&2; exit 1; }
installed_sdk="$(xcrun --sdk macosx --show-sdk-version | cut -d. -f1)"
stamped_sdk="$(echo "$vtool_out" | awk '/sdk / {print $2; exit}' | cut -d. -f1)"
if [ -n "$installed_sdk" ] && [ -n "$stamped_sdk" ] && [ "$installed_sdk" -gt 14 ] && [ "$stamped_sdk" -le 14 ]; then
  echo "Unexpected Mach-O SDK stamp ($stamped_sdk) on SDK $installed_sdk host" >&2; echo "$vtool_out" >&2; exit 1
fi
# Shipped files must not record local paths such as a user name, checkout or temporary folder.
# grep exits 1 only when it read everything and found nothing; a match or a read error fails.
scan=0; LC_ALL=C grep -rlaE '/Users/|/var/folders/' "$winnel_app" >&2 || scan=$?
if [ "$scan" != 1 ]; then echo "Local path found in the package, or it could not be read" >&2; exit 1; fi
sidecar_scan=0; LC_ALL=C grep -laE '/Users/|/var/folders/' build/distribution/SHA256SUMS.txt build/distribution/signature.txt >&2 || sidecar_scan=$?
if [ "$sidecar_scan" != 1 ]; then echo "Local path found in development distribution sidecars, or they could not be read" >&2; exit 1; fi
cmp build/Winnel.app/Contents/MacOS/Winnel "$winnel_app/Contents/MacOS/Winnel"
cmp LICENSE "$winnel_app/Contents/Resources/LICENSE.txt"
for file in Localizable.strings Localizable.stringsdict; do
  cmp "Sources/WinnelApp/Resources/en.lproj/$file" "$winnel_app/Contents/Resources/Winnel_WinnelApp.bundle/en.lproj/$file"
done
/usr/bin/sandbox-exec -D "WINNEL_BUILD_PATH=$PWD/.build" \
  -p '(version 1) (allow default) (deny network*) (deny file-read* (subpath (param "WINNEL_BUILD_PATH")))' \
  "$winnel_app/Contents/MacOS/Winnel" --verify-localization
printf 'Extracted development package verified with build-tree access denied.\n'
