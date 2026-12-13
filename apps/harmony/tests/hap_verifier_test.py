from __future__ import annotations

import json
import sys
import tempfile
import unittest
import zipfile
from pathlib import Path

TOOLS = Path(__file__).resolve().parents[1] / "tools"
sys.path.insert(0, str(TOOLS))
from verify_harmony_hap import (  # noqa: E402
    ELF_HEADER,
    ELF_SECTION_HEADER,
    ELF_SYM,
    REQUIRED_CORE_SYMBOLS,
    SHT_DYNSYM,
    STB_GLOBAL,
    VerificationError,
    parse_elf64_dynsym,
    verify_hap,
)


def make_elf64_so(defined_symbols: tuple[str, ...] = (), undefined_symbols: tuple[str, ...] = ()) -> bytes:
    dynstr = bytearray(b"\x00")
    syms = [ELF_SYM.pack(0, 0, 0, 0, 0, 0)]
    for name in defined_symbols:
        offset = len(dynstr)
        dynstr.extend(name.encode("utf-8") + b"\x00")
        syms.append(ELF_SYM.pack(offset, (STB_GLOBAL << 4) | 2, 0, 1, 0x1000, 16))
    for name in undefined_symbols:
        offset = len(dynstr)
        dynstr.extend(name.encode("utf-8") + b"\x00")
        syms.append(ELF_SYM.pack(offset, (STB_GLOBAL << 4) | 2, 0, 0, 0, 0))

    dynsym_bytes = b"".join(syms)
    dynstr_bytes = bytes(dynstr)
    header_size = ELF_HEADER.size
    dynsym_off = header_size
    dynstr_off = dynsym_off + len(dynsym_bytes)
    shoff = dynstr_off + len(dynstr_bytes)

    header = ELF_HEADER.pack(
        b"\x7fELF\x02\x01\x01" + b"\x00" * 9,
        3,
        183,
        1,
        0,
        0,
        shoff,
        0,
        header_size,
        0,
        0,
        ELF_SECTION_HEADER.size,
        3,
        0,
    )
    sections = b"".join(
        [
            ELF_SECTION_HEADER.pack(0, 0, 0, 0, 0, 0, 0, 0, 0, 0),
            ELF_SECTION_HEADER.pack(0, SHT_DYNSYM, 0, 0, dynsym_off, len(dynsym_bytes), 2, 0, 8, ELF_SYM.size),
            ELF_SECTION_HEADER.pack(0, 3, 0, 0, dynstr_off, len(dynstr_bytes), 0, 0, 1, 0),
        ]
    )
    return header + dynsym_bytes + dynstr_bytes + sections


def make_hap(
    path: Path,
    *,
    version_code: int = 50500,
    signed: bool = False,
    core_symbols: tuple[str, ...] = REQUIRED_CORE_SYMBOLS,
    moving_video: bool = True,
    entry_undefined: tuple[str, ...] = ("xdremux_plan_output", "xdremux_convert_pipeline", "xdremux_progress_cancel"),
) -> bytes:
    module = {
        "app": {
            "bundleName": "io.github.beetman.xdremux.arkui",
            "versionName": "0.5.5",
            "versionCode": version_code,
        }
    }
    package = {
        "summary": {
            "app": {
                "bundleName": "io.github.beetman.xdremux.arkui",
                "version": {"name": "0.5.5", "code": version_code},
            },
            "modules": [{"apiVersion": {"compatible": 26}}],
        }
    }
    core_bytes = make_elf64_so(defined_symbols=core_symbols)
    entry_bytes = make_elf64_so(undefined_symbols=entry_undefined)
    if moving_video:
        entry_bytes += b"prepareMovingPhotoVideo\0"
    with zipfile.ZipFile(path, "w") as archive:
        archive.writestr("module.json", json.dumps(module))
        archive.writestr("pack.info", json.dumps(package))
        archive.writestr("libs/arm64-v8a/libentry.so", entry_bytes)
        archive.writestr("libs/arm64-v8a/libc++_shared.so", b"cxx")
        archive.writestr("libs/arm64-v8a/libxdremux_core.so", core_bytes)
        if signed:
            archive.writestr("META-INF/HAP.RSA", b"signature")
    return core_bytes


