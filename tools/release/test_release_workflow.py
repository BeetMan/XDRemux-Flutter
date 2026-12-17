from pathlib import Path
import unittest


ROOT = Path(__file__).resolve().parents[2]
RELEASE = (ROOT / ".github/workflows/release.yml").read_text(encoding="utf-8")
LINUX = (ROOT / ".github/workflows/linux.yml").read_text(encoding="utf-8")
ARM64 = (ROOT / ".github/workflows/windows-arm64.yml").read_text(encoding="utf-8")
CI = (ROOT / ".github/workflows/ci.yml").read_text(encoding="utf-8")
APPLE_CI = (ROOT / ".github/workflows/apple-ci.yml").read_text(encoding="utf-8")
BUILD_IOS = (ROOT / "xdremux/rust/build_ios.sh").read_text(encoding="utf-8")
BUILD_IOS_SIM = (ROOT / "xdremux/rust/build_ios_sim.sh").read_text(encoding="utf-8")


def job_block(text, job):
    lines = text.splitlines()
    start = lines.index(f"  {job}:")
    end = len(lines)
    for index in range(start + 1, len(lines)):
        line = lines[index]
        if line.startswith("  ") and not line.startswith("    ") and line.strip().endswith(":"):
            end = index
            break
    return "\n".join(lines[start:end])


