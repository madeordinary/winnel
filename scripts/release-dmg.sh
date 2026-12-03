#!/bin/bash
# Package a signed, notarized and stapled Winnel.app as the release disk image: lay out the install
# window, sign the image, notarize and staple it, then write SHA256SUMS and the signed Sparkle feed
# (make-appcast.py). release.sh runs this; run it alone to repackage a release folder whose app is
# already stapled. The disk image is both the download and Sparkle's update archive.
set -euo pipefail
fail() { echo "$*" >&2; exit 1; }
# Resolve operator paths before changing to the repository root.
out="$(cd "${1:?usage: release-dmg.sh <release folder>}" && pwd)"
key_path="${WINNEL_NOTARY_KEY:?Set WINNEL_NOTARY_KEY to the App Store Connect API key path}"
[ -f "$key_path" ] || fail "Notary API key not found at $key_path."
key_path="$(cd "$(dirname "$key_path")" && pwd)/$(basename "$key_path")"
identity="${WINNEL_SIGNING_IDENTITY:?Set WINNEL_SIGNING_IDENTITY to a Developer ID Application identity}"
key_id="${WINNEL_NOTARY_KEY_ID:?Set WINNEL_NOTARY_KEY_ID}"
issuer="${WINNEL_NOTARY_ISSUER:?Set WINNEL_NOTARY_ISSUER}"
cd "$(dirname "$0")/.."
source scripts/version.env
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"

app="$out/Winnel.app"
plist="$app/Contents/Info.plist"
image_id="org.madeordinary.winnel.diskimage"
name="Winnel-$WINNEL_VERSION.dmg"

# One release operation per version at a time; release.sh holds the lock while it runs this.
mkdir -p build/release
lock="$PWD/build/release/.v$WINNEL_VERSION.lock"
owns_lock=""
if [ "${WINNEL_RELEASE_LOCK:-}" != "$lock" ]; then
  mkdir "$lock" 2>/dev/null || fail "Another release operation holds $lock."
  owns_lock=1
fi
scratch=""
mount=""
detach() {
  local attempt
  for attempt in 1 2 3 4 5; do
    hdiutil detach -quiet "$1" && return 0
    sleep 2
  done
  hdiutil detach -quiet -force "$1"
}
cleanup() {
  if [ -n "$mount" ] && ! detach "$mount"; then
    echo "Couldn't eject $mount; leaving $scratch in place." >&2
  elif [ -n "$scratch" ]; then
    rm -rf "$scratch"
  fi
  if [ -n "$owns_lock" ]; then rmdir "$lock"; fi
}
trap cleanup EXIT

# Check everything that could fail after notarization before submitting anything.
[ "$(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "$plist")" = "org.madeordinary.winnel" ] || fail "$app is not Winnel."
[ "$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$plist")" = "$WINNEL_VERSION" ] \
  && [ "$(/usr/libexec/PlistBuddy -c 'Print CFBundleVersion' "$plist")" = "$WINNEL_BUILD" ] \
  || fail "$app is not version $WINNEL_VERSION ($WINNEL_BUILD)."
[ "$(/usr/libexec/PlistBuddy -c 'Print SUPublicEDKey' "$plist")" = "$(tr -d '[:space:]' < scripts/sparkle-public-key.txt)" ] \
  || fail "The app's SUPublicEDKey differs from scripts/sparkle-public-key.txt."
sparkle_tools=(.build/artifacts/*/Sparkle/bin)
[ "${#sparkle_tools[@]}" = 1 ] && [ -x "${sparkle_tools[0]}/sign_update" ] && [ -x "${sparkle_tools[0]}/generate_keys" ] \
  || fail "Sparkle's tools are missing; run scripts/build.sh in this checkout first."
if LC_ALL=C grep -rlaE '/Users/|/var/folders/' "$app" >&2; then fail "Files in $app record a local path."; fi
# Only the stapled, Gatekeeper-accepted release app goes into the image.
xcrun stapler validate "$app"
/usr/sbin/spctl --assess --type execute --verbose=2 "$app"
team() { /usr/bin/codesign -dv "$1" 2>&1 | sed -n 's/^TeamIdentifier=//p'; }
cdhash() { /usr/bin/codesign -dv "$1" 2>&1 | sed -n 's/^CDHash=//p'; }

scratch="$(mktemp -d "$out/.dmg.XXXXXX")"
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
# The app must come from the same Developer ID team that signs the release.
[ -n "$(team "$dmg")" ] && [ "$(team "$dmg")" = "$(team "$app")" ] || fail "$app was not signed by the release identity's team."
xcrun notarytool submit "$dmg" --key "$key_path" --key-id "$key_id" --issuer "$issuer" \
  --wait --output-format json > "$scratch/notary-submission.json"
status="$(/usr/bin/plutil -extract status raw "$scratch/notary-submission.json")"
[ "$status" = "Accepted" ] || fail "Notarization finished with status $status; see $scratch/notary-submission.json."
xcrun stapler staple "$dmg"
xcrun stapler validate "$dmg"
/usr/sbin/spctl --assess --type open --context context:primary-signature --verbose=2 "$dmg"

hdiutil verify -quiet "$dmg"
hdiutil attach -nobrowse -readonly -mountpoint "$scratch/mount" "$dmg" >/dev/null
mount="$scratch/mount"
# Same code directory hash and a strict deep check: the image holds exactly the stapled app.
[ "$(cdhash "$mount/Winnel.app")" = "$(cdhash "$app")" ] || fail "The app in the disk image differs from $app."
/usr/bin/codesign --verify --deep --strict "$mount/Winnel.app"
test -s "$mount/.DS_Store" && test -s "$mount/.background/background.tiff" || fail "Incomplete disk image layout."
xcrun stapler validate "$mount/Winnel.app"
/usr/sbin/spctl --assess --type execute --verbose=2 "$mount/Winnel.app"
detach "$mount"
mount=""

# Replace the outputs only now; a failed run leaves the previous ones in place. The feed is
# replaced atomically, and a superseded ZIP is removed once the feed names the disk image.
mv "$scratch/notary-submission.json" "$out/dmg-notary-submission.json"
mv "$dmg" "$out/$name"
(cd "$out" && /usr/bin/shasum -a 256 "$name" > "$scratch/SHA256SUMS")
mv "$scratch/SHA256SUMS" "$out/SHA256SUMS"
python3 -I scripts/make-appcast.py "$out"
rm -f "$out"/Winnel-*.zip
printf 'Release candidate ready in %s (not published).\n' "$out"
