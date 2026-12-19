#!/bin/bash
# Extract compile-time localization keys; --check reports stale English resources without writing them.
set -euo pipefail
cd "$(dirname "$0")/.."
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
export CLANG_MODULE_CACHE_PATH="$PWD/.build/module-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$PWD/.build/module-cache"
winnel_sdk_path=$(xcrun --sdk macosx --show-sdk-path)
mkdir -p build/localization
build_flags=(--sdk "$winnel_sdk_path" --disable-sandbox --product Winnel)
if [ -n "${WINNEL_BUILD_SYSTEM:-}" ]; then
  build_flags=(--build-system "$WINNEL_BUILD_SYSTEM" "${build_flags[@]}")
elif xcrun swift build --help 2>&1 | grep -q -- '--build-system'; then
  build_flags=(--build-system native "${build_flags[@]}")
fi
xcrun swift build "${build_flags[@]}" \
  -Xswiftc -emit-localized-strings -Xswiftc -emit-localized-strings-path -Xswiftc "$PWD/build/localization"
python3 scripts/localization-catalog.py "${1:---write}"
