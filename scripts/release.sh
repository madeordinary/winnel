#!/bin/bash
# Build a Winnel release: Developer ID signature with the hardened runtime, notarization with the
# App Store Connect API key (passed by path only), stapling, a ZIP archive and the signed Sparkle
# feed. Publishing to GitHub is a separate, explicit step.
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
out="$PWD/build/release/$tag"
rm -rf "$out"; mkdir -p "$out"
git rev-parse HEAD > "$out/source-revision.txt"

CONFIGURATION=release bash scripts/build.sh
app="$out/Winnel.app"
/usr/bin/ditto build/Winnel.app "$app"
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

archive="$out/Winnel-$WINNEL_VERSION.zip"
/usr/bin/ditto -c -k --sequesterRsrc --keepParent "$app" "$archive"
(cd "$out" && /usr/bin/shasum -a 256 "Winnel-$WINNEL_VERSION.zip" > SHA256SUMS)
python3 -I scripts/make-appcast.py "$out"
printf 'Release candidate ready in %s (not published).\n' "$out"
