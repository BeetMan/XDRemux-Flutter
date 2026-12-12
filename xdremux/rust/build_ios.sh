#!/bin/bash
# Build the Rust core + x265 static libraries for iOS (arm64 device).
# Outputs are copied into ios/Runner/Frameworks for the Xcode linker.
#
#   - target/aarch64-apple-ios/release/libxdremux_core.a   (Rust staticlib)
#   - vendor/x265/build_ios/libx265.a                       (x265 static)
#   - <cargo build out>/libx265_helper.a                    (C helper)
#
# Prereqs: rustup target add aarch64-apple-ios
set -euo pipefail
cd "$(dirname "$0")"   # -> xdremux/rust

# rustc links the iOS staticlib at its own default minimum (iOS 10) while the C
# dependencies (zstd, x265 helper) are compiled against the installed SDK. With
# a modern SDK that mismatch fails the cdylib link with
# "Undefined symbols ... ___chkstk_darwin". Pin the deployment target so a clean
# rebuild matches the app's iOS 15 minimum.
export IPHONEOS_DEPLOYMENT_TARGET="${IPHONEOS_DEPLOYMENT_TARGET:-15.0}"

# Both HEVC encoders: VideoToolbox (the GPU hardware encoding switch) and x265
# (the default). The app picks one at run time through xdremux_set_hevc_encoder.
export XDREMUX_HEVC_BACKEND="${XDREMUX_HEVC_BACKEND:-videotoolbox+x265}"

DEST="../../apps/flutter/ios/Runner/Frameworks"
mkdir -p "$DEST"

X265_SDK="${IPHONEOS_SDK:-$(xcrun --sdk iphoneos --show-sdk-path)}"
X265_IOS_TARGET="arm64-apple-ios${IPHONEOS_DEPLOYMENT_TARGET}"
# Plain NEON only: x265 has no run-time CPU detection under CMAKE_SYSTEM_NAME=iOS,
# and its custom .S assembly command omits --target (defaulting to macOS).
X265_IOS_ASM_FLAGS=(
  -DENABLE_ASSEMBLY=ON
  -DENABLE_NEON_DOTPROD=OFF -DENABLE_NEON_I8MM=OFF
  -DENABLE_SVE=OFF -DENABLE_SVE2=OFF -DENABLE_SVE2_BITPERM=OFF
  "-DASM_FLAGS=--target=${X265_IOS_TARGET};-isysroot;${X265_SDK}"
)
x265_needs_configure() {
  [ ! -f "$1/libx265.a" ] ||
    ! grep -q '^ENABLE_ASSEMBLY:BOOL=ON$' "$1/CMakeCache.txt" 2>/dev/null ||
    ! grep -q "ASM_FLAGS:.*--target=${X265_IOS_TARGET}" "$1/CMakeCache.txt" 2>/dev/null
}

echo "==> x265 (iOS arm64, baseline NEON)"
if x265_needs_configure vendor/x265/build_ios; then
  rm -rf vendor/x265/build_ios
  cmake -S vendor/x265/source -B vendor/x265/build_ios \
    -DCMAKE_SYSTEM_NAME=iOS \
    -DCMAKE_OSX_SYSROOT="$X265_SDK" \
    -DCMAKE_OSX_ARCHITECTURES=arm64 \
    -DCMAKE_OSX_DEPLOYMENT_TARGET="$IPHONEOS_DEPLOYMENT_TARGET" \
    -DENABLE_SHARED=OFF -DENABLE_CLI=OFF "${X265_IOS_ASM_FLAGS[@]}" \
    -DCMAKE_BUILD_TYPE=Release
fi
cmake --build vendor/x265/build_ios --target x265-static -j8

# Optional Main10 encoder for the Styles linear thumbnail (set XDREMUX_MAIN10=0
# to skip). EXPORT_C_API=OFF puts the objects in namespace x265_10bit; build.rs
# bundles this archive into libxdremux_core.a, so nothing extra is staged.
if [ "${XDREMUX_MAIN10:-1}" != "0" ]; then
  echo "==> x265 10-bit (iOS arm64, baseline NEON)"
  if x265_needs_configure vendor/x265/build_ios_10bit; then
    rm -rf vendor/x265/build_ios_10bit
    cmake -S vendor/x265/source -B vendor/x265/build_ios_10bit \
      -DCMAKE_SYSTEM_NAME=iOS \
      -DCMAKE_OSX_SYSROOT="$X265_SDK" \
      -DCMAKE_OSX_ARCHITECTURES=arm64 \
      -DCMAKE_OSX_DEPLOYMENT_TARGET="$IPHONEOS_DEPLOYMENT_TARGET" \
      -DENABLE_SHARED=OFF -DENABLE_CLI=OFF "${X265_IOS_ASM_FLAGS[@]}" \
      -DHIGH_BIT_DEPTH=ON -DEXPORT_C_API=OFF \
      -DCMAKE_BUILD_TYPE=Release
  fi
  cmake --build vendor/x265/build_ios_10bit --target x265-static -j8
fi

# Workspace root may redirect the target dir (repo root Cargo.toml workspace),
# so resolve it via cargo metadata instead of assuming ./target.
TARGET_DIR="$(cargo metadata --format-version 1 --no-deps | python3 -c 'import json,sys;print(json.load(sys.stdin)["target_directory"])')"

echo "==> Rust staticlib (aarch64-apple-ios)"
cargo build --target aarch64-apple-ios --release --lib

HELPER="$(find "$TARGET_DIR/aarch64-apple-ios/release/build" -name libx265_helper.a | head -1)"
cp "$TARGET_DIR/aarch64-apple-ios/release/libxdremux_core.a" "$DEST/"
cp vendor/x265/build_ios/libx265.a "$DEST/"
cp "$HELPER" "$DEST/"

# Also stage into a space-free path for the Xcode -L (the repo path has spaces,
# which breaks an unquoted linker -L flag).
STAGE="$HOME/xdremux_ios_libs"
mkdir -p "$STAGE"
cp "$DEST"/lib*.a "$STAGE/"
echo "==> staged to $STAGE"
echo "==> done. Libraries in $DEST:"
ls -la "$DEST"
