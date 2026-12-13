#!/usr/bin/env python3
"""Verify an unsigned native Harmony HAP's package metadata and bundled libs."""

from __future__ import annotations

import argparse
import hashlib
import json
import re
import struct
import sys
import zipfile
from pathlib import Path
from typing import Any


CORE_ENTRY = "libs/arm64-v8a/libxdremux_core.so"
ENTRY_LIB = "libs/arm64-v8a/libentry.so"
TRANSFER_ENTRY = "libs/arm64-v8a/libxdremux_transfer.so"
REQUIRED_CORE_SYMBOLS = (
    "xdremux_version",
    "xdremux_free_string",
    "xdremux_classify",
    "xdremux_inspect_photo_details",
    "xdremux_huawei_inspect",
    "xdremux_diagnose_portrait",
    "xdremux_remux_huawei_portrait",
    "xdremux_verify_huawei_portrait_output",
    "xdremux_attach_style_layers",
    "xdremux_motion_photo_inspect",
    "xdremux_motion_photo_split",
    "xdremux_motion_photo_extract_still",
    "xdremux_make_live_photo",
    "xdremux_live_photo_pair_valid",
    "xdremux_make_live_photo_bundle",
    "xdremux_live_photo_bundle_valid",
    "xdremux_plan_output",
    "xdremux_convert_pipeline",
    "xdremux_verify_output",
    "xdremux_verify_hdr_jpeg_output",
    "xdremux_verify_styles_output",
    "xdremux_verify_styles3_output",
    "xdremux_verify_portrait_output",
    "xdremux_discover_apple_live_movie",
    "xdremux_verify_apple_live_pair",
    "xdremux_export_google_motion_photo_with_quality",
    "xdremux_verify_google_motion_photo_output",
    "xdremux_pair_apple_live_movie",
    "xdremux_convert_with_progress",
    "xdremux_progress_begin",
    "xdremux_progress_end",
    "xdremux_progress_cancel",
    "xdremux_read_progress_for",
)
ELF_HEADER = struct.Struct("<16sHHIQQQIHHHHHH")
ELF_SECTION_HEADER = struct.Struct("<IIQQQQIIQQ")
ELF_SYM = struct.Struct("<IBBHQQ")
SHT_DYNSYM = 11
STB_GLOBAL = 1
STB_WEAK = 2
REQUIRED_ENTRIES = (
    "module.json",
    "pack.info",
    "libs/arm64-v8a/libentry.so",
    "libs/arm64-v8a/libc++_shared.so",
    CORE_ENTRY,
)
SIGNATURE_ENTRY = re.compile(
    r"(^|/)(META-INF|SIGNATURES?)(/|$)|\.(sf|rsa|dsa|ec|sig)$", re.IGNORECASE
)
SHA256 = re.compile(r"^[0-9a-f]{64}$", re.IGNORECASE)


class VerificationError(ValueError):
    """The HAP is unreadable or does not match the requested package identity."""


def _read_json(archive: zipfile.ZipFile, entry_name: str) -> dict[str, Any]:
    try:
        parsed = json.loads(archive.read(entry_name))
    except (KeyError, UnicodeDecodeError, json.JSONDecodeError) as error:
        raise VerificationError(f"invalid or missing {entry_name}: {error}") from error
    if not isinstance(parsed, dict):
        raise VerificationError(f"{entry_name} must contain a JSON object")
    return parsed


def _require_equal(label: str, actual: Any, expected: Any) -> None:
    if actual != expected:
        raise VerificationError(f"{label} mismatch: expected {expected!r}, got {actual!r}")