class HapVerifierTest(unittest.TestCase):
    def test_accepts_expected_unsigned_package_and_reports_core_hash(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            hap = Path(temporary) / "test.hap"
            core_bytes = make_hap(hap)
            report = verify_hap(
                hap,
                bundle_name="io.github.beetman.xdremux.arkui",
                flutter_bundle_name="io.github.beetman.xdremux",
                version_name="0.5.5",
                version_code=50500,
                compatible_api=26,
            )
        self.assertTrue(report["unsigned"])
        self.assertTrue(report["crcVerified"])
        self.assertEqual(report["packagedCoreBytes"], len(core_bytes))
        self.assertEqual(len(report["packagedCoreSha256"]), 64)
        self.assertEqual(report["verifiedCoreSymbols"], len(REQUIRED_CORE_SYMBOLS))

    def test_rejects_bundle_or_version_mismatch(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            hap = Path(temporary) / "test.hap"
            make_hap(hap)
            for options in (
                {"bundle_name": "io.github.beetman.xdremux"},
                {"version_code": 50501},
            ):
                with self.subTest(options=options), self.assertRaises(VerificationError):
                    verify_hap(
                        hap,
                        bundle_name=options.get("bundle_name", "io.github.beetman.xdremux.arkui"),
                        flutter_bundle_name="io.github.beetman.xdremux",
                        version_name="0.5.5",
                        version_code=options.get("version_code", 50500),
                        compatible_api=26,
                    )

    def test_rejects_signature_entry(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            hap = Path(temporary) / "test.hap"
            make_hap(hap, signed=True)
            with self.assertRaisesRegex(VerificationError, "signature entries"):
                verify_hap(
                    hap,
                    bundle_name="io.github.beetman.xdremux.arkui",
                    flutter_bundle_name="io.github.beetman.xdremux",
                    version_name="0.5.5",
                    version_code=50500,
                    compatible_api=26,
                )

    def test_rejects_packaged_core_hash_mismatch(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            hap = Path(temporary) / "test.hap"
            make_hap(hap)
            with self.assertRaisesRegex(VerificationError, "core SHA-256 mismatch"):
                verify_hap(
                    hap,
                    bundle_name="io.github.beetman.xdremux.arkui",
                    flutter_bundle_name="io.github.beetman.xdremux",
                    version_name="0.5.5",
                    version_code=50500,
                    compatible_api=26,
                    expected_core_sha256="0" * 64,
                )

    def test_rejects_flutter_bundle_identity(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            hap = Path(temporary) / "test.hap"
            make_hap(hap)
            with self.assertRaisesRegex(VerificationError, "distinct from the Flutter app"):
                verify_hap(
                    hap,
                    bundle_name="io.github.beetman.xdremux",
                    flutter_bundle_name="io.github.beetman.xdremux",
                    version_name="0.5.5",
                    version_code=50500,
                    compatible_api=26,
                )

    def test_rejects_missing_required_core_symbol(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            hap = Path(temporary) / "test.hap"
            partial = tuple(s for s in REQUIRED_CORE_SYMBOLS if s != "xdremux_plan_output")
            make_hap(hap, core_symbols=partial)
            with self.assertRaisesRegex(VerificationError, "xdremux_plan_output"):
                verify_hap(
                    hap,
                    bundle_name="io.github.beetman.xdremux.arkui",
                    flutter_bundle_name="io.github.beetman.xdremux",
                    version_name="0.5.5",
                    version_code=50500,
                    compatible_api=26,
                )

    def test_rejects_missing_moving_video_method(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            hap = Path(temporary) / "test.hap"
            make_hap(hap, moving_video=False)
            with self.assertRaisesRegex(VerificationError, "prepareMovingPhotoVideo"):
                verify_hap(
                    hap,
                    bundle_name="io.github.beetman.xdremux.arkui",
                    flutter_bundle_name="io.github.beetman.xdremux",
                    version_name="0.5.5",
                    version_code=50500,
                    compatible_api=26,
                )

    def test_rejects_unresolved_entry_symbol(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            hap = Path(temporary) / "test.hap"
            make_hap(hap, entry_undefined=("xdremux_plan_output", "xdremux_missing_symbol"))
            with self.assertRaisesRegex(VerificationError, "xdremux_missing_symbol"):
                verify_hap(
                    hap,
                    bundle_name="io.github.beetman.xdremux.arkui",
                    flutter_bundle_name="io.github.beetman.xdremux",
                    version_name="0.5.5",
                    version_code=50500,
                    compatible_api=26,
                )

    def test_rejects_corrupt_zip_crc(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            hap = Path(temporary) / "test.hap"
            make_hap(hap)
            raw = bytearray(hap.read_bytes())
            # Corrupt one compressed/stored payload byte without fixing ZIP central dir CRC.
            idx = raw.index(b"io.github.beetman.xdremux.arkui")
            raw[idx] = ord("X")
            hap.write_bytes(bytes(raw))
            with self.assertRaisesRegex(VerificationError, "CRC"):
                verify_hap(
                    hap,
                    bundle_name="io.github.beetman.xdremux.arkui",
                    flutter_bundle_name="io.github.beetman.xdremux",
                    version_name="0.5.5",
                    version_code=50500,
                    compatible_api=26,
                )

    def test_real_staged_core_exports_all_required_symbols(self) -> None:
        staged = Path(__file__).resolve().parents[1] / "entry/libs/arm64-v8a/libxdremux_core.so"
        if not staged.is_file():
            self.skipTest("staged libxdremux_core.so not present")
        defined, _ = parse_elf64_dynsym(staged.read_bytes(), str(staged))
        missing = [sym for sym in REQUIRED_CORE_SYMBOLS if sym not in defined]
        self.assertEqual(missing, [])


if __name__ == "__main__":
    unittest.main()
