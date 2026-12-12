#!/usr/bin/env bash
# Embed and sign the native macOS Photographic Styles 3 inference helper
# (xdremux-texture-adapter) into Contents/Helpers/ before Xcode CodeSign.
set -euo pipefail

[ "${PLATFORM_NAME:-macosx}" = "macosx" ] || exit 0

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
PKG="$ROOT/xdremux/apple-texture-adapter"
PREBUILT_APPLE="$ROOT/apps/apple/Frameworks/xdremux-texture-adapter"

if [ ! -f "$PKG/Package.swift" ]; then
  echo "error: missing $PKG/Package.swift" >&2
  exit 1
fi

TARGET_ARCHS="${XDREMUX_MACOS_ARCH:-${ARCHS:-$(uname -m)}}"
case " ${TARGET_ARCHS} " in
  *" arm64 "*) ARCH="arm64" ;;
  *)
    echo "note: skipping xdremux-texture-adapter for non-arm64 target (${TARGET_ARCHS}); Standard mode will be used" >&2
    if [ -n "${TARGET_BUILD_DIR:-}" ] && [ -n "${CONTENTS_FOLDER_PATH:-}" ]; then
      rm -f "${TARGET_BUILD_DIR}/${CONTENTS_FOLDER_PATH}/Helpers/xdremux-texture-adapter"
    fi
    exit 0
    ;;
esac

CANDIDATES=(
  "$PKG/.build/${ARCH}-apple-macosx/release/xdremux-texture-adapter"
  "$PKG/.build/release/xdremux-texture-adapter"
  "$PREBUILT_APPLE"
)

find_fresh_adapter() {
  local cand
  for cand in "${CANDIDATES[@]}"; do
    [ -x "$cand" ] || continue
    if [ -z "$(find "$PKG/Package.swift" "$PKG/Sources" -type f -newer "$cand" 2>/dev/null | head -n1)" ]; then
      echo "$cand"
      return 0
    fi
  done
  return 1
}

SRC=""
if SRC="$(find_fresh_adapter)"; then
  :
elif [ "${XDREMUX_SKIP_ADAPTER_BUILD:-0}" = "1" ]; then
  for cand in "${CANDIDATES[@]}"; do
    if [ -x "$cand" ]; then
      SRC="$cand"
      break
    fi
  done
else
  # Clear Xcode build-environment vars that confuse SwiftPM across SDKs.
  env -u SDKROOT -u TOOLCHAINS -u PLATFORM_NAME -u ARCHS \
    swift build --package-path "$PKG" -c release --arch "$ARCH" >&2
  for cand in "${CANDIDATES[@]}"; do
    if [ -x "$cand" ]; then
      SRC="$cand"
      break
    fi
  done
fi

if [ -z "$SRC" ] || [ ! -x "$SRC" ]; then
  echo "error: failed to locate or build xdremux-texture-adapter" >&2
  exit 1
fi

DEST="${TARGET_BUILD_DIR}/${CONTENTS_FOLDER_PATH}/Helpers/xdremux-texture-adapter"
mkdir -p "$(dirname "$DEST")"
cp -f "$SRC" "$DEST"
chmod 755 "$DEST"

if [ "${CODE_SIGNING_ALLOWED:-YES}" != "NO" ]; then
  SIGN_ID="${EXPANDED_CODE_SIGN_IDENTITY:-${CODE_SIGN_IDENTITY:--}}"
  if [ -z "$SIGN_ID" ]; then
    SIGN_ID="-"
  fi
  SIGN_ARGS=(--force)
  if [ "$SIGN_ID" != "-" ]; then
    SIGN_ARGS+=(--options runtime --timestamp)
  fi
  if [ -n "${XDREMUX_HELPER_ENTITLEMENTS:-}" ] && [ -f "${XDREMUX_HELPER_ENTITLEMENTS}" ]; then
    SIGN_ARGS+=(--entitlements "${XDREMUX_HELPER_ENTITLEMENTS}")
  fi
  SIGN_ARGS+=(--sign "$SIGN_ID")
  /usr/bin/codesign "${SIGN_ARGS[@]}" "$DEST"
fi