def parse_elf64_dynsym(elf_bytes: bytes, label: str) -> tuple[set[str], set[str]]:
    """Return `(defined, undefined)` global/weak dynamic symbol names from an ELF64 LE object."""
    if len(elf_bytes) < ELF_HEADER.size or elf_bytes[:4] != b"\x7fELF":
        raise VerificationError(f"{label} is not a valid ELF binary")
    if elf_bytes[4] != 2 or elf_bytes[5] != 1:
        raise VerificationError(f"{label} is not an ELF64 little-endian binary")
    (
        _e_ident,
        _e_type,
        _e_machine,
        _e_version,
        _e_entry,
        _e_phoff,
        e_shoff,
        _e_flags,
        _e_ehsize,
        _e_phentsize,
        _e_phnum,
        e_shentsize,
        e_shnum,
        _e_shstrndx,
    ) = ELF_HEADER.unpack_from(elf_bytes, 0)
    if e_shoff == 0 or e_shnum == 0 or e_shentsize < ELF_SECTION_HEADER.size:
        raise VerificationError(f"{label} lacks ELF section headers for dynamic symbols")
    sh_table_end = e_shoff + e_shentsize * e_shnum
    if sh_table_end > len(elf_bytes):
        raise VerificationError(f"{label} has truncated ELF section headers")

    sections = [
        ELF_SECTION_HEADER.unpack_from(elf_bytes, e_shoff + index * e_shentsize)
        for index in range(e_shnum)
    ]
    defined: set[str] = set()
    undefined: set[str] = set()
    for section in sections:
        _sh_name, sh_type, _flags, _addr, sh_offset, sh_size, sh_link, _info, _align, sh_entsize = section
        if sh_type != SHT_DYNSYM:
            continue
        if sh_link >= len(sections):
            raise VerificationError(f"{label} has invalid .dynsym string table index {sh_link}")
        str_sec = sections[sh_link]
        str_off, str_size = str_sec[4], str_sec[5]
        if sh_offset + sh_size > len(elf_bytes) or str_off + str_size > len(elf_bytes):
            raise VerificationError(f"{label} has truncated dynamic symbol or string table")
        dynstr = elf_bytes[str_off : str_off + str_size]
        entry_size = sh_entsize if sh_entsize >= ELF_SYM.size else ELF_SYM.size
        for pos in range(sh_offset, sh_offset + sh_size - entry_size + 1, entry_size):
            st_name, st_info, _st_other, st_shndx, _st_value, _st_size = ELF_SYM.unpack_from(elf_bytes, pos)
            binding = st_info >> 4
            if st_name == 0 or binding not in (STB_GLOBAL, STB_WEAK) or st_name >= len(dynstr):
                continue
            end = dynstr.find(b"\x00", st_name)
            if end == -1:
                end = len(dynstr)
            name = dynstr[st_name:end].decode("utf-8", errors="replace")
            if not name:
                continue
            if st_shndx == 0:
                undefined.add(name)
            else:
                defined.add(name)
    return defined, undefined


