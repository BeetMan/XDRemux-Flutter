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
# vendor/x265 is not needed. That is the build the App Store / TestFlight
# packages use.
#
# With XDREMUX_APPLE_HEVC=vt+x265 (GitHub release packages) or =x265 each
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

TARGET_DIR="$(cargo metadata --format-version 1 --no-deps \
  | python3 -c 'import json,sys;print(json.load(sys.stdin)["target_directory"])')"
STAGE="$TARGET_DIR/apple-xcframework"
rm -rf "$STAGE"; mkdir -p "$STAGE"

# build_x265 <build_dir> <asm_on:0|1> <expected_asm_target_or_empty> <cmake system args...>
# Reconfigures if the directory is missing or was configured without matching
# assembly/target flags (e.g. an older ENABLE_ASSEMBLY=OFF build).
build_x265() {
  local dir="$1" asm_on="$2" asm_target="$3"; shift 3
  local needs_cfg=0
  if [ ! -f "$dir/libx265.a" ]; then
    needs_cfg=1
  elif [ "$asm_on" = "1" ]; then
    if ! grep -q '^ENABLE_ASSEMBLY:BOOL=ON$' "$dir/CMakeCache.txt" 2>/dev/null; then
      needs_cfg=1
    elif [ -n "$asm_target" ] &&
      ! grep -q "ASM_FLAGS:.*--target=$asm_target" "$dir/CMakeCache.txt" 2>/dev/null; then
      needs_cfg=1
    fi
  fi
  if [ "$needs_cfg" = "1" ]; then
    rm -rf "$dir"
    cmake -S vendor/x265/source -B "$dir" "$@" \
      -DENABLE_SHARED=OFF -DENABLE_CLI=OFF \
      -DCMAKE_BUILD_TYPE=Release >/dev/null
  fi
  cmake --build "$dir" --target x265-static -j"$JOBS"
}

# arch_lib <slice_kind> <arch> <rust_target> <x265_dir> <x265_10bit_dir> <cmake system args...>
# Builds x265 + the Rust staticlib for one architecture and prints the merged
# archive path. The x265 dirs are the arm64 names; x86_64 gets a "_x86_64"
# suffix so both can live in vendor/x265 side by side.
arch_lib() {
  local slice_kind="$1" arch="$2" rust_target="$3" x265_dir="$4" x265_10bit_dir="$5"; shift 5
  local out="$STAGE/arch-$rust_target.a"
  if [ "$HEVC" = "vt" ]; then
    echo "==> Rust staticlib ($rust_target, VideoToolbox only)" >&2
    cargo build --target "$rust_target" --release --lib >&2
    cp "$TARGET_DIR/$rust_target/release/libxdremux_core.a" "$out"
    echo "$out"
    return
  fi
  if [ "$arch" = "x86_64" ]; then
    x265_dir="${x265_dir}_x86_64"; x265_10bit_dir="${x265_10bit_dir}_x86_64"
  fi
  local asm_on=0 asm_target="" asm_flags=()
  if [ "$arch" = "arm64" ]; then
    asm_on=1
    case "$slice_kind" in
      macos)
        # macOS arm64 has x265 run-time CPU detection (NEON/DotProd/I8MM).
        # Pin the macOS target triple on .S files so LC_BUILD_VERSION minos
        # matches MACOSX_DEPLOYMENT_TARGET instead of the host SDK version.
        asm_target="arm64-apple-macos${MACOSX_DEPLOYMENT_TARGET}"
        asm_flags=(
          -DENABLE_ASSEMBLY=ON
          "-DASM_FLAGS=--target=${asm_target}"
        )
        ;;
      ios)
        # iOS lacks x265 run-time CPU detection and x265's custom .S command
        # omits --target; pin baseline NEON and explicit iOS target triple.
        local ios_sdk
        ios_sdk="$(xcrun --sdk iphoneos --show-sdk-path)"
        asm_target="arm64-apple-ios${IPHONEOS_DEPLOYMENT_TARGET}"
        asm_flags=(
          -DENABLE_ASSEMBLY=ON
          -DENABLE_NEON_DOTPROD=OFF -DENABLE_NEON_I8MM=OFF
          -DENABLE_SVE=OFF -DENABLE_SVE2=OFF -DENABLE_SVE2_BITPERM=OFF
          "-DASM_FLAGS=--target=${asm_target};-isysroot;${ios_sdk}"
        )
        ;;
      ios-sim)
        local sim_sdk
        sim_sdk="$(xcrun --sdk iphonesimulator --show-sdk-path)"
        asm_target="arm64-apple-ios${IPHONEOS_DEPLOYMENT_TARGET}-simulator"
        asm_flags=(
          -DENABLE_ASSEMBLY=ON
          -DENABLE_NEON_DOTPROD=OFF -DENABLE_NEON_I8MM=OFF
          -DENABLE_SVE=OFF -DENABLE_SVE2=OFF -DENABLE_SVE2_BITPERM=OFF
          "-DASM_FLAGS=--target=${asm_target};-isysroot;${sim_sdk}"
        )
        ;;
    esac
  else
    asm_flags=(-DENABLE_ASSEMBLY=OFF)
  fi
  echo "==> x265 ($rust_target)" >&2
  build_x265 "$x265_dir" "$asm_on" "$asm_target" "$@" -DCMAKE_OSX_ARCHITECTURES="$arch" "${asm_flags[@]}" >&2
  local main10_dir=""
  if [ "${XDREMUX_MAIN10:-1}" != "0" ]; then
    echo "==> x265 Main10 ($rust_target)" >&2
    build_x265 "$x265_10bit_dir" "$asm_on" "$asm_target" "$@" -DCMAKE_OSX_ARCHITECTURES="$arch" "${asm_flags[@]}" \
      -DHIGH_BIT_DEPTH=ON -DEXPORT_C_API=OFF >&2
    main10_dir="$(cd "$x265_10bit_dir" && pwd)"
  fi
  echo "==> Rust staticlib ($rust_target)" >&2
  XDREMUX_X265_DIR="$(cd "$x265_dir" && pwd)" XDREMUX_X265_MAIN10_DIR="$main10_dir" \
    cargo build --target "$rust_target" --release --lib >&2
  libtool -static -o "$out" \
    "$TARGET_DIR/$rust_target/release/libxdremux_core.a" \
    "$x265_dir/libx265.a" >&2
  echo "$out"
}

