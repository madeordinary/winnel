#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
# Xcode27 SwiftBuild stamps SDK14.0 here; native SwiftPM records the selected SDK correctly.
winnel_sdk_path=$(xcrun --sdk macosx --show-sdk-path)
export CLANG_MODULE_CACHE_PATH="$PWD/.build-performance/module-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$PWD/.build-performance/module-cache"
output_directory="${1:-$PWD/build/performance-$(date -u +%Y%m%dT%H%M%SZ)}"
output_directory=$(python3 -c 'import os, sys; print(os.path.realpath(sys.argv[1]))' "$output_directory")
build_root=$(python3 -c 'import os, sys; print(os.path.realpath(sys.argv[1]))' "$PWD/build")
case "$output_directory" in "$build_root"/*) ;; *) printf 'Performance output must be an absolute project build subdirectory.\n' >&2; exit 2;; esac
idle_seconds="${IDLE_SECONDS:-1800}"
build_flags=(--sdk "$winnel_sdk_path" --disable-sandbox -c release --scratch-path "$PWD/.build-performance")
if xcrun swift build --help 2>&1 | grep -q -- '--build-system'; then build_flags=(--build-system native "${build_flags[@]}"); fi
xcrun swift build "${build_flags[@]}" --product Winnel
bin_path=$(xcrun swift build "${build_flags[@]}" --show-bin-path)
sparkle_dirs=("$PWD"/.build-performance/artifacts/*/Sparkle)
[ "${#sparkle_dirs[@]}" -eq 1 ] && [ -d "${sparkle_dirs[0]}" ] || { echo "Expected Sparkle artifact under .build-performance/artifacts" >&2; exit 1; }
mkdir -p "$output_directory"
bench_app="$output_directory/Winnel-benchmark.app"
staging_app=$(mktemp -d "$output_directory/.staging-benchmark.XXXXXX")
trap 'rm -rf "$staging_app"' EXIT
mkdir -p "$staging_app/Contents/MacOS" "$staging_app/Contents/Frameworks" "$staging_app/Contents/Resources"
cp "$bin_path/Winnel" "$staging_app/Contents/MacOS/Winnel"
/usr/bin/ditto "$bin_path/Winnel_WinnelApp.bundle" "$staging_app/Contents/Resources/Winnel_WinnelApp.bundle"
/usr/bin/ditto "${sparkle_dirs[0]}/Sparkle.xcframework/macos-arm64_x86_64/Sparkle.framework" "$staging_app/Contents/Frameworks/Sparkle.framework"
rm -rf "$bench_app"
mv "$staging_app" "$bench_app"
trap - EXIT
shasum -a 256 "$bench_app/Contents/MacOS/Winnel" > "$output_directory/binary-sha256.txt"
find Sources -type f | sort | while IFS= read -r source_file; do shasum -a 256 "$source_file"; done > "$output_directory/source-sha256.txt"
xcrun swift --version > "$output_directory/swift-version.txt"
xcodebuild -version > "$output_directory/xcode-version.txt"
exec "$bench_app/Contents/MacOS/Winnel" --performance "$output_directory" --idle-seconds "$idle_seconds"
