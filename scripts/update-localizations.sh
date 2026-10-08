#!/bin/bash
# Extract compile-time localization keys; --check reports stale English resources without writing them.
set -euo pipefail
cd "$(dirname "$0")/.."
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
export CLANG_MODULE_CACHE_PATH="$PWD/.build/module-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$PWD/.build/module-cache"
winnel_sdk_path=$(xcrun --sdk macosx --show-sdk-path)
mkdir -p build/localization
xcrun swift build --build-system native --sdk "$winnel_sdk_path" --disable-sandbox --product Winnel \
  -Xswiftc -emit-localized-strings -Xswiftc -emit-localized-strings-path -Xswiftc "$PWD/build/localization"
python3 scripts/localization-catalog.py "${1:---write}"
