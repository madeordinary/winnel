#!/bin/bash
# Package a signed, notarized and stapled Winnel.app as the release disk image: lay out the install
# window, sign the image, notarize and staple it, then write SHA256SUMS and the signed Sparkle feed.
# release.sh runs this; run it alone to repackage a release folder whose app is already stapled.
# The disk image is both the download and Sparkle's update archive.
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/version.env
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
identity="${WINNEL_SIGNING_IDENTITY:?Set WINNEL_SIGNING_IDENTITY to a Developer ID Application identity}"
key_path="${WINNEL_NOTARY_KEY:?Set WINNEL_NOTARY_KEY to the App Store Connect API key path}"
key_id="${WINNEL_NOTARY_KEY_ID:?Set WINNEL_NOTARY_KEY_ID}"
issuer="${WINNEL_NOTARY_ISSUER:?Set WINNEL_NOTARY_ISSUER}"
fail() { echo "$*" >&2; exit 1; }

out="$(cd "${1:?usage: release-dmg.sh <release folder>}" && pwd)"
app="$out/Winnel.app"
image_id="org.madeordinary.winnel.diskimage"
name="Winnel-$WINNEL_VERSION.dmg"
plist="$app/Contents/Info.plist"
[ -f "$key_path" ] || fail "Notary API key not found at $key_path."
[ "$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$plist")" = "$WINNEL_VERSION" ] \
  && [ "$(/usr/libexec/PlistBuddy -c 'Print CFBundleVersion' "$plist")" = "$WINNEL_BUILD" ] \
  || fail "$app is not version $WINNEL_VERSION ($WINNEL_BUILD)."
# Only the stapled, Gatekeeper-accepted release app goes into the image.
xcrun stapler validate "$app"
/usr/sbin/spctl --assess --type execute --verbose=2 "$app"

scratch="$(mktemp -d "$out/.dmg.XXXXXX")"
mount=""
cleanup() {
  if [ -n "$mount" ]; then hdiutil detach -quiet "$mount" || true; fi
  rm -rf "$scratch"
}
trap cleanup EXIT
rm -f "$out"/Winnel-*.zip "$out"/Winnel-*.dmg "$out/SHA256SUMS" "$out/appcast.xml" "$out/dmg-notary-submission.json"

stage="$scratch/stage"
mkdir "$stage"
/usr/bin/ditto "$app" "$stage/Winnel.app"
ln -s /Applications "$stage/Applications"
cat > "$stage/Read Me First.txt" <<README
Winnel $WINNEL_VERSION (build $WINNEL_BUILD)

This early preview requires an Apple silicon Mac running macOS 14 or later.

Drag Winnel into Applications and open it from there. Winnel lives in the
menu bar. To replace an earlier copy, quit Winnel first, or choose
Check for Updates… from Winnel's menu bar menu.

Capture is off until you turn it on. What Winnel keeps is encrypted on this
Mac and stored separately from the app, so replacing the app keeps it.

Press ⇧⌘Space in any app to find an earlier copy.
README

dmg="$scratch/$name"
bash scripts/make-dmg.sh "$stage" Winnel "$dmg"
/usr/bin/codesign --force --sign "$identity" --timestamp --identifier "$image_id" "$dmg"
/usr/bin/codesign --verify --strict --verbose=2 "$dmg"
xcrun notarytool submit "$dmg" --key "$key_path" --key-id "$key_id" --issuer "$issuer" \
  --wait --output-format json > "$out/dmg-notary-submission.json"
status="$(/usr/bin/plutil -extract status raw "$out/dmg-notary-submission.json")"
[ "$status" = "Accepted" ] || fail "Notarization finished with status $status; see $out/dmg-notary-submission.json."
xcrun stapler staple "$dmg"
xcrun stapler validate "$dmg"
/usr/sbin/spctl --assess --type open --context context:primary-signature --verbose=2 "$dmg"

hdiutil verify -quiet "$dmg"
hdiutil attach -nobrowse -readonly -mountpoint "$scratch/mount" "$dmg" >/dev/null
mount="$scratch/mount"
diff -rq "$app" "$mount/Winnel.app" || fail "The app in the disk image differs from $app."
test -s "$mount/.DS_Store" && test -s "$mount/.background/background.tiff" || fail "Incomplete disk image layout."
xcrun stapler validate "$mount/Winnel.app"
/usr/sbin/spctl --assess --type execute --verbose=2 "$mount/Winnel.app"
hdiutil detach -quiet "$mount"
mount=""

mv "$dmg" "$out/$name"
(cd "$out" && /usr/bin/shasum -a 256 "$name" > SHA256SUMS)
python3 -I scripts/make-appcast.py "$out"
printf 'Release candidate ready in %s (not published).\n' "$out"
