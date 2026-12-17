import plistlib
from pathlib import Path
import tempfile
import unittest
import zipfile

from verify_ios_ipa import (
    EXTENSION_INFO,
    RUNNER_BINARY,
    RUNNER_INFO,
    TRANSFER_FRAMEWORK,
    PackageCheckError,
    verify_ipa,
)


def plist_bytes(**values):
    return plistlib.dumps(values, fmt=plistlib.FMT_XML)


def make_ipa(
    directory,
    name="XDRemux-iOS-ci-0123456-unsigned.ipa",
    runner_version="0.4.8",
    runner_build="42",
    extension_version="0.4.8",
    extension_build="42",
    runner_minimum="15.0",
    extension_minimum="15.0",
    transfer=True,
):
    path = Path(directory) / name
    with zipfile.ZipFile(path, "w") as package:
        package.writestr(
            RUNNER_INFO,
            plist_bytes(
                CFBundleShortVersionString=runner_version,
                CFBundleVersion=runner_build,
                MinimumOSVersion=runner_minimum,
            ),
        )
        package.writestr(RUNNER_BINARY, b"mach-o fixture")
        package.writestr(
            EXTENSION_INFO,
            plist_bytes(
                CFBundleShortVersionString=extension_version,
                CFBundleVersion=extension_build,
                MinimumOSVersion=extension_minimum,
            ),
        )
        if transfer:
            package.writestr(TRANSFER_FRAMEWORK, b"framework fixture")
    return path


class IosIpaCheckTest(unittest.TestCase):
    def test_matching_runner_and_extension_versions_pass(self):
        with tempfile.TemporaryDirectory() as tmp:
            result = verify_ipa(
                make_ipa(tmp),
                "0.4.8",
                "42",
                expected_name="XDRemux-iOS-ci-0123456-unsigned.ipa",
            )
        runner = result["components"]["Runner.app"]
        extension = result["components"]["Share Extension.appex"]
        self.assertEqual(runner["CFBundleShortVersionString"], "0.4.8")
        self.assertEqual(runner["CFBundleVersion"], "42")
        self.assertEqual(extension["CFBundleShortVersionString"], "0.4.8")
        self.assertEqual(extension["CFBundleVersion"], "42")

    def test_extension_version_or_build_mismatch_is_rejected(self):
        cases = (
            {"extension_version": "1.0"},
            {"extension_build": "1"},
            {"runner_version": "0.4.9"},
            {"runner_build": "41"},
        )
        for overrides in cases:
            with self.subTest(**overrides), tempfile.TemporaryDirectory() as tmp:
                with self.assertRaises(PackageCheckError) as caught:
                    verify_ipa(make_ipa(tmp, **overrides), "0.4.8", "42")
                self.assertIn("expected 0.4.8" if "version" in next(iter(overrides)) else "expected 42",
                              str(caught.exception))

    def test_missing_extension_plist_is_rejected(self):
        with tempfile.TemporaryDirectory() as tmp:
            ipa = make_ipa(tmp)
            # Rewriting the archive without the extension plist.
            with zipfile.ZipFile(ipa, "r") as source:
                members = {name: source.read(name) for name in source.namelist()}
            members.pop(EXTENSION_INFO)
            ipa.unlink()
            with zipfile.ZipFile(ipa, "w") as package:
                for name, data in members.items():
                    package.writestr(name, data)
            with self.assertRaisesRegex(PackageCheckError, "missing .*Share Extension.appex/Info.plist"):
                verify_ipa(ipa, "0.4.8", "42")

    def test_missing_transfer_framework_is_rejected_even_with_matching_versions(self):
        with tempfile.TemporaryDirectory() as tmp:
            with self.assertRaisesRegex(PackageCheckError, "missing local transfer framework"):
                verify_ipa(make_ipa(tmp, transfer=False), "0.4.8", "42")

    def test_deployment_target_must_remain_ios_15(self):
        for component in ("runner", "extension"):
            overrides = {f"{component}_minimum": "16.0"}
            with self.subTest(component=component), tempfile.TemporaryDirectory() as tmp:
                with self.assertRaisesRegex(PackageCheckError, "MinimumOSVersion expected 15.0, got 16.0"):
                    verify_ipa(make_ipa(tmp, **overrides), "0.4.8", "42")

    def test_asset_filename_must_match_the_platform_version(self):
        with tempfile.TemporaryDirectory() as tmp:
            with self.assertRaisesRegex(PackageCheckError, "filename mismatch"):
                verify_ipa(
                    make_ipa(tmp),
                    "0.4.8",
                    "42",
                    expected_name="XDRemux-iOS-ci-other-unsigned.ipa",
                )


if __name__ == "__main__":
    unittest.main()
