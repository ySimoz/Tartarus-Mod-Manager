#!/usr/bin/env bash
set -euo pipefail

export PATH="/opt/homebrew/bin:$HOME/.cargo/bin:$PATH"
export MACOSX_DEPLOYMENT_TARGET="14.0"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LOADER_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
BUILD_DIR="$LOADER_DIR/build"
CMAKE_BUILD_DIR="$BUILD_DIR/cmake"
OUT_DYLIB="$BUILD_DIR/libHell2Modding.dylib"

mkdir -p "$BUILD_DIR"

echo "Building lovely-lib (Rust, arm64, macOS 14.0+)..."
(cd "$LOADER_DIR/third_party/lovely-lib" && cargo build --release)

echo "Configuring and building libHell2Modding.dylib (CMake + Dobby, macOS 14.0+)..."
cmake -S "$LOADER_DIR" -B "$CMAKE_BUILD_DIR" \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_OSX_ARCHITECTURES=arm64 \
    -DCMAKE_OSX_DEPLOYMENT_TARGET=14.0

cmake --build "$CMAKE_BUILD_DIR" --target Hell2Modding -j"$(sysctl -n hw.ncpu)"

cp -f "$CMAKE_BUILD_DIR/libHell2Modding.dylib" "$OUT_DYLIB"
codesign --force --sign - "$OUT_DYLIB"
codesign --verify --strict "$OUT_DYLIB"

echo "Built and signed: $OUT_DYLIB"
lipo -archs "$OUT_DYLIB"
