#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
# Xcode27 SwiftBuild stamps SDK14.0 here; native SwiftPM records the selected SDK correctly.
winnel_sdk_path=$(xcrun --sdk macosx --show-sdk-path)
export CLANG_MODULE_CACHE_PATH="$PWD/.build/module-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$PWD/.build/module-cache"
test_flags=(--sdk "$winnel_sdk_path" --disable-sandbox)
if [ -n "${WINNEL_BUILD_SYSTEM:-}" ]; then
  test_flags=(--build-system "$WINNEL_BUILD_SYSTEM" "${test_flags[@]}")
elif xcrun swift test --help 2>&1 | grep -q -- '--build-system'; then
  test_flags=(--build-system native "${test_flags[@]}")
fi
exec xcrun swift test "${test_flags[@]}" "$@"