def verify_hap(
    hap_path: Path,
    *,
    bundle_name: str,
    flutter_bundle_name: str,
    version_name: str,
    version_code: int,
    compatible_api: int,
    expected_core_sha256: str | None = None,
) -> dict[str, Any]:
    """Check identity/API, unsigned package form, and required arm64 libraries."""
    if bundle_name == flutter_bundle_name:
        raise VerificationError("native bundle name must remain distinct from the Flutter app")
    if expected_core_sha256 is not None and not SHA256.fullmatch(expected_core_sha256):
        raise VerificationError("expected core SHA-256 must be exactly 64 hexadecimal characters")
    if not hap_path.is_file():
        raise VerificationError(f"HAP file not found: {hap_path}")

    try:
        with zipfile.ZipFile(hap_path, "r") as archive:
            bad_entry = archive.testzip()
            if bad_entry is not None:
                raise VerificationError(f"corrupt ZIP CRC entry: {bad_entry}")

            entries = {entry.filename for entry in archive.infolist()}
            missing = [name for name in REQUIRED_ENTRIES if name not in entries]
            if missing:
                raise VerificationError("missing required HAP entries: " + ", ".join(missing))

            signatures = sorted(name for name in entries if SIGNATURE_ENTRY.search(name))
            if signatures:
                raise VerificationError("HAP contains signature entries: " + ", ".join(signatures))

            module = _read_json(archive, "module.json")
            package = _read_json(archive, "pack.info")
            app = module.get("app")
            summary = package.get("summary")
            if not isinstance(summary, dict):
                raise VerificationError("pack.info lacks a package summary")
            summary_app = summary.get("app")
            modules = summary.get("modules")
            if not isinstance(app, dict) or not isinstance(summary_app, dict) or not isinstance(modules, list):
                raise VerificationError("HAP metadata lacks app identity or module API summary")
            summary_version = summary_app.get("version")
            if not isinstance(summary_version, dict):
                raise VerificationError("pack.info lacks app version metadata")

            _require_equal("bundle name (module.json)", app.get("bundleName"), bundle_name)
            _require_equal("bundle name (pack.info)", summary_app.get("bundleName"), bundle_name)
            _require_equal("version name (module.json)", app.get("versionName"), version_name)
            _require_equal("version name (pack.info)", summary_version.get("name"), version_name)
            _require_equal("version code (module.json)", app.get("versionCode"), version_code)
            _require_equal("version code (pack.info)", summary_version.get("code"), version_code)

            compatible_apis = [
                item.get("apiVersion", {}).get("compatible")
                for item in modules
                if isinstance(item, dict) and isinstance(item.get("apiVersion"), dict)
            ]
            if not compatible_apis:
                raise VerificationError("pack.info contains no compatible API version")
            if any(value != compatible_api for value in compatible_apis):
                raise VerificationError(
                    f"compatible API mismatch: expected {compatible_api}, got {compatible_apis!r}"
                )

            core_bytes = archive.read(CORE_ENTRY)
            core_hash = hashlib.sha256(core_bytes).hexdigest().upper()
            if expected_core_sha256 is not None:
                _require_equal("packaged core SHA-256", core_hash, expected_core_sha256.upper())

            core_defined, _core_undefined = parse_elf64_dynsym(core_bytes, CORE_ENTRY)
            missing_symbols = [sym for sym in REQUIRED_CORE_SYMBOLS if sym not in core_defined]
            if missing_symbols:
                raise VerificationError(
                    "packaged core library is missing required Rust symbols: " + ", ".join(missing_symbols)
                )

            provided_xdremux = set(core_defined)
            if TRANSFER_ENTRY in entries:
                transfer_defined, _ = parse_elf64_dynsym(archive.read(TRANSFER_ENTRY), TRANSFER_ENTRY)
                provided_xdremux |= transfer_defined

            entry_bytes = archive.read(ENTRY_LIB)
            _entry_defined, entry_undefined = parse_elf64_dynsym(entry_bytes, ENTRY_LIB)
            # N-API registers JavaScript names in a descriptor table, not ELF dynsym.
            if b"prepareMovingPhotoVideo\0" not in entry_bytes:
                raise VerificationError("libentry.so is missing prepareMovingPhotoVideo")
            unresolved_xdremux = sorted(
                sym for sym in entry_undefined if sym.startswith("xdremux_") and sym not in provided_xdremux
            )
            if unresolved_xdremux:
                raise VerificationError(
                    "libentry.so references unresolved xdremux symbols: " + ", ".join(unresolved_xdremux)
                )

            package_bytes = hap_path.read_bytes()
    except (OSError, zipfile.BadZipFile, RuntimeError) as error:
        if isinstance(error, VerificationError):
            raise
        raise VerificationError(f"cannot read HAP archive: {error}") from error

    return {
        "hapPath": str(hap_path.resolve()),
        "hapBytes": len(package_bytes),
        "hapSha256": hashlib.sha256(package_bytes).hexdigest().upper(),
        "bundleName": bundle_name,
        "versionName": version_name,
        "versionCode": version_code,
        "compatibleApi": compatible_api,
        "unsigned": True,
        "crcVerified": True,
        "signatureEntries": [],
        "packagedCorePath": CORE_ENTRY,
        "packagedCoreBytes": len(core_bytes),
        "packagedCoreSha256": core_hash,
        "verifiedCoreSymbols": len(REQUIRED_CORE_SYMBOLS),
    }


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("hap", type=Path)
    parser.add_argument("--bundle-name", default="io.github.beetman.xdremux.arkui")
    parser.add_argument("--flutter-bundle-name", default="io.github.beetman.xdremux")
    parser.add_argument("--version-name", required=True)
    parser.add_argument("--version-code", required=True, type=int)
    parser.add_argument("--compatible-api", default=26, type=int)
    parser.add_argument("--expected-core-sha256")
    parser.add_argument("--report", type=Path, help="write the verification JSON to this path")
    arguments = parser.parse_args(argv)

    try:
        report = verify_hap(
            arguments.hap,
            bundle_name=arguments.bundle_name,
            flutter_bundle_name=arguments.flutter_bundle_name,
            version_name=arguments.version_name,
            version_code=arguments.version_code,
            compatible_api=arguments.compatible_api,
            expected_core_sha256=arguments.expected_core_sha256,
        )
    except VerificationError as error:
        print(f"HAP verification failed: {error}", file=sys.stderr)
        return 1

    serialized = json.dumps(report, indent=2, ensure_ascii=False)
    print(serialized)
    if arguments.report is not None:
        arguments.report.write_text(serialized + "\n", encoding="utf-8")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
