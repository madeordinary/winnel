#!/bin/bash
# Build a Winnel release: Developer ID signature with the hardened runtime, notarization with the
# App Store Connect API key (passed by path only) and stapling, then release-dmg.sh makes the signed,
# notarized disk image and the signed Sparkle feed. Publishing to GitHub is a separate, explicit step.
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/version.env
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
# Operator-specific values come from the environment and are never stored in the repository.
identity="${WINNEL_SIGNING_IDENTITY:?Set WINNEL_SIGNING_IDENTITY to a Developer ID Application identity}"
key_path="${WINNEL_NOTARY_KEY:?Set WINNEL_NOTARY_KEY to the App Store Connect API key path}"
key_id="${WINNEL_NOTARY_KEY_ID:?Set WINNEL_NOTARY_KEY_ID}"
issuer="${WINNEL_NOTARY_ISSUER:?Set WINNEL_NOTARY_ISSUER}"
fail() { echo "$*" >&2; exit 1; }

[ -z "$(git status --porcelain)" ] || fail "Release builds need a clean working tree."
[ -f "$key_path" ] || fail "Notary API key not found at $key_path."
tag="v$WINNEL_VERSION"
out="$(pwd -P)/build/release/$tag"
mkdir -p build/release
lock="$out.lock"
mkdir "$lock" 2>/dev/null || fail "Another release operation holds $lock."
trap 'rmdir "$lock"' EXIT
export WINNEL_RELEASE_LOCK="$lock"
rm -rf "$out"; mkdir -p "$out"
git rev-parse HEAD > "$out/source-revision.txt"

if [ "${WINNEL_SKIP_PREFLIGHT:-0}" != 1 ]; then
  bash scripts/test-offline.sh
  bash scripts/update-localizations.sh --check
fi

CONFIGURATION=release bash scripts/build.sh
app="$out/Winnel.app"
/usr/bin/ditto build/Winnel.app "$app"
# Verify Mach-O deployment minimum and SDK metadata before signing.
vtool_out="$(xcrun vtool -show-build "$app/Contents/MacOS/Winnel")"
echo "$vtool_out" | grep -qE 'minos 14\.0' || fail "Expected minos 14.0 in $app Mach-O metadata."
installed_sdk="$(xcrun --sdk macosx --show-sdk-version | cut -d. -f1)"
stamped_sdk="$(echo "$vtool_out" | awk '/sdk / {print $2; exit}' | cut -d. -f1)"
if [ -n "$installed_sdk" ] && [ -n "$stamped_sdk" ] && [ "$installed_sdk" -gt 14 ] && [ "$stamped_sdk" -le 14 ]; then
  fail "Unexpected Mach-O SDK stamp ($stamped_sdk) on SDK $installed_sdk host."
fi
# grep exits 1 only when it read everything and found nothing; a match or a read error stops here.
scan=0; LC_ALL=C grep -rlaE '/Users/|/var/folders/' "$app" >&2 || scan=$?
[ "$scan" = 1 ] || fail "Files in $app record a local path, or could not be read."
framework="$app/Contents/Frameworks/Sparkle.framework"
sign() { /usr/bin/codesign --force --timestamp --options runtime --sign "$identity" "$@"; }
# Inside-out: Sparkle's helpers, the framework, then the app.
sign "$framework/Versions/B/Autoupdate"
sign "$framework/Versions/B/Updater.app"
sign "$framework"
sign "$app"
/usr/bin/codesign --verify --deep --strict --verbose=2 "$app"

/usr/bin/ditto -c -k --sequesterRsrc --keepParent "$app" "$out/notarize.zip"
xcrun notarytool submit "$out/notarize.zip" --key "$key_path" --key-id "$key_id" --issuer "$issuer" \
  --wait --output-format json > "$out/notary-submission.json"
status="$(/usr/bin/plutil -extract status raw "$out/notary-submission.json")"
[ "$status" = "Accepted" ] || fail "Notarization finished with status $status; see $out/notary-submission.json."
rm "$out/notarize.zip"
xcrun stapler staple "$app"
xcrun stapler validate "$app"
/usr/sbin/spctl --assess --type execute --verbose=2 "$app"

bash scripts/release-dmg.sh "$out"
