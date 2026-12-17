import subprocess
import sys
import tempfile
from pathlib import Path
import unittest


ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "tools/release/resolve_version.py"
SHA = "0123456789abcdef0123456789abcdef01234567"
RUN_ID = "123456"


def write_pubspec(directory, version="1.5.0+43"):
    pubspec = directory / "pubspec.yaml"
    pubspec.write_text(f"name: xdremux\nversion: {version}\n", encoding="utf-8")
    return pubspec


class ResolveVersionCLITest(unittest.TestCase):
    def run_resolver(self, directory, *args, pubspec_version="1.5.0+43"):
        pubspec = write_pubspec(directory, pubspec_version)
        output = directory / "github-output.txt"
        command = [
            sys.executable,
            str(SCRIPT),
            "--pubspec",
            str(pubspec),
            "--github-output",
            str(output),
            *args,
        ]
        result = subprocess.run(command, check=False, capture_output=True, text=True)
        values = {}
        if output.exists():
            for line in output.read_text(encoding="utf-8").splitlines():
                key, value = line.split("=", 1)
                values[key] = value
        return result, values

    def release_args(self, event_name, ref):
        return (
            "--mode", "release",
            "--event-name", event_name,
            "--ref", ref,
            "--run-id", RUN_ID,
            "--sha", SHA,
        )

    def test_manual_main_branch_builds_with_ci_asset_names(self):
        with tempfile.TemporaryDirectory() as tmp:
            result, outputs = self.run_resolver(
                Path(tmp), *self.release_args("workflow_dispatch", "refs/heads/main")
            )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(outputs["package_version"], "1.5.0")
        self.assertEqual(outputs["build_number"], "43")
        self.assertEqual(outputs["asset_version"], "")
        self.assertEqual(outputs["windows_asset_version"], f"ci-{RUN_ID}")
        self.assertEqual(outputs["android_asset_version"], "ci-0123456")
        self.assertEqual(outputs["macos_asset_version"], "ci-0123456")
        self.assertEqual(outputs["ios_asset_version"], "ci-0123456")
        self.assertEqual(outputs["linux_asset_version"], "1.5.0")
        self.assertEqual(outputs["release_push"], "false")
        self.assertEqual(outputs["prerelease"], "false")

    def test_manual_preview_branch_is_not_a_release_tag(self):
        with tempfile.TemporaryDirectory() as tmp:
            result, outputs = self.run_resolver(
                Path(tmp), *self.release_args("workflow_dispatch", "refs/heads/v1.5-preview")
            )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(outputs["windows_asset_version"], f"ci-{RUN_ID}")
        self.assertEqual(outputs["android_asset_version"], "ci-0123456")
        self.assertEqual(outputs["macos_asset_version"], "ci-0123456")
        self.assertEqual(outputs["ios_asset_version"], "ci-0123456")
        self.assertEqual(outputs["linux_asset_version"], "1.5.0")
        self.assertEqual(outputs["release_push"], "false")

    def test_manual_tag_selection_still_uses_ci_asset_names(self):
        with tempfile.TemporaryDirectory() as tmp:
            result, outputs = self.run_resolver(
                Path(tmp), *self.release_args("workflow_dispatch", "refs/tags/v1.5.0")
            )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(outputs["asset_version"], "")
        self.assertEqual(outputs["windows_asset_version"], f"ci-{RUN_ID}")
        self.assertEqual(outputs["android_asset_version"], "ci-0123456")
        self.assertEqual(outputs["macos_asset_version"], "ci-0123456")
        self.assertEqual(outputs["ios_asset_version"], "ci-0123456")
        self.assertEqual(outputs["linux_asset_version"], "1.5.0")
        self.assertEqual(outputs["release_push"], "false")

    def test_push_release_tag_uses_tag_asset_version(self):
        with tempfile.TemporaryDirectory() as tmp:
            result, outputs = self.run_resolver(
                Path(tmp), *self.release_args("push", "refs/tags/v1.5.0")
            )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(outputs["asset_version"], "1.5.0")
        self.assertEqual(outputs["windows_asset_version"], "1.5.0")
        self.assertEqual(outputs["android_asset_version"], "1.5.0")
        self.assertEqual(outputs["macos_asset_version"], "1.5.0")
        self.assertEqual(outputs["ios_asset_version"], "1.5.0")
        self.assertEqual(outputs["linux_asset_version"], "1.5.0")
        self.assertEqual(outputs["release_push"], "true")
        self.assertEqual(outputs["prerelease"], "false")

    def test_push_prerelease_tags_keep_full_suffix(self):
        for tag in ("v1.5.0-pre.1", "v1.5.0-rc.1"):
            with self.subTest(tag=tag), tempfile.TemporaryDirectory() as tmp:
                result, outputs = self.run_resolver(
                    Path(tmp), *self.release_args("push", f"refs/tags/{tag}")
                )
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(outputs["asset_version"], tag.removeprefix("v"))
            self.assertEqual(outputs["windows_asset_version"], tag.removeprefix("v"))
            self.assertEqual(outputs["android_asset_version"], tag.removeprefix("v"))
            self.assertEqual(outputs["macos_asset_version"], tag.removeprefix("v"))
            self.assertEqual(outputs["ios_asset_version"], tag.removeprefix("v"))
            self.assertEqual(outputs["linux_asset_version"], tag.removeprefix("v"))
            self.assertEqual(outputs["prerelease"], "true")

    def test_mismatched_push_tag_is_rejected_before_platforms(self):
        with tempfile.TemporaryDirectory() as tmp:
            result, outputs = self.run_resolver(
                Path(tmp), *self.release_args("push", "refs/tags/v1.5.1")
            )
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("does not match pubspec package version", result.stderr)
        self.assertEqual(outputs, {})

    def test_malformed_push_tags_are_rejected_before_platforms(self):
        tags = (
            "v1.5",
            "v1.5.0-beta.1",
            "v1.5.0-pre",
            "v1.5.0+43",
            "v1.5.0-pre.1.2",
        )
        for tag in tags:
            with self.subTest(tag=tag), tempfile.TemporaryDirectory() as tmp:
                result, outputs = self.run_resolver(
                    Path(tmp), *self.release_args("push", f"refs/tags/{tag}")
                )
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("release tag must look like", result.stderr)
            self.assertEqual(outputs, {})

    def test_invalid_pubspec_versions_are_rejected_even_for_manual_builds(self):
        versions = ("1.5.0", "1.5.0+0", "1.5.0+abc", "1.5+43")
        for version in versions:
            with self.subTest(version=version), tempfile.TemporaryDirectory() as tmp:
                result, outputs = self.run_resolver(
                    Path(tmp),
                    *self.release_args("workflow_dispatch", "refs/heads/main"),
                    pubspec_version=version,
                )
            self.assertNotEqual(result.returncode, 0)
            self.assertEqual(outputs, {})

    def linux_args(self, requested_version="", requested_package="", requested_build=""):
        return (
            "--mode", "linux",
            "--requested-asset-version", requested_version,
            "--requested-package-version", requested_package,
            "--requested-build-number", requested_build,
        )

    def test_linux_defaults_to_package_version_without_ref_inference(self):
        with tempfile.TemporaryDirectory() as tmp:
            result, outputs = self.run_resolver(Path(tmp), *self.linux_args())
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(outputs["package_version"], "1.5.0")
        self.assertEqual(outputs["build_number"], "43")
        self.assertEqual(outputs["asset_version"], "1.5.0")
        self.assertEqual(outputs["prerelease"], "false")

    def test_linux_accepts_explicit_prerelease_asset_version(self):
        for version in ("1.5.0-pre.1", "1.5.0-rc.1"):
            with self.subTest(version=version), tempfile.TemporaryDirectory() as tmp:
                result, outputs = self.run_resolver(Path(tmp), *self.linux_args(version))
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(outputs["asset_version"], version)
            self.assertEqual(outputs["prerelease"], "true")

    def test_linux_validates_release_caller_package_and_build(self):
        with tempfile.TemporaryDirectory() as tmp:
            result, outputs = self.run_resolver(
                Path(tmp), *self.linux_args("1.5.0-pre.1", "1.5.0", "43")
            )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(outputs["asset_version"], "1.5.0-pre.1")

    def test_linux_rejects_mismatched_or_malformed_versions(self):
        cases = (
            ("1.5.1", "", ""),
            ("1.5.0-beta.1", "", ""),
            ("1.5.0", "1.5.1", ""),
            ("1.5.0", "", "44"),
        )
        for version, package, build in cases:
            with self.subTest(version=version, package=package, build=build), tempfile.TemporaryDirectory() as tmp:
                result, outputs = self.run_resolver(
                    Path(tmp), *self.linux_args(version, package, build)
                )
            self.assertNotEqual(result.returncode, 0)
            self.assertEqual(outputs, {})


if __name__ == "__main__":
    unittest.main()
