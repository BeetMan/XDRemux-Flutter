#!/bin/bash
# Build the Rust core as ONE static library per Apple slice and wrap the
# slices into an XCFramework for the native SwiftUI app (apps/apple).
#
#   apps/apple/Frameworks/XDRemuxCore.xcframework
#     ├── macos-arm64/            libXDRemuxCore.a + Headers/
#     ├── ios-arm64/              libXDRemuxCore.a + Headers/
#     └── ios-arm64-simulator/    libXDRemuxCore.a + Headers/
#
# By default the core encodes HEVC with VideoToolbox only: libXDRemuxCore.a is
# the Rust staticlib as built, nothing from x265 is compiled or merged and
# vendor/x265 is not needed. This is the App Store variant.
#
# With XDREMUX_APPLE_HEVC=vt+x265 (GitHub releases and TestFlight) or =x265 each
# libXDRemuxCore.a = libxdremux_core.a (which then also bundles x265_helper
# and the optional Main10 archive) + libx265.a (8-bit encoder), merged with
# libtool so the SPM binaryTarget links a single archive. x265 is C++, so
# those builds add `link "c++"` to the module map in Headers/: importing the
# module links libc++ automatically and consumers declare nothing.
#
# This script never writes into apps/flutter/*; it is independent of
# build_ios.sh / build_ios_sim.sh, which stage archives for the Flutter app.
#
# Env:
#   XDREMUX_APPLE_LIBHEIF        1 (default) includes libheif, 0 builds Rust only
#   XDREMUX_APPLE_LIBHEIF_ROOT   dependency cache for build-libheif-apple.sh
#   XDREMUX_APPLE_SLICES   space-separated subset of: macos ios ios-sim (default: all)
#   XDREMUX_APPLE_ARCHS    architectures for macos: "arm64" (default; Intel
#                          Macs are not supported) or "arm64 x86_64"
#                          (device iOS is always arm64 only)
#   XDREMUX_APPLE_SIM_ARCHS
#                          architectures for ios-sim (default: XDREMUX_APPLE_ARCHS).
#                          The app's simulator target excludes x86_64, so an
#                          x86_64 macOS build must keep the simulator slice on
#                          arm64 to stay usable next to the arm64 transfer
#                          framework.
#   XDREMUX_APPLE_HEVC     HEVC encoder(s) in the core: vt (default,
#                          VideoToolbox only), vt+x265 (both, chosen at run
#                          time, VideoToolbox by default), or x265 (x265 only)
#   XDREMUX_MAIN10         0 to skip the Main10 (10-bit) x265 build (default 1;
#                          only meaningful when x265 is included)
#   XDREMUX_APPLE_OUT      output dir (default: ../../apps/apple/Frameworks)
#   IPHONEOS_DEPLOYMENT_TARGET / MACOSX_DEPLOYMENT_TARGET (defaults 17.0 / 14.0)
#
# Prereqs: rustup target add aarch64-apple-darwin aarch64-apple-ios aarch64-apple-ios-sim
#          (plus x86_64-apple-darwin x86_64-apple-ios for XDREMUX_APPLE_ARCHS="arm64 x86_64");
#          a vendored x265 checkout in vendor/x265 only when x265 is included.
set -euo pipefail
cd "$(dirname "$0")"   # -> xdremux/rust

SLICES="${XDREMUX_APPLE_SLICES:-macos ios ios-sim}"
ARCHS="${XDREMUX_APPLE_ARCHS:-arm64}"
SIM_ARCHS="${XDREMUX_APPLE_SIM_ARCHS:-$ARCHS}"
OUT="${XDREMUX_APPLE_OUT:-../../apps/apple/Frameworks}"
export IPHONEOS_DEPLOYMENT_TARGET="${IPHONEOS_DEPLOYMENT_TARGET:-17.0}"
export MACOSX_DEPLOYMENT_TARGET="${MACOSX_DEPLOYMENT_TARGET:-14.0}"
JOBS="$(sysctl -n hw.ncpu)"
HEVC="${XDREMUX_APPLE_HEVC:-vt}"
case "$HEVC" in
  x265) HEVC_BACKEND="x265" ;;
  vt) HEVC_BACKEND="videotoolbox" ;;
  vt+x265) HEVC_BACKEND="videotoolbox+x265" ;;
  *) echo "unknown XDREMUX_APPLE_HEVC: $HEVC (x265, vt or vt+x265)" >&2; exit 2 ;;
