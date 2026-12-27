#!/bin/bash
# Inspect the native contents of a VideoToolbox-only Mach-O static library.
# Rust embeds compressed LLVM bitcode whose bytes are not string literals.
set -euo pipefail
lib=$1

check_encoder() {
  LC_ALL=C awk -v file="$lib" '
    tolower($0) ~ /x265/ {
      if (++matches <= 5) print file ": unexpected x265 reference: " $0
    }
    END { exit (matches != 0) }
  '
}

# Rust crate disambiguators can contain "x265" even in unrelated symbols.
nm --no-llvm-bc --demangle -j "$lib" | check_encoder
otool -X -v -s __TEXT __cstring "$lib" | check_encoder
