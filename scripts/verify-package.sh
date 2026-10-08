#!/bin/bash
# Verify the standalone development archive, including resources without build-tree access.
set -euo pipefail
cd "$(dirname "$0")/.."
winnel_extract=$(mktemp -d "${TMPDIR:-/tmp}/winnel-package-check.XXXXXX")
trap 'rm -rf "$winnel_extract"' EXIT
/usr/bin/ditto -x -k build/distribution/Winnel-0.1.0-development.zip "$winnel_extract"
winnel_app="$winnel_extract/Winnel.app"
/usr/bin/codesign --verify --strict "$winnel_app"
cmp build/Winnel.app/Contents/MacOS/Winnel "$winnel_app/Contents/MacOS/Winnel"
cmp LICENSE "$winnel_app/Contents/Resources/LICENSE.txt"
for file in Localizable.strings Localizable.stringsdict; do
  cmp "Sources/WinnelApp/Resources/en.lproj/$file" "$winnel_app/Contents/Resources/Winnel_WinnelApp.bundle/en.lproj/$file"
done
/usr/bin/sandbox-exec -D "WINNEL_BUILD_PATH=$PWD/.build" \
  -p '(version 1) (allow default) (deny network*) (deny file-read* (subpath (param "WINNEL_BUILD_PATH")))' \
  "$winnel_app/Contents/MacOS/Winnel" --verify-localization
printf 'Extracted development package verified with build-tree access denied.\n'