esac
# build.rs reads this; every cargo build below inherits it.
export XDREMUX_HEVC_BACKEND="$HEVC_BACKEND"
# Exported so build.rs applies the same switch (0 skips the Main10 link
# instead of picking up a stale archive from the platform directory).
export XDREMUX_MAIN10="${XDREMUX_MAIN10:-1}"

TARGET_DIR="$(cargo metadata --format-version 1 --no-deps \
  | python3 -c 'import json,sys;print(json.load(sys.stdin)["target_directory"])')"
if [[ "${XDREMUX_APPLE_LIBHEIF:-1}" == 0 ]]; then
  unset XDREMUX_APPLE_LIBHEIF_ROOT
else
  XDREMUX_APPLE_LIBHEIF_ROOT="${XDREMUX_APPLE_LIBHEIF_ROOT:-$TARGET_DIR/apple-libheif}"
fi
STAGE="$TARGET_DIR/apple-xcframework"
rm -rf "$STAGE"; mkdir -p "$STAGE"

# build_x265 <build_dir> <cmake system args...>
# (Re)configures $dir unless libx265.a exists AND the cached CMakeCache.txt
# matches the CMAKE_OSX_SYSROOT / CMAKE_OSX_DEPLOYMENT_TARGET this run passes
# in the cmake args. Cache values are read regardless of the cache-entry type
# CMake recorded them with (PATH, STRING, UNINITIALIZED); an empty cached
# sysroot (older macOS configures that passed none) therefore always counts
# as stale. A stale directory is removed first so objects built against the
# old SDK or deployment target cannot leak into the new archive; sibling dirs
# (other archs/bit depths, backups, the sources and Cargo caches) are kept.
build_x265() {
  local dir="$1"; shift
  local want_sysroot="" want_target="" arg
  for arg in "$@"; do
    case "$arg" in
      -DCMAKE_OSX_SYSROOT=*) want_sysroot="${arg#-DCMAKE_OSX_SYSROOT=}" ;;
      -DCMAKE_OSX_DEPLOYMENT_TARGET=*) want_target="${arg#-DCMAKE_OSX_DEPLOYMENT_TARGET=}" ;;
    esac
  done
  local cache="$dir/CMakeCache.txt" cached_sysroot="" cached_target=""
  if [ -f "$cache" ]; then
    cached_sysroot="$(sed -n 's/^CMAKE_OSX_SYSROOT:[^=]*=//p' "$cache" | head -n 1)"
    cached_target="$(sed -n 's/^CMAKE_OSX_DEPLOYMENT_TARGET:[^=]*=//p' "$cache" | head -n 1)"
  fi
  if [ ! -f "$dir/libx265.a" ] || [ "$cached_sysroot" != "$want_sysroot" ] \
    || [ "$cached_target" != "$want_target" ]; then
    echo "==> x265: (re)configuring $dir (cached sysroot='$cached_sysroot' target='$cached_target'; expected sysroot='$want_sysroot' target='$want_target')" >&2
    rm -rf "$dir"
    cmake -S vendor/x265/source -B "$dir" "$@" \
      -DENABLE_SHARED=OFF -DENABLE_CLI=OFF -DENABLE_ASSEMBLY=OFF \
      -DCMAKE_BUILD_TYPE=Release >/dev/null
  fi
  cmake --build "$dir" --target x265-static -j"$JOBS"
}