class ReleaseWorkflowStaticTest(unittest.TestCase):
    def test_every_release_core_build_and_test_uses_the_lockfile(self):
        self.assertIn("cargo test --workspace --locked", CI)
        self.assertIn("cargo build --locked -p xdremux-core --release", CI)
        self.assertEqual(RELEASE.count("cargo build --locked -p xdremux-core --release"), 2)
        self.assertIn("build --locked --release", RELEASE)
        self.assertIn("cargo ndk -t arm64-v8a", RELEASE)
        self.assertIn("cargo build --locked --target aarch64-apple-ios --release --lib", BUILD_IOS)
        self.assertIn("cargo build --locked --target aarch64-apple-ios-sim --release --lib", BUILD_IOS_SIM)
        self.assertNotIn("cargo build -p", RELEASE)

    def test_flutter_builds_never_resolve_dependencies_and_lockfiles_stay_unchanged(self):
        self.assertIn(
            "flutter build apk --release --no-pub --target-platform android-arm64",
            RELEASE,
        )
        for command in (
            "flutter build windows --release --no-pub",
            "flutter build macos --release --no-pub",
            "flutter build ipa --release --no-codesign --no-pub",
        ):
            with self.subTest(command=command):
                self.assertIn(command, RELEASE)
        self.assertIn("flutter build linux --release --no-pub", LINUX)
        self.assertEqual(RELEASE.count("git diff --exit-code -- apps/flutter/pubspec.lock"), 4)
        self.assertEqual(LINUX.count("git diff --exit-code -- apps/flutter/pubspec.lock"), 1)
        self.assertEqual(RELEASE.count("flutter pub get --enforce-lockfile"), 4)
        self.assertIn("flutter pub get --enforce-lockfile", LINUX)

    def test_cbindgen_cache_and_install_are_version_pinned(self):
        self.assertIn("CBINDGEN_VERSION: 0.29.4", CI)
        self.assertIn("key: cbindgen-${{ runner.os }}-${{ env.CBINDGEN_VERSION }}", CI)
        self.assertNotIn("key: cbindgen-${{ runner.os }}-v1", CI)
        self.assertIn("CBINDGEN_VERSION: 0.29.4", APPLE_CI)
        self.assertIn("cbindgen-${{ env.CBINDGEN_VERSION }}", APPLE_CI)
        for workflow in (CI, APPLE_CI):
            with self.subTest(workflow=workflow.splitlines()[0]):
                self.assertIn('cargo install cbindgen --version "$CBINDGEN_VERSION" --locked', workflow)
                self.assertIn('test "$(cbindgen --version)" = "cbindgen $CBINDGEN_VERSION"', workflow)
                self.assertNotIn("cargo install cbindgen --locked", workflow)

    def test_all_release_platforms_consume_the_central_version_job(self):
        expected = {
            "windows": "windows_asset_version",
            "android": "android_asset_version",
            "macos": "macos_asset_version",
            "ios": "ios_asset_version",
        }
        for job, output in expected.items():
            with self.subTest(job=job):
                block = job_block(RELEASE, job)
                self.assertIn("needs: version", block)
                self.assertIn("APP_VERSION: ${{ needs.version.outputs.package_version }}", block)
                self.assertIn("APP_BUILD_NUMBER: ${{ needs.version.outputs.build_number }}", block)
                self.assertIn("TAG_VERSION: ${{ needs.version.outputs." + output + " }}", block)

    def test_linux_reuse_receives_package_build_and_asset_versions(self):
        block = job_block(RELEASE, "linux")
        self.assertIn("needs: version", block)
        self.assertIn("uses: ./.github/workflows/linux.yml", block)
        self.assertIn("version: ${{ needs.version.outputs.linux_asset_version }}", block)
        self.assertIn("package_version: ${{ needs.version.outputs.package_version }}", block)
        self.assertIn("build_number: ${{ needs.version.outputs.build_number }}", block)

    def test_manual_platform_selection_conditions_are_preserved(self):
        for job in ("windows", "macos", "linux"):
            with self.subTest(job=job):
                self.assertIn("inputs.platforms == 'all'", job_block(RELEASE, job))
        self.assertIn("inputs.platforms != 'ios'", job_block(RELEASE, "android"))
        self.assertIn("inputs.platforms != 'android'", job_block(RELEASE, "ios"))

    def test_publish_is_push_tag_gated_by_exactly_five_shipping_platforms(self):
        block = job_block(RELEASE, "publish")
        self.assertIn("needs: [windows, android, macos, ios, linux]", block)
        self.assertNotIn("windows-arm64", block)
        self.assertIn("always() && github.event_name == 'push'", block)
        self.assertIn("startsWith(github.ref, 'refs/tags/v')", block)
        for job in ("windows", "android", "macos", "ios", "linux"):
            with self.subTest(job=job):
                self.assertIn(f"needs.{job}.result == 'success'", block)
        self.assertIn("draft: true", block)
        self.assertIn("prerelease: ${{ contains(github.ref_name, '-') }}", block)
        self.assertIn("body_path: tools/installer/RELEASE_NOTES_${{ github.ref_name }}.md", block)

    def test_windows_arm64_is_a_manual_experiment_outside_release(self):
        self.assertNotIn("\n  windows-arm64:\n", "\n" + RELEASE)
        self.assertNotIn("dist/windows-arm64-installer/", RELEASE)
        trigger = ARM64.split("permissions:", 1)[0]
        self.assertIn("workflow_dispatch:", trigger)
        self.assertNotIn("push:", trigger)
        block = job_block(ARM64, "windows-arm64")
        self.assertIn("runs-on: windows-11-arm", block)
        self.assertIn("architecture: arm64", block)
        self.assertIn("0xAA64", block)
        self.assertIn("XDRemux-Windows-arm64-${{ env.TAG_VERSION }}-Setup.exe", block)

    def test_every_flutter_build_uses_the_same_package_version_and_build_number(self):
        self.assertIn('--build-name="$env:APP_VERSION" --build-number="$env:APP_BUILD_NUMBER"', RELEASE)
        self.assertIn('--build-name="$APP_VERSION" --build-number="$APP_BUILD_NUMBER"', RELEASE)
        self.assertIn('--build-name="${{ steps.version.outputs.package_version }}"', LINUX)
        self.assertIn('--build-number="${{ steps.version.outputs.build_number }}"', LINUX)
        self.assertNotIn('"$GITHUB_REF_NAME"', LINUX)
        self.assertNotIn('"${GITHUB_REF_NAME#v}"', LINUX)


if __name__ == "__main__":
    unittest.main()
