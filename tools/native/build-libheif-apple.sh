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
sysroot="$(xcrun --sdk "$sdk" --show-sdk-path)"
prefix="$root/$sdk-$arch"
mkdir -p "$root"
build() {
    local name=$1 tag=$2 commit=$3 archive=$4 header=$5
    local source="$root/$name" out="$root/build-$sdk-$arch-$name" stamp="$prefix/.stamp-$name"
    shift 5
    local expected="${commit}|${sysroot}|${arch}|${min}|$*"
    if [[ -f "$prefix/lib/$archive" && -f "$prefix/include/$header" && -d "$prefix/licenses/$name" \
        && -f "$stamp" && "$(cat "$stamp")" == "$expected" ]]; then
        return 0
    fi
    if [[ -d "$source" ]]; then
        local existing
        existing="$(git -C "$source" rev-parse HEAD 2>/dev/null || true)"
        if [[ "$existing" != "$commit" ]]; then
            rm -rf "$source"
        fi
    fi
    if [[ ! -d "$source" ]]; then
        git clone --depth 1 --branch "$tag" "https://github.com/strukturag/$name.git" "$source"
    fi
    local actual
    actual="$(git -C "$source" rev-parse HEAD)"
    if [[ "$actual" != "$commit" ]]; then
        echo "$name commit mismatch: got $actual, expected $commit ($tag)" >&2
        exit 1
    fi
    rm -rf "$out"
    cmake -G Ninja -S "$source" -B "$out" -DCMAKE_BUILD_TYPE=Release \
        -DCMAKE_SYSTEM_NAME="$system" -DCMAKE_OSX_SYSROOT="$sysroot" \
        -DCMAKE_OSX_ARCHITECTURES="$arch" -DCMAKE_OSX_DEPLOYMENT_TARGET="$min" \
        -DCMAKE_INSTALL_PREFIX="$prefix" -DCMAKE_PREFIX_PATH="$prefix" \
        -DBUILD_SHARED_LIBS=OFF -DBUILD_TESTING=OFF "$@"
    cmake --build "$out" --parallel 5
    cmake --install "$out"
    mkdir -p "$prefix/licenses/$name"
    cp "$source"/COPYING* "$prefix/licenses/$name/"
    printf '%s\n' "$expected" > "$stamp"
}
build libde265 v1.1.3 ba62bf4cfb3242f3bf0a45617ff09e35236e4d82 libde265.a libde265/de265.h \
    -DENABLE_SDL=OFF -DENABLE_DECODER=OFF -DENABLE_ENCODER=OFF
build libheif v1.23.4 4e14f5942c1732ace9611b9522cc991501445463 libheif.a libheif/heif.h \
    -DLIBDE265_INCLUDE_DIR="$prefix/include" -DLIBDE265_LIBRARY="$prefix/lib/libde265.a" \
    -DENABLE_PLUGIN_LOADING=OFF -DWITH_LIBDE265=ON -DWITH_LIBDE265_PLUGIN=OFF \
    -DWITH_X265=OFF -DWITH_X264=OFF -DWITH_OpenH264_DECODER=OFF -DWITH_AOM_DECODER=OFF \
    -DWITH_AOM_ENCODER=OFF -DWITH_LIBSHARPYUV=OFF -DWITH_EXAMPLES=OFF -DWITH_GDK_PIXBUF=OFF \
    -DBUILD_DOCUMENTATION=OFF -DWITH_UNCOMPRESSED_CODEC=OFF
echo "XDREMUX_LIBHEIF_PREFIX=$prefix"
