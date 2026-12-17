import hashlib
import io
import json
import os
from pathlib import Path
import tarfile
import tempfile
import unittest

from verify_linux_release import (
    PackageCheckError,
    verify_linux_release,
)


VERSION = "0.4.8"
BUILD = "42"


def refresh_checksums(directory, base):
    names = [f"{base}.AppImage", f"{base}.tar.gz"]
    lines = []
    for name in names:
        digest = hashlib.sha256((Path(directory) / name).read_bytes()).hexdigest()
        lines.append(f"{digest}  {name}")
    (Path(directory) / f"{base}.sha256").write_text("\n".join(lines) + "\n")


def write_release(directory, asset_version="0.4.8"):
    base = f"XDRemux-Linux-{asset_version}-x64"
    version_json = json.dumps(
        {
            "app_name": "xdremux",
            "package_name": "xdremux",
            "version": VERSION,
            "build_number": BUILD,
        }
    ).encode()
    tar_path = Path(directory) / f"{base}.tar.gz"
    with tarfile.open(tar_path, "w:gz") as archive:
        member = f"{base}/bundle/data/flutter_assets/version.json"
        info = tarfile.TarInfo(member)
        info.size = len(version_json)
        info.mtime = 0
        archive.addfile(info, io.BytesIO(version_json))
    # A stand-in AppImage with the same --appimage-extract contract as the real
    # runtime; it writes the extracted version.json below the current directory.
    appimage = Path(directory) / f"{base}.AppImage"
    payload = json.dumps(
        {
            "app_name": "xdremux",
            "package_name": "xdremux",
            "version": VERSION,
            "build_number": BUILD,
        }
    )
    appimage.write_text(
        "#!/bin/sh\n"
        "set -eu\n"
        'test "$1" = "--appimage-extract"\n'
        "mkdir -p squashfs-root/usr/bin/data/flutter_assets\n"
        "cat > squashfs-root/usr/bin/data/flutter_assets/version.json <<'JSON'\n"
        + payload
        + "\nJSON\n"
    )
    appimage.chmod(0o755)
    refresh_checksums(directory, base)
    return base


class LinuxReleaseCheckTest(unittest.TestCase):
    def test_normal_appimage_tarball_and_checksums_pass(self):
        with tempfile.TemporaryDirectory() as tmp:
            base = write_release(tmp)
            result = verify_linux_release(tmp, "0.4.8", VERSION, BUILD)
        self.assertEqual(result["checksums"], "pass")
        self.assertEqual(result["tar_gz"], {"version": VERSION, "build_number": BUILD})
        self.assertEqual(result["appimage"], {"version": VERSION, "build_number": BUILD})
        self.assertEqual(
            result["files"],
            [
                f"{base}.AppImage",
                f"{base}.tar.gz",
                f"{base}.sha256",
            ],
        )

    def test_prerelease_asset_version_is_part_of_every_filename(self):
        with tempfile.TemporaryDirectory() as tmp:
            base = write_release(tmp, "0.4.8-rc.1")
            result = verify_linux_release(tmp, "0.4.8-rc.1", VERSION, BUILD)
        self.assertTrue(all(name.startswith(base) for name in result["files"]))

    def test_mismatched_app_version_in_tarball_is_rejected(self):
        with tempfile.TemporaryDirectory() as tmp:
            base = write_release(tmp)
            tar_path = Path(tmp) / f"{base}.tar.gz"
            wrong = json.dumps({"version": "0.4.7", "build_number": BUILD}).encode()
            with tarfile.open(tar_path, "w:gz") as archive:
                info = tarfile.TarInfo(
                    f"{base}/bundle/data/flutter_assets/version.json"
                )
                info.size = len(wrong)
                archive.addfile(info, io.BytesIO(wrong))
            refresh_checksums(tmp, base)
            with self.assertRaisesRegex(
                PackageCheckError, "version expected 0.4.8, got '0.4.7'"
            ):
                verify_linux_release(
                    tmp,
                    "0.4.8",
                    VERSION,
                    BUILD,
                    appimage_version_reader=lambda _: {"version": VERSION, "build_number": BUILD},
                )

    def test_mismatched_build_number_in_appimage_is_rejected(self):
        with tempfile.TemporaryDirectory() as tmp:
            write_release(tmp)
            with self.assertRaisesRegex(
                PackageCheckError, "build_number expected 42, got '41'"
            ):
                verify_linux_release(
                    tmp,
                    "0.4.8",
                    VERSION,
                    BUILD,
                    appimage_version_reader=lambda _: {"version": VERSION, "build_number": "41"},
                )

    def test_checksum_mismatch_is_rejected(self):
        with tempfile.TemporaryDirectory() as tmp:
            base = write_release(tmp)
            checksum = Path(tmp) / f"{base}.sha256"
            checksum.write_text(
                checksum.read_text().replace(
                    hashlib.sha256((Path(tmp) / f"{base}.AppImage").read_bytes()).hexdigest(),
                    "0" * 64,
                )
            )
            with self.assertRaisesRegex(PackageCheckError, f"checksum mismatch for {base}.AppImage"):
                verify_linux_release(tmp, "0.4.8", VERSION, BUILD)

    def test_checksum_manifest_must_list_both_payloads(self):
        with tempfile.TemporaryDirectory() as tmp:
            base = write_release(tmp)
            checksum = Path(tmp) / f"{base}.sha256"
            checksum.write_text(checksum.read_text().splitlines()[0] + "\n")
            with self.assertRaisesRegex(PackageCheckError, "checksum manifest is missing entries"):
                verify_linux_release(tmp, "0.4.8", VERSION, BUILD)

    def test_wrong_asset_name_is_rejected(self):
        with tempfile.TemporaryDirectory() as tmp:
            write_release(tmp)
            with self.assertRaisesRegex(PackageCheckError, "asset list mismatch"):
                verify_linux_release(tmp, "ci-abc", VERSION, BUILD)


if __name__ == "__main__":
    unittest.main()
