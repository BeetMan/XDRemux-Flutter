#!/bin/bash
# Build the decoder libraries for one local Apple SDK and architecture.
set -euo pipefail
root="${1:?usage: build-libheif-apple.sh ABSOLUTE_BUILD_ROOT [macosx|iphoneos|iphonesimulator] [arch]}"
sdk=${2:-macosx}
arch=${3:-$(uname -m)}
case "$sdk" in
    macosx) system=Darwin; min=13.0 ;;
    iphoneos|iphonesimulator) system=iOS; min=15.0 ;;
    *) exit 2 ;;
esac
prefix="$root/$sdk-$arch"
mkdir -p "$root"
build() {
    local name=$1 tag=$2 source="$root/$1" out="$root/build-$sdk-$arch-$1"
    shift 2
    if [[ ! -d "$source" ]]; then
        git clone --depth 1 --branch "$tag" "https://github.com/strukturag/$name.git" "$source"
    fi
    cmake -G Ninja -S "$source" -B "$out" -DCMAKE_BUILD_TYPE=Release \
        -DCMAKE_SYSTEM_NAME="$system" -DCMAKE_OSX_SYSROOT="$(xcrun --sdk "$sdk" --show-sdk-path)" \
        -DCMAKE_OSX_ARCHITECTURES="$arch" -DCMAKE_OSX_DEPLOYMENT_TARGET="$min" \
        -DCMAKE_INSTALL_PREFIX="$prefix" -DCMAKE_PREFIX_PATH="$prefix" \
        -DBUILD_SHARED_LIBS=OFF -DBUILD_TESTING=OFF "$@"
    cmake --build "$out" --parallel 5
    cmake --install "$out"
    mkdir -p "$prefix/licenses/$name"
    cp "$source"/COPYING* "$prefix/licenses/$name/"
}
build libde265 v1.1.3 -DENABLE_SDL=OFF -DENABLE_DECODER=OFF -DENABLE_ENCODER=OFF
build libheif v1.23.4 -DLIBDE265_INCLUDE_DIR="$prefix/include" -DLIBDE265_LIBRARY="$prefix/lib/libde265.a" \
    -DENABLE_PLUGIN_LOADING=OFF -DWITH_LIBDE265=ON -DWITH_LIBDE265_PLUGIN=OFF \
    -DWITH_X265=OFF -DWITH_X264=OFF -DWITH_OpenH264_DECODER=OFF -DWITH_AOM_DECODER=OFF \
    -DWITH_AOM_ENCODER=OFF -DWITH_LIBSHARPYUV=OFF -DWITH_EXAMPLES=OFF -DWITH_GDK_PIXBUF=OFF \
    -DBUILD_DOCUMENTATION=OFF -DWITH_UNCOMPRESSED_CODEC=OFF
echo "XDREMUX_LIBHEIF_PREFIX=$prefix"
