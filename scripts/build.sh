#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
# Xcode27 SwiftBuild stamps SDK14.0 here; native SwiftPM records the selected SDK correctly.
# Fall back cleanly when running on older SwiftPM toolchains without `--build-system`.
winnel_sdk_path=$(xcrun --sdk macosx --show-sdk-path)
export CLANG_MODULE_CACHE_PATH="$PWD/.build/module-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$PWD/.build/module-cache"
configuration="${CONFIGURATION:-debug}"
# shellcheck source=version.env
source scripts/version.env
# The reviewed EdDSA public key; its private half stays in the release operator's Keychain.
sparkle_public_key="$(tr -d '[:space:]' < scripts/sparkle-public-key.txt)"
# Release binaries carry no debug info: its symbol map would record absolute source and build paths.
build_flags=(--sdk "$winnel_sdk_path" --disable-sandbox -c "$configuration")
if [ -n "${WINNEL_BUILD_SYSTEM:-}" ]; then
  build_flags=(--build-system "$WINNEL_BUILD_SYSTEM" "${build_flags[@]}")
elif xcrun swift build --help 2>&1 | grep -q -- '--build-system'; then
  build_flags=(--build-system native "${build_flags[@]}")
fi
if [ "$configuration" = release ]; then build_flags+=(-debug-info-format none); fi
xcrun swift build "${build_flags[@]}" --product Winnel
xcrun swift build "${build_flags[@]}" --product WinnelFixture
bin_path=$(xcrun swift build "${build_flags[@]}" --show-bin-path)
mkdir -p build
xcrun swift scripts/make-icon.swift "$PWD/build/Winnel.iconset"
/usr/bin/iconutil -c icns "$PWD/build/Winnel.iconset" -o "$PWD/build/Winnel.icns"
for product in Winnel WinnelFixture; do
  app_path="$PWD/build/$product.app"
  # Assemble every bundle fresh, so nothing from an earlier build can be signed or shipped.
  rm -rf "$app_path"
  mkdir -p "$app_path/Contents/MacOS" "$app_path/Contents/Resources"
  cp "$bin_path/$product" "$app_path/Contents/MacOS/$product"
  cp "$PWD/build/Winnel.icns" "$app_path/Contents/Resources/Winnel.icns"
  cp "$PWD/LICENSE" "$app_path/Contents/Resources/LICENSE.txt"
  update_keys=""
  if [ "$product" = Winnel ]; then
    /usr/bin/ditto "$bin_path/Winnel_WinnelApp.bundle" "$app_path/Contents/Resources/Winnel_WinnelApp.bundle"
    cp "$PWD/packaging/automation/Winnel.sdef" "$app_path/Contents/Resources/Winnel.sdef"
    # Sparkle (MIT) for optional, user-confirmed updates. Winnel is not sandboxed, so the
    # framework's sandbox-only XPC services are left out. ditto keeps the framework symlinks.
    # SwiftPM names the artifacts folder after the checkout, so find Sparkle wherever it is.
    sparkle_dirs=("$PWD"/.build/artifacts/*/Sparkle)
    [ "${#sparkle_dirs[@]}" -eq 1 ] && [ -d "${sparkle_dirs[0]}" ] || { echo "Expected one resolved Sparkle artifact under .build/artifacts" >&2; exit 1; }
    sparkle="${sparkle_dirs[0]}"
    framework="$app_path/Contents/Frameworks/Sparkle.framework"
    rm -rf "$framework"; mkdir -p "$app_path/Contents/Frameworks" "$app_path/Contents/Resources/ThirdPartyLicenses"
    /usr/bin/ditto "$sparkle/Sparkle.xcframework/macos-arm64_x86_64/Sparkle.framework" "$framework"
    rm -rf "$framework/Versions/B/XPCServices" "$framework/XPCServices"
    cp "$sparkle/LICENSE" "$app_path/Contents/Resources/ThirdPartyLicenses/Sparkle.txt"
    # Nested code is signed inside-out before the framework and the app.
    for helper in "$framework/Versions/B/Autoupdate" "$framework/Versions/B/Updater.app" "$framework"; do
      /usr/bin/codesign --force --sign - "$helper"
    done
    update_keys="<key>NSAppleScriptEnabled</key><true/>
<key>OSAScriptingDefinition</key><string>Winnel.sdef</string>
<key>SUFeedURL</key><string>https://github.com/madeordinary/winnel/releases/latest/download/appcast.xml</string>
<key>SUPublicEDKey</key><string>$sparkle_public_key</string>
<key>SURequireSignedFeed</key><true/>
<key>SUVerifyUpdateBeforeExtraction</key><true/>
<key>SUEnableAutomaticChecks</key><false/>
<key>SUAllowsAutomaticUpdates</key><false/>
<key>SUEnableSystemProfiling</key><false/>
<key>SUShowReleaseNotes</key><false/>"
  fi
  # Development (debug) builds use an isolated bundle ID so launching build/Winnel.app never
  # touches or upgrades a developer's production vault or Keychain item.
  if [ "$configuration" = release ] || [ "${WINNEL_RELEASE_IDENTITY:-0}" = 1 ]; then
    bundle_id="org.madeordinary.winnel"
  else
    bundle_id="org.madeordinary.winnel.dev"
  fi
  agent_app='<true/>'
  if [ "$product" = WinnelFixture ]; then bundle_id="org.madeordinary.winnel.fixture"; agent_app='<false/>'; fi
  cat > "$app_path/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>$product</string>
<key>CFBundleIdentifier</key><string>$bundle_id</string>
<key>CFBundleName</key><string>$product</string>
<key>CFBundleDisplayName</key><string>$product</string>
<key>CFBundleIconFile</key><string>Winnel.icns</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>$WINNEL_VERSION</string>
<key>CFBundleVersion</key><string>$WINNEL_BUILD</string>
<key>CFBundleDevelopmentRegion</key><string>en</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
<key>LSUIElement</key>$agent_app
<key>NSHighResolutionCapable</key><true/>
<key>NSHumanReadableCopyright</key><string>Copyright © 2026 Made Ordinary. MIT.</string>
<key>UTExportedTypeDeclarations</key><array><dict>
  <key>UTTypeIdentifier</key><string>org.madeordinary.winnel.item-drag-id</string>
  <key>UTTypeDescription</key><string>Winnel Internal Item Drag Identifier</string>
  <key>UTTypeConformsTo</key><array><string>public.data</string></array>
</dict><dict>
  <key>UTTypeIdentifier</key><string>org.madeordinary.winnel.shelf-reorder</string>
  <key>UTTypeDescription</key><string>Winnel Internal Drop Shelf Reorder Identifier</string>
  <key>UTTypeConformsTo</key><array><string>public.data</string></array>
</dict></array>
$update_keys
</dict></plist>
PLIST
  /usr/bin/codesign --force --sign - "$app_path"
  /usr/bin/codesign --verify --strict "$app_path"
done
printf 'Built ad-hoc development bundles in %s/build\n' "$PWD"