# arch_lib <arch> <rust_target> <out> <x265_dir> <x265_10bit_dir> <cmake system args...>
# Build directly in the caller's shell: Bash clears errexit in command
# substitutions. The x265 dirs are the arm64 names; x86_64 gets a "_x86_64"
# suffix so both can live in vendor/x265 side by side.
arch_lib() {
  local arch="$1" rust_target="$2" out="$3" x265_dir="$4" x265_10bit_dir="$5"; shift 5
  local decoder_features="" sdk
  if [[ -n "${XDREMUX_APPLE_LIBHEIF_ROOT:-}" ]]; then
    case "$rust_target" in
      *-darwin) sdk=macosx ;;
      *-ios-sim|x86_64-apple-ios) sdk=iphonesimulator ;;
      *-ios) sdk=iphoneos ;;
    esac
    export XDREMUX_LIBHEIF_PREFIX="$XDREMUX_APPLE_LIBHEIF_ROOT/$sdk-$arch"
    ../../tools/native/build-libheif-apple.sh "$XDREMUX_APPLE_LIBHEIF_ROOT" "$sdk" "$arch" >&2 || return 1
    if [[ ! -d "$STAGE/decoder-licenses" ]]; then cp -R "$XDREMUX_LIBHEIF_PREFIX/licenses" "$STAGE/decoder-licenses"; fi
    decoder_features=libheif-decoder
  fi
  if [ "$HEVC" = "vt" ]; then
    echo "==> Rust staticlib ($rust_target, VideoToolbox only)" >&2
    cargo build --features "$decoder_features" --target "$rust_target" --release --lib >&2
    cp "$TARGET_DIR/$rust_target/release/libxdremux_core.a" "$out"
    return
  fi
  if [ "$arch" = "x86_64" ]; then
    x265_dir="${x265_dir}_x86_64"; x265_10bit_dir="${x265_10bit_dir}_x86_64"
  fi
  echo "==> x265 ($rust_target)" >&2
  build_x265 "$x265_dir" "$@" -DCMAKE_OSX_ARCHITECTURES="$arch" >&2
  # A fresh x265 checkout has no staged headers for the Rust C++ helpers.
  mkdir -p vendor/x265/include
  cp vendor/x265/source/x265.h "$x265_dir/x265_config.h" vendor/x265/include/
  local main10_dir=""
  if [ "${XDREMUX_MAIN10:-1}" != "0" ]; then
    echo "==> x265 Main10 ($rust_target)" >&2
    build_x265 "$x265_10bit_dir" "$@" -DCMAKE_OSX_ARCHITECTURES="$arch" \
      -DHIGH_BIT_DEPTH=ON -DEXPORT_C_API=OFF >&2
    main10_dir="$(cd "$x265_10bit_dir" && pwd)"
  fi
  echo "==> Rust staticlib ($rust_target)" >&2
  XDREMUX_X265_DIR="$PWD/$x265_dir" XDREMUX_X265_MAIN10_DIR="$main10_dir" \
    cargo build --features "$decoder_features" --target "$rust_target" --release --lib >&2
  libtool -static -o "$out" \
    "$TARGET_DIR/$rust_target/release/libxdremux_core.a" \
    "$x265_dir/libx265.a" >&2
}

# slice <name-with-ARCH> <archs> <x265_dir> <x265_10bit_dir> <rust_arm64> <rust_x86_64> <cmake args...>
slice() {
  local name="$1" archs="$2" x265_dir="$3" x265_10bit_dir="$4" rt_arm="$5" rt_x86="$6"; shift 6
  local libs=() built=() a target out
  for a in $archs; do
    case "$a" in
      arm64) target="$rt_arm" ;;
      x86_64) [ -n "$rt_x86" ] || continue; target="$rt_x86" ;;
      *) echo "unknown arch: $a" >&2; exit 2 ;;
    esac
    out="$STAGE/arch-$target.a"
    arch_lib "$a" "$target" "$out" "$x265_dir" "$x265_10bit_dir" "$@"
    libs+=("$out")
    built+=("$a")
  done
  # Slice directory name follows xcodebuild's own convention (arm64_x86_64).
  local archtag; archtag="$(IFS=_; echo "${built[*]}")"
  local dest="$STAGE/${name/ARCH/$archtag}"; mkdir -p "$dest"
  lipo -create "${libs[@]}" -output "$dest/libXDRemuxCore.a"
  cp -R include "$dest/Headers"
  if [[ "$HEVC" != "vt" || -n "${XDREMUX_APPLE_LIBHEIF_ROOT:-}" ]]; then
    sed -i '' 's|^}$|    link "c++"\
}|' "$dest/Headers/module.modulemap"
    grep -q 'link "c++"' "$dest/Headers/module.modulemap"
  fi
  if [[ -n "${XDREMUX_APPLE_LIBHEIF_ROOT:-}" ]]; then
    sed -i '' 's|^}$|    link "z"\
}|' "$dest/Headers/module.modulemap"
  fi
  rm -f "${libs[@]}"
}

