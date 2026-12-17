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
# Exported so build.rs applies the same switch (0 skips the Main10 link
# instead of picking up a stale archive from the platform directory).
export XDREMUX_MAIN10="${XDREMUX_MAIN10:-1}"

DEST="../../apps/flutter/ios/Runner/Frameworks"
mkdir -p "$DEST"

X265_SDK="${IPHONEOS_SDK:-$(xcrun --sdk iphoneos --show-sdk-path)}"
X265_DEPLOYMENT_TARGET="$IPHONEOS_DEPLOYMENT_TARGET"

# build_x265_dir <dir> <extra cmake args...>
# (Re)configures $dir unless libx265.a exists AND the cached CMakeCache.txt
# matches this run's SDK (CMAKE_OSX_SYSROOT) and deployment target
# (CMAKE_OSX_DEPLOYMENT_TARGET). Cache values are read regardless of the
# cache-entry type CMake recorded them with (PATH, STRING, UNINITIALIZED).
# A stale directory is removed first so objects built against the old SDK
# cannot leak into the new archive; sibling dirs (other archs/bit depths,
# backups, the sources and Cargo caches) are left untouched.
build_x265_dir() {
  local dir="$1"; shift
  local cache="$dir/CMakeCache.txt" cached_sysroot="" cached_target=""
  if [ -f "$cache" ]; then
    cached_sysroot="$(sed -n 's/^CMAKE_OSX_SYSROOT:[^=]*=//p' "$cache" | head -n 1)"
    cached_target="$(sed -n 's/^CMAKE_OSX_DEPLOYMENT_TARGET:[^=]*=//p' "$cache" | head -n 1)"
  fi
  if [ ! -f "$dir/libx265.a" ] || [ "$cached_sysroot" != "$X265_SDK" ] \
    || [ "$cached_target" != "$X265_DEPLOYMENT_TARGET" ]; then
    echo "==> x265: (re)configuring $dir (cached sysroot='$cached_sysroot' target='$cached_target'; expected sysroot='$X265_SDK' target='$X265_DEPLOYMENT_TARGET')"
    rm -rf "$dir"
    cmake -S vendor/x265/source -B "$dir" \
      -DCMAKE_SYSTEM_NAME=iOS \
      -DCMAKE_OSX_SYSROOT="$X265_SDK" \
      -DCMAKE_OSX_ARCHITECTURES=arm64 \
      -DCMAKE_OSX_DEPLOYMENT_TARGET="$X265_DEPLOYMENT_TARGET" \
      -DENABLE_SHARED=OFF -DENABLE_CLI=OFF -DENABLE_ASSEMBLY=OFF \
      "$@" -DCMAKE_BUILD_TYPE=Release
  fi
  cmake --build "$dir" --target x265-static -j8
}

echo "==> x265 (iOS arm64, no assembly)"
build_x265_dir vendor/x265/build_ios

# Optional Main10 encoder for the Styles linear thumbnail (set XDREMUX_MAIN10=0
# to skip). EXPORT_C_API=OFF puts the objects in namespace x265_10bit; build.rs
# bundles this archive into libxdremux_core.a, so nothing extra is staged.
if [ "${XDREMUX_MAIN10:-1}" != "0" ]; then
  echo "==> x265 10-bit (iOS arm64, no assembly)"
  build_x265_dir vendor/x265/build_ios_10bit -DHIGH_BIT_DEPTH=ON -DEXPORT_C_API=OFF
fi

# build.rs compiles the x265 helper against vendor/x265/include/x265_config.h.
# Sync it from this run's 8-bit configure so a cold checkout (or a CI cache
# hit, where no configure-only pass runs separately) always has the header
# before Cargo starts.
mkdir -p vendor/x265/include
cp vendor/x265/build_ios/x265_config.h vendor/x265/include/x265_config.h

# Workspace root may redirect the target dir (repo root Cargo.toml workspace),
# so resolve it via cargo metadata instead of assuming ./target.
TARGET_DIR="$(cargo metadata --format-version 1 --no-deps | python3 -c 'import json,sys;print(json.load(sys.stdin)["target_directory"])')"

echo "==> Rust staticlib (aarch64-apple-ios)"
cargo build --locked --target aarch64-apple-ios --release --lib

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
