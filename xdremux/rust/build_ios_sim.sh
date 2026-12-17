#!/bin/bash
# Build the Rust core + x265 static libraries for the iOS **simulator**
# (arm64, Apple Silicon host) so the Flutter app can run in a simulator such as
# the iPhone Duo.
#
#   - target/aarch64-apple-ios-sim/release/libxdremux_core.a (Rust staticlib)
#   - vendor/x265/build_ios_sim/libx265.a                    (x265 static)
#   - <cargo build out>/libx265_helper.a                     (C helper)
#
# The archives are staged into the same two places build_ios.sh writes, so the
# Podfile (which link-force-loads $HOME/xdremux_ios_libs) picks them up. Run
# build_ios.sh afterwards to restore the device archives — device builds fail
# with "building for 'iOS', but linking in object file ... built for
# 'iOS-simulator'" if the simulator archives are still staged.
#
# Prereqs: rustup target add aarch64-apple-ios-sim
set -euo pipefail
cd "$(dirname "$0")"   # -> xdremux/rust

# Both HEVC encoders: VideoToolbox (the GPU hardware encoding switch) and x265
# (the default). The app picks one at run time through xdremux_set_hevc_encoder.
export XDREMUX_HEVC_BACKEND="${XDREMUX_HEVC_BACKEND:-videotoolbox+x265}"
# Exported so build.rs applies the same switch (0 skips the Main10 link
# instead of picking up a stale archive from the platform directory).
export XDREMUX_MAIN10="${XDREMUX_MAIN10:-1}"
# Exported before it is read below: both the x265 configure and the Cargo
# build script (x265_helper, VT HEVC, Live Style Video objects) must build
# for the same minimum OS. Without the export Cargo fell back to the SDK's
# default (27.3) while x265 used 15.0.
export IPHONEOS_DEPLOYMENT_TARGET="${IPHONEOS_DEPLOYMENT_TARGET:-15.0}"

DEST="../../apps/flutter/ios/Runner/Frameworks"
mkdir -p "$DEST"

X265_SDK="${IPHONESIMULATOR_SDK:-$(xcrun --sdk iphonesimulator --show-sdk-path)}"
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

echo "==> x265 (iOS simulator arm64, no assembly)"
build_x265_dir vendor/x265/build_ios_sim

# Optional Main10 encoder (set XDREMUX_MAIN10=0 to skip); see build_ios.sh.
if [ "${XDREMUX_MAIN10:-1}" != "0" ]; then
  echo "==> x265 10-bit (iOS simulator arm64, no assembly)"
  build_x265_dir vendor/x265/build_ios_sim_10bit -DHIGH_BIT_DEPTH=ON -DEXPORT_C_API=OFF
fi

# build.rs compiles the x265 helper against vendor/x265/include/x265_config.h;
# keep it in sync with this run's 8-bit configure (see build_ios.sh).
mkdir -p vendor/x265/include
cp vendor/x265/build_ios_sim/x265_config.h vendor/x265/include/x265_config.h

# Workspace root may redirect the target dir (repo root Cargo.toml workspace),
# so resolve it via cargo metadata instead of assuming ./target.
TARGET_DIR="$(cargo metadata --format-version 1 --no-deps | python3 -c 'import json,sys;print(json.load(sys.stdin)["target_directory"])')"

echo "==> Rust staticlib (aarch64-apple-ios-sim)"
cargo build --locked --target aarch64-apple-ios-sim --release --lib

HELPER="$(find "$TARGET_DIR/aarch64-apple-ios-sim/release/build" -name libx265_helper.a | head -1)"
cp "$TARGET_DIR/aarch64-apple-ios-sim/release/libxdremux_core.a" "$DEST/"
cp vendor/x265/build_ios_sim/libx265.a "$DEST/"
cp "$HELPER" "$DEST/"

# Also stage into a space-free path for the Xcode -L (the repo path has spaces,
# which breaks an unquoted linker -L flag).
STAGE="$HOME/xdremux_ios_libs"
mkdir -p "$STAGE"
cp "$DEST"/lib*.a "$STAGE/"
echo "==> staged to $STAGE"
echo "==> done. Run: flutter run -d <simulator-udid>"
