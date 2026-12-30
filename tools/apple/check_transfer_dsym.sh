#!/bin/bash
# Validate the staged framework or the copy Xcode embedded in an archive.
set -euo pipefail
fw=XDRemuxTransferCore
binary="$1/$fw"
symbols="$2/Contents/Resources/DWARF/$fw"
for file in "$binary" "$symbols"; do
  test -s "$file" || { echo "missing $file; rebuild $fw" >&2; exit 1; }
done

uuids() {
  xcrun dwarfdump --uuid "$1" | awk '/^UUID:/ {print $2, $3}' | sort
}

expected="$(uuids "$binary")"
actual="$(uuids "$symbols")"
if [ -z "$expected" ] || [ "$expected" != "$actual" ]; then
  echo "$fw dSYM UUID mismatch: expected $expected, got $actual" >&2
  exit 1
fi

# dsymutil can emit a matching UUID with no DWARF when the link used -S.
archs="$(xcrun lipo -archs "$binary")"
for arch in $archs; do
  if ! xcrun dwarfdump --arch="$arch" --name=xdremux_transfer_create "$symbols" |
      grep -F 'DW_AT_decl_line' >/dev/null; then
    echo "$fw dSYM lacks source lines for $arch: $symbols" >&2
    exit 1
  fi
done
