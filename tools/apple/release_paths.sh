#!/usr/bin/env bash
# Sourced by package_release.sh and tested by tools/apple/test_package_release.py.

# release_out_dir <app_dir> <version> <macos_arch>
# Prints the default output dir of one packaging run. arm64 keeps the
# historical <version> dir; every other arch gets its own <version>-<arch> dir,
# so packaging two architectures of one version does not delete the first
# run's DMG, checksums and build record.
release_out_dir() {
  local app_dir="$1" version="$2" arch="$3"
  if [ "$arch" = arm64 ]; then
    printf '%s/build/release/%s\n' "$app_dir" "$version"
  else
    printf '%s/build/release/%s-%s\n' "$app_dir" "$version" "$arch"
  fi
}