for s in $SLICES; do
  case "$s" in
    macos)
      sdk="$(xcrun --sdk macosx --show-sdk-path)"
      slice macos-ARCH "$ARCHS" \
        vendor/x265/build_desktop vendor/x265/build_desktop_10bit \
        aarch64-apple-darwin x86_64-apple-darwin \
        -DCMAKE_OSX_SYSROOT="$sdk" \
        -DCMAKE_OSX_DEPLOYMENT_TARGET="$MACOSX_DEPLOYMENT_TARGET" ;;
    ios)
      sdk="$(xcrun --sdk iphoneos --show-sdk-path)"
      slice ios-ARCH arm64 \
        vendor/x265/build_ios vendor/x265/build_ios_10bit \
        aarch64-apple-ios "" \
        -DCMAKE_SYSTEM_NAME=iOS \
        -DCMAKE_OSX_SYSROOT="$sdk" \
        -DCMAKE_OSX_DEPLOYMENT_TARGET="$IPHONEOS_DEPLOYMENT_TARGET" ;;
    ios-sim)
      sdk="$(xcrun --sdk iphonesimulator --show-sdk-path)"
      slice ios-ARCH-simulator "$SIM_ARCHS" \
        vendor/x265/build_ios_sim vendor/x265/build_ios_sim_10bit \
        aarch64-apple-ios-sim x86_64-apple-ios \
        -DCMAKE_SYSTEM_NAME=iOS \
        -DCMAKE_OSX_SYSROOT="$sdk" \
        -DCMAKE_OSX_DEPLOYMENT_TARGET="$IPHONEOS_DEPLOYMENT_TARGET" ;;
    *) echo "unknown slice: $s" >&2; exit 2 ;;
  esac
done

echo "==> XCFramework"
mkdir -p "$OUT"; rm -rf "$OUT/XDRemuxCore.xcframework"
rm -rf "$OUT/HEIFLicenses"
if [[ -d "$STAGE/decoder-licenses" ]]; then
  mv "$STAGE/decoder-licenses" "$OUT/HEIFLicenses"
fi
args=()
for d in "$STAGE"/*/; do
  args+=(-library "$d/libXDRemuxCore.a" -headers "$d/Headers")
done
xcodebuild -create-xcframework "${args[@]}" -output "$OUT/XDRemuxCore.xcframework" >/dev/null

echo "==> Build record"
{
  echo "rust_commit=$(git rev-parse HEAD)"
  echo "rustc=$(rustc --version)"
  echo "xcode=$(xcodebuild -version | tr '\n' ' ')"
  echo "core_version=$(grep -m1 '^version' Cargo.toml | cut -d'"' -f2)"
  echo "hevc_backend=$HEVC"
  echo "slices=$SLICES"
  if [[ -n "${XDREMUX_APPLE_LIBHEIF_ROOT:-}" ]]; then echo "decoders=libheif rust"; fi
  echo "archs=$ARCHS"
  for d in "$STAGE"/*/; do
    echo "$(basename "$d")=$(shasum -a 256 "$d/libXDRemuxCore.a" | cut -d' ' -f1)"
  done
} | tee "$OUT/XDRemuxCore.xcframework/BUILD_RECORD.txt"

if [[ " $SLICES " == *" macos "* ]] && [[ " $ARCHS " == *" arm64 "* ]] \
  && [ "$(uname -s)" = "Darwin" ] \
  && [ -f "../apple-texture-adapter/Package.swift" ]; then
  echo "==> Apple Texture Adapter (macos arm64)"
  swift build --package-path ../apple-texture-adapter -c release --arch arm64 >&2
  cp "../apple-texture-adapter/.build/release/xdremux-texture-adapter" "$OUT/xdremux-texture-adapter"
fi

echo "done: $OUT/XDRemuxCore.xcframework"
