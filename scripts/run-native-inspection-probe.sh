#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
case "$#:${1:-}" in
  1:--plain|1:--group) ;;
  *) printf 'Usage: %s --plain|--group\n' "$0" >&2; exit 2 ;;
esac
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
app_path="$PWD/build/AXGroupProbe.app"
mkdir -p "$app_path/Contents/MacOS" "$PWD/build/native-probe-module-cache"
xcrun swiftc -swift-version 6 -target "$(uname -m)-apple-macosx14.0" \
  -module-cache-path "$PWD/build/native-probe-module-cache" \
  scripts/native-inspection-probe.swift -o "$app_path/Contents/MacOS/NativeInspectionProbe"
cat > "$app_path/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>NativeInspectionProbe</string>
<key>CFBundleIdentifier</key><string>org.madeordinary.winnel.inspectionprobe</string>
<key>CFBundleName</key><string>AXGroupProbe</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>LSUIElement</key><false/>
<key>LSMinimumSystemVersion</key><string>14.0</string>
</dict></plist>
PLIST
codesign --force --sign - "$app_path"
codesign --verify --strict "$app_path"
exec "$app_path/Contents/MacOS/NativeInspectionProbe" "$1"
