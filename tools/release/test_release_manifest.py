import contextlib
import io
from pathlib import Path
import tempfile
import unittest

from check_release_manifest import (
    ManifestError,
    check_release_manifest,
    expected_assets,
    main,
)
from resolve_version import resolve_release


SHA = "0123456789abcdef0123456789abcdef01234567"
RUN_ID = "123456"


def resolved_for(event_name, ref, version="1.5.0+43"):
    with tempfile.TemporaryDirectory() as tmp:
        pubspec = Path(tmp) / "pubspec.yaml"
        pubspec.write_text(f"name: xdremux\nversion: {version}\n", encoding="utf-8")
        return resolve_release(pubspec, event_name, ref, RUN_ID, SHA)


def populate(directory, names):
    for name in names:
        target = Path(directory) / name
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_bytes(b"fixture")


class ReleaseManifestTest(unittest.TestCase):
    def test_manual_build_expects_exactly_the_seven_ci_named_assets(self):
        resolved = resolved_for("workflow_dispatch", "refs/heads/main")
        names = expected_assets(resolved, run_id=RUN_ID, sha=SHA)
        self.assertEqual(
            names,
            [
                f"windows-installer/XDRemux-Windows-ci-{RUN_ID}-Setup.exe",
                "android-apk/XDRemux-Android-ci-0123456.apk",
                "macos-dmg/XDRemux-macOS-ci-0123456.dmg",
                "ios-ipa/XDRemux-iOS-ci-0123456-unsigned.ipa",
                "linux-x64-release/XDRemux-Linux-1.5.0-x64.AppImage",
                "linux-x64-release/XDRemux-Linux-1.5.0-x64.tar.gz",
                "linux-x64-release/XDRemux-Linux-1.5.0-x64.sha256",
            ],
        )
        with tempfile.TemporaryDirectory() as tmp:
            populate(tmp, names)
            result = check_release_manifest(tmp, resolved, run_id=RUN_ID, sha=SHA)
        self.assertEqual(result["checked"], 7)
        self.assertEqual(result["files"], names)

    def test_missing_ipa_is_reported_by_name(self):
        resolved = resolved_for("workflow_dispatch", "refs/heads/main")
        names = expected_assets(resolved, run_id=RUN_ID, sha=SHA)
        missing = "ios-ipa/XDRemux-iOS-ci-0123456-unsigned.ipa"
        with tempfile.TemporaryDirectory() as tmp:
            populate(tmp, [name for name in names if name != missing])
            with self.assertRaises(ManifestError) as caught:
                check_release_manifest(tmp, resolved, run_id=RUN_ID, sha=SHA)
        message = str(caught.exception)
        self.assertIn(f"missing: {missing}", message)
        self.assertIn("expected 7 assets, found 6 files", message)

    def test_wrong_version_filename_is_reported_as_missing_and_unexpected(self):
        resolved = resolved_for("workflow_dispatch", "refs/heads/main")
        names = expected_assets(resolved, run_id=RUN_ID, sha=SHA)
        expected_macos = "macos-dmg/XDRemux-macOS-ci-0123456.dmg"
        wrong_macos = "macos-dmg/XDRemux-macOS-1.5.0.dmg"
        with tempfile.TemporaryDirectory() as tmp:
            populate(tmp, [wrong_macos if name == expected_macos else name for name in names])
            with self.assertRaises(ManifestError) as caught:
                check_release_manifest(tmp, resolved, run_id=RUN_ID, sha=SHA)
        message = str(caught.exception)
        self.assertIn(f"missing: {expected_macos}", message)
        self.assertIn(f"unexpected file: {wrong_macos}", message)

    def test_extra_file_is_rejected_so_only_verified_assets_can_pass(self):
        resolved = resolved_for("workflow_dispatch", "refs/heads/main")
        names = expected_assets(resolved, run_id=RUN_ID, sha=SHA)
        with tempfile.TemporaryDirectory() as tmp:
            populate(tmp, names + ["ios-ipa/notes.txt"])
            with self.assertRaisesRegex(ManifestError, "unexpected file: ios-ipa/notes.txt"):
                check_release_manifest(tmp, resolved, run_id=RUN_ID, sha=SHA)

    def test_rc_tag_keeps_the_suffix_on_all_seven_asset_names(self):
        resolved = resolved_for("push", "refs/tags/v1.5.0-rc.1")
        names = expected_assets(resolved)
        self.assertEqual(
            names,
            [
                "windows-installer/XDRemux-Windows-1.5.0-rc.1-Setup.exe",
                "android-apk/XDRemux-Android-1.5.0-rc.1.apk",
                "macos-dmg/XDRemux-macOS-1.5.0-rc.1.dmg",
                "ios-ipa/XDRemux-iOS-1.5.0-rc.1-unsigned.ipa",
                "linux-x64-release/XDRemux-Linux-1.5.0-rc.1-x64.AppImage",
                "linux-x64-release/XDRemux-Linux-1.5.0-rc.1-x64.tar.gz",
                "linux-x64-release/XDRemux-Linux-1.5.0-rc.1-x64.sha256",
            ],
        )
        with tempfile.TemporaryDirectory() as tmp:
            populate(tmp, names)
            result = check_release_manifest(tmp, resolved)
        self.assertEqual(result["files"], names)

    def test_manual_build_rejects_tag_suffix_assets_and_wrong_ci_identifiers(self):
        cases = (
            {"android_asset_version": "ci-deadbee"},
            {"windows_asset_version": "ci-123457"},
            {"macos_asset_version": "ci-deadbee"},
            {"ios_asset_version": "ci-0123457"},
            {"linux_asset_version": "1.5.0-rc.1"},
            {"prerelease": "true"},
            {"asset_version": "1.5.0"},
        )
        base = resolved_for("workflow_dispatch", "refs/heads/main")
        for changes in cases:
            with self.subTest(changes=changes):
                broken = dict(base, **changes)
                with self.assertRaises(ManifestError):
                    expected_assets(broken, run_id=RUN_ID, sha=SHA)

    def test_tag_builds_require_every_platform_to_use_the_tag_asset_version(self):
        base = resolved_for("push", "refs/tags/v1.5.0")
        self.assertEqual(expected_assets(base)[0], "windows-installer/XDRemux-Windows-1.5.0-Setup.exe")
        for key in (
            "windows_asset_version",
            "android_asset_version",
            "macos_asset_version",
            "ios_asset_version",
            "linux_asset_version",
        ):
            with self.subTest(key=key):
                with self.assertRaises(ManifestError):
                    expected_assets(dict(base, **{key: "1.5.1"}))
        with self.assertRaisesRegex(ManifestError, "does not match package_version"):
            expected_assets(dict(base, asset_version="1.5.1"))
        with self.assertRaisesRegex(ManifestError, "disagrees with tag"):
            expected_assets(resolved_for("push", "refs/tags/v1.5.0-rc.1") | {"prerelease": "false"})

    def test_missing_ipa_directory_fails_the_cli(self):
        resolved = resolved_for("workflow_dispatch", "refs/heads/main")
        names = expected_assets(resolved, run_id=RUN_ID, sha=SHA)
        missing = "ios-ipa/XDRemux-iOS-ci-0123456-unsigned.ipa"
        with tempfile.TemporaryDirectory() as tmp:
            populate(tmp, [name for name in names if name != missing])
            stderr = io.StringIO()
            with contextlib.redirect_stderr(stderr):
                status = main(
                    [
                        "--dist", tmp,
                        "--package-version", "1.5.0",
                        "--build-number", "43",
                        "--asset-version", "",
                        "--windows-asset-version", f"ci-{RUN_ID}",
                        "--android-asset-version", "ci-0123456",
                        "--macos-asset-version", "ci-0123456",
                        "--ios-asset-version", "ci-0123456",
                        "--linux-asset-version", "1.5.0",
                        "--release-push", "false",
                        "--prerelease", "false",
                        "--run-id", RUN_ID,
                        "--sha", SHA,
                    ]
                )
        self.assertEqual(status, 1)
        self.assertIn(f"missing: {missing}", stderr.getvalue())

    def test_empty_directory_reports_all_seven_missing(self):
        resolved = resolved_for("push", "refs/tags/v1.5.0-rc.1")
        with tempfile.TemporaryDirectory() as tmp:
            with self.assertRaises(ManifestError) as caught:
                check_release_manifest(tmp, resolved)
        message = str(caught.exception)
        for name in expected_assets(resolved):
            self.assertIn(f"missing: {name}", message)
        self.assertIn("expected 7 assets, found 0 files", message)


if __name__ == "__main__":
    unittest.main()
