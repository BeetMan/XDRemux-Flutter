#!/usr/bin/env bash
# Mount the final macOS DMG, read the app's bundle version, then unmount it.
#
# Usage: tools/release/verify_macos_dmg.sh <dmg> <expected-version> <expected-build-number> [expected-name]
set -euo pipefail

if [[ $# -lt 3 || $# -gt 4 ]]; then
  echo "usage: $0 <dmg> <expected-version> <expected-build-number> [expected-name]" >&2
  exit 2
fi

dmg="$1"
expected_version="$2"
expected_build="$3"
expected_name="${4:-}"
[[ -f "$dmg" ]] || { echo "error: DMG not found: $dmg" >&2; exit 1; }
if [[ -n "$expected_name" && "$(basename "$dmg")" != "$expected_name" ]]; then
  echo "error: macOS DMG filename mismatch: expected $expected_name, got $(basename "$dmg")" >&2
  exit 1
fi

mountpoint="$(mktemp -d "${TMPDIR:-/tmp}/xdremux-dmg-check.XXXXXX")"
attached=0
# Invoked by the EXIT trap below.
# shellcheck disable=SC2329
cleanup() {
  local status=$?
  if [[ "$attached" -eq 1 ]]; then
    local detached=0
    for _ in 1 2 3; do
      if hdiutil detach "$mountpoint" -quiet; then
        detached=1
        attached=0
        break
      fi
      sleep 1
    done
    if [[ "$detached" -ne 1 ]]; then
      echo "error: could not detach the verified DMG from $mountpoint" >&2
      status=1
    fi
  fi
  rmdir "$mountpoint" 2>/dev/null || true
  exit "$status"
}
trap cleanup EXIT

hdiutil attach "$dmg" -nobrowse -readonly -noautoopen -mountpoint "$mountpoint" >/dev/null
attached=1

plist="$mountpoint/XDRemux Flutter.app/Contents/Info.plist"
if [[ ! -f "$plist" ]]; then
  echo "error: DMG does not contain XDRemux Flutter.app/Contents/Info.plist" >&2
  exit 1
fi

read_plist() {
  plutil -extract "$1" raw -o - "$plist"
}

actual_version="$(read_plist CFBundleShortVersionString)"
actual_build="$(read_plist CFBundleVersion)"

status=0
if [[ "$actual_version" != "$expected_version" ]]; then
  echo "error: macOS CFBundleShortVersionString expected $expected_version, got $actual_version" >&2
  status=1
fi
if [[ "$actual_build" != "$expected_build" ]]; then
  echo "error: macOS CFBundleVersion expected $expected_build, got $actual_build" >&2
  status=1
fi
if [[ "$status" -eq 0 ]]; then
  echo "Verified macOS DMG: CFBundleShortVersionString=$actual_version CFBundleVersion=$actual_build"
fi
exit "$status"