# slice <slice_kind> <name-with-ARCH> <archs> <x265_dir> <x265_10bit_dir> <rust_arm64> <rust_x86_64> <cmake args...>
slice() {
  local slice_kind="$1" name="$2" archs="$3" x265_dir="$4" x265_10bit_dir="$5" rt_arm="$6" rt_x86="$7"; shift 7
  local libs=() built=()
  for a in $archs; do
    case "$a" in
      arm64) libs+=("$(arch_lib "$slice_kind" arm64 "$rt_arm" "$x265_dir" "$x265_10bit_dir" "$@")"); built+=(arm64) ;;
      x86_64) [ -n "$rt_x86" ] || continue
              libs+=("$(arch_lib "$slice_kind" x86_64 "$rt_x86" "$x265_dir" "$x265_10bit_dir" "$@")"); built+=(x86_64) ;;
      *) echo "unknown arch: $a" >&2; exit 2 ;;
    esac
  done
  # Slice directory name follows xcodebuild's own convention (arm64_x86_64).
  local archtag; archtag="$(IFS=_; echo "${built[*]}")"
  local dest="$STAGE/${name/ARCH/$archtag}"; mkdir -p "$dest"
  lipo -create "${libs[@]}" -output "$dest/libXDRemuxCore.a"
  cp -R include "$dest/Headers"
  if [ "$HEVC" != "vt" ]; then
    # The archive now contains C++ (x265): let the module pull in libc++.
    sed -i '' 's|^}$|    link "c++"\
}|' "$dest/Headers/module.modulemap"
    grep -q 'link "c++"' "$dest/Headers/module.modulemap"
  fi
  rm -f "${libs[@]}"
}

for s in $SLICES; do
  case "$s" in
    macos)
      slice macos macos-ARCH "$ARCHS" \
        vendor/x265/build_desktop vendor/x265/build_desktop_10bit \
        aarch64-apple-darwin x86_64-apple-darwin \
        -DCMAKE_OSX_DEPLOYMENT_TARGET="$MACOSX_DEPLOYMENT_TARGET" ;;
    ios)
      slice ios ios-ARCH arm64 \
        vendor/x265/build_ios vendor/x265/build_ios_10bit \
        aarch64-apple-ios "" \
        -DCMAKE_SYSTEM_NAME=iOS \
        -DCMAKE_OSX_SYSROOT="$(xcrun --sdk iphoneos --show-sdk-path)" \
        -DCMAKE_OSX_DEPLOYMENT_TARGET="$IPHONEOS_DEPLOYMENT_TARGET" ;;
    ios-sim)
      slice ios-sim ios-ARCH-simulator "$SIM_ARCHS" \
        vendor/x265/build_ios_sim vendor/x265/build_ios_sim_10bit \
        aarch64-apple-ios-sim x86_64-apple-ios \
        -DCMAKE_SYSTEM_NAME=iOS \
        -DCMAKE_OSX_SYSROOT="$(xcrun --sdk iphonesimulator --show-sdk-path)" \
        -DCMAKE_OSX_DEPLOYMENT_TARGET="$IPHONEOS_DEPLOYMENT_TARGET" ;;
    *) echo "unknown slice: $s" >&2; exit 2 ;;
  esac
done

echo "==> XCFramework"
mkdir -p "$OUT"; rm -rf "$OUT/XDRemuxCore.xcframework"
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
