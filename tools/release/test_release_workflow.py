from pathlib import Path
import unittest


ROOT = Path(__file__).resolve().parents[2]
RELEASE = (ROOT / ".github/workflows/release.yml").read_text(encoding="utf-8")
LINUX = (ROOT / ".github/workflows/linux.yml").read_text(encoding="utf-8")
LINUX_BUILD = (ROOT / ".github/workflows/linux-build.yml").read_text(encoding="utf-8")
ARM64 = (ROOT / ".github/workflows/windows-arm64.yml").read_text(encoding="utf-8")
CI = (ROOT / ".github/workflows/ci.yml").read_text(encoding="utf-8")
APPLE_CI = (ROOT / ".github/workflows/apple-ci.yml").read_text(encoding="utf-8")
BUILD_IOS = (ROOT / "xdremux/rust/build_ios.sh").read_text(encoding="utf-8")
BUILD_IOS_SIM = (ROOT / "xdremux/rust/build_ios_sim.sh").read_text(encoding="utf-8")
IOS_PROJECT = (ROOT / "apps/flutter/ios/Runner.xcodeproj/project.pbxproj").read_text(encoding="utf-8")
IOS_SHARE_PLIST = (ROOT / "apps/flutter/ios/Share Extension/Info.plist").read_text(encoding="utf-8")
WINDOWS_RC = (ROOT / "apps/flutter/windows/runner/Runner.rc").read_text(encoding="utf-8")
ANDROID_GRADLE = (ROOT / "apps/flutter/android/app/build.gradle.kts").read_text(encoding="utf-8")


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
    def assert_checked_before_upload(self, job, check_step, upload_step, workflow=None):
        block = job_block(workflow or RELEASE, job)
        self.assertIn(check_step, block)
        self.assertIn(upload_step, block)
        self.assertLess(block.index(check_step), block.index(upload_step))

    def test_each_shipping_platform_verifies_the_final_package_before_upload(self):
        self.assert_checked_before_upload(
            "windows",
            "Verify Runner PE architecture/version and installer product version",
            "Upload Windows installer",
        )
        windows = job_block(RELEASE, "windows")
        self.assertIn("./tools/release/verify_windows.ps1", windows)
        self.assertIn("-ExpectedVersion \"$env:APP_VERSION\"", windows)
        self.assertIn("-ExpectedBuildNumber \"$env:APP_BUILD_NUMBER\"", windows)
        self.assertIn("VS_VERSION_INFO VERSIONINFO", WINDOWS_RC)

        self.assert_checked_before_upload(
            "android",
            "Verify final APK ABI, native payload and version",
            "Upload Android APK",
        )
        android = job_block(RELEASE, "android")
        self.assertIn("tools/android/verify_apk.py", android)
        self.assertIn('--expected-version "$APP_VERSION"', android)
        self.assertIn('--expected-build-number "$APP_BUILD_NUMBER"', android)
        self.assertIn('XDRemux-Android-$TAG_VERSION.apk', android)
        self.assertIn("XDREMUX_REQUIRE_RELEASE_SIGNING=true", android)

        self.assert_checked_before_upload(
            "macos",
            "Verify packaged DMG version and build number",
            "Upload macOS DMG",
        )
        macos = job_block(RELEASE, "macos")
        self.assertIn("verify_macos_dmg.sh", macos)
        self.assertIn('"$APP_VERSION" "$APP_BUILD_NUMBER"', macos)

        self.assert_checked_before_upload(
            "ios",
            "Verify final unsigned IPA versions and bundled frameworks",
            "Upload iOS IPA",
        )
        ios = job_block(RELEASE, "ios")
        self.assertIn("verify_ios_ipa.py", ios)
        self.assertIn('--expected-version "$APP_VERSION"', ios)
        self.assertIn('--expected-build-number "$APP_BUILD_NUMBER"', ios)
        self.assertIn("--expected-deployment-target 15.0", ios)
        self.assertIn("Validated all Dart runtime FFI exports in the iOS archive.", ios)
        self.assertIn("xdremux_transfer.framework/xdremux_transfer", ios)

        self.assert_checked_before_upload(
            "linux-x64",
            "Verify Linux asset names, checksums and bundled version data",
            "Upload Linux artifacts",
            workflow=LINUX_BUILD,
        )
        linux = job_block(LINUX_BUILD, "linux-x64")
        self.assertIn("verify_linux_release.py", linux)
        self.assertIn("--asset-version \"${{ steps.version.outputs.asset_version }}\"", linux)
        self.assertIn("--package-version \"${{ steps.version.outputs.package_version }}\"", linux)
        self.assertIn("--build-number \"${{ steps.version.outputs.build_number }}\"", linux)

    def test_ios_share_extension_takes_both_values_from_flutter_build_settings(self):
        extension = IOS_PROJECT[IOS_PROJECT.index("D5EA00000000000000000013 /* Debug */"):]
        self.assertIn("<string>$(FLUTTER_BUILD_NAME)</string>", IOS_SHARE_PLIST)
        self.assertIn("<string>$(FLUTTER_BUILD_NUMBER)</string>", IOS_SHARE_PLIST)
        self.assertIn("<key>CFBundleShortVersionString</key>", IOS_SHARE_PLIST)
        self.assertEqual(extension.count('CURRENT_PROJECT_VERSION = "$(FLUTTER_BUILD_NUMBER)";'), 3)
        self.assertEqual(extension.count('MARKETING_VERSION = "$(FLUTTER_BUILD_NAME)";'), 3)
        self.assertEqual(
            extension.count("baseConfigurationReference = 9740EEB31CF90195004384FC /* Generated.xcconfig */;"),
            3,
        )
        self.assertNotIn("CURRENT_PROJECT_VERSION = 1;", extension)
        self.assertNotIn("MARKETING_VERSION = 1.0;", extension)

    def test_android_no_pub_release_filters_the_unlinked_dev_plugin_registrant(self):
        self.assertIn('val transferTestApp = System.getenv("XDREMUX_TRANSFER_TEST_APP") == "true"', ANDROID_GRADLE)
        self.assertIn("fun removeIntegrationTestRegistrations(source: String): String", ANDROID_GRADLE)
        self.assertIn('lines[index].trim() == "try {"', ANDROID_GRADLE)
        self.assertIn('it.contains("dev.flutter.plugins.integration_test.")', ANDROID_GRADLE)
        self.assertIn('tasks.register("filterGeneratedPluginRegistrant")', ANDROID_GRADLE)
        self.assertIn("if (!transferTestApp) {", ANDROID_GRADLE)
        self.assertIn('tasks.named("preBuild").configure { dependsOn(filterGeneratedPluginRegistrant) }', ANDROID_GRADLE)
        # The isolated integration target still links the plugin and keeps its block.
        self.assertIn("if (transferTestApp) {", ANDROID_GRADLE)
        self.assertIn('implementation(project(":integration_test"))', ANDROID_GRADLE)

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
        self.assertIn("flutter build linux --release --no-pub", LINUX_BUILD)
        self.assertEqual(RELEASE.count("git diff --exit-code -- apps/flutter/pubspec.lock"), 4)
        self.assertEqual(LINUX_BUILD.count("git diff --exit-code -- apps/flutter/pubspec.lock"), 1)
        self.assertEqual(RELEASE.count("flutter pub get --enforce-lockfile"), 4)
        self.assertIn("flutter pub get --enforce-lockfile", LINUX_BUILD)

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
        self.assertIn("uses: ./.github/workflows/linux-build.yml", block)
        self.assertIn("version: ${{ needs.version.outputs.linux_asset_version }}", block)
        self.assertIn("package_version: ${{ needs.version.outputs.package_version }}", block)
        self.assertIn("build_number: ${{ needs.version.outputs.build_number }}", block)

    def test_manual_platform_selection_conditions_are_preserved(self):
        for job in ("windows", "macos", "linux"):
            with self.subTest(job=job):
                self.assertIn("inputs.platforms == 'all'", job_block(RELEASE, job))
        self.assertIn("inputs.platforms != 'ios'", job_block(RELEASE, "android"))
        self.assertIn("inputs.platforms != 'android'", job_block(RELEASE, "ios"))

    def test_manifest_runs_after_every_shipping_platform_for_manual_and_tag_builds(self):
        block = job_block(RELEASE, "manifest")
        self.assertIn("needs: [version, windows, android, macos, ios, linux]", block)
        self.assertIn("always()", block)
        for job in ("version", "windows", "android", "macos", "ios", "linux"):
            with self.subTest(job=job):
                self.assertIn(f"needs.{job}.result == 'success'", block)
        # Manual all must run the same manifest; publish itself is gated below.
        self.assertNotIn("github.event_name == 'push'", block)
        self.assertIn("uses: actions/download-artifact@v8", block)
        self.assertIn("path: dist", block)
        self.assertIn("tools/release/check_release_manifest.py", block)
        for flag in (
            "--package-version",
            "--build-number",
            "--asset-version",
            "--windows-asset-version",
            "--android-asset-version",
            "--macos-asset-version",
            "--ios-asset-version",
            "--linux-asset-version",
            "--release-push",
            "--prerelease",
        ):
            with self.subTest(flag=flag):
                self.assertIn(flag, block)
        for output in (
            "package_version",
            "build_number",
            "asset_version",
            "windows_asset_version",
            "android_asset_version",
            "macos_asset_version",
            "ios_asset_version",
            "linux_asset_version",
            "release_push",
            "prerelease",
        ):
            with self.subTest(output=output):
                self.assertIn(
                    f"{output}: ${{{{ needs.version.outputs.{output} }}}}",
                    block.split("steps:", 1)[0],
                )
        for variable, output in {
            "PACKAGE_VERSION": "package_version",
            "BUILD_NUMBER": "build_number",
            "ASSET_VERSION": "asset_version",
            "WINDOWS_ASSET_VERSION": "windows_asset_version",
            "ANDROID_ASSET_VERSION": "android_asset_version",
            "MACOS_ASSET_VERSION": "macos_asset_version",
            "IOS_ASSET_VERSION": "ios_asset_version",
            "LINUX_ASSET_VERSION": "linux_asset_version",
            "RELEASE_PUSH": "release_push",
            "PRERELEASE": "prerelease",
        }.items():
            with self.subTest(env=variable):
                self.assertIn(
                    f"{variable}: ${{{{ needs.version.outputs.{output} }}}}",
                    block,
                )

    def test_publish_is_push_tag_gated_by_five_platforms_and_manifest(self):
        block = job_block(RELEASE, "publish")
        self.assertIn("needs: [windows, android, macos, ios, linux, manifest]", block)
        self.assertNotIn("windows-arm64", block)
        self.assertIn("always() && github.event_name == 'push'", block)
        self.assertIn("startsWith(github.ref, 'refs/tags/v')", block)
        for job in ("windows", "android", "macos", "ios", "linux", "manifest"):
            with self.subTest(job=job):
                self.assertIn(f"needs.{job}.result == 'success'", block)
        self.assertIn("draft: true", block)
        self.assertIn("prerelease: ${{ contains(github.ref_name, '-') }}", block)
        self.assertIn("body_path: tools/installer/RELEASE_NOTES_${{ github.ref_name }}.md", block)

    def test_publish_rechecks_and_uploads_only_the_exact_seven_verified_names(self):
        block = job_block(RELEASE, "publish")
        self.assertIn("tools/release/check_release_manifest.py", block)
        self.assertIn("needs.manifest.outputs.package_version", block)
        self.assertIn("permissions:\n      contents: write", block)
        self.assertNotIn("XDRemux-Windows-*-Setup.exe", block)
        self.assertNotIn("XDRemux-Android-*.apk", block)
        self.assertNotIn("softprops/action-gh-release@v3", block.split("Re-verify", 1)[0])
        for expected in (
            "dist/windows-installer/XDRemux-Windows-${{ needs.manifest.outputs.windows_asset_version }}-Setup.exe",
            "dist/android-apk/XDRemux-Android-${{ needs.manifest.outputs.android_asset_version }}.apk",
            "dist/macos-dmg/XDRemux-macOS-${{ needs.manifest.outputs.macos_asset_version }}.dmg",
            "dist/ios-ipa/XDRemux-iOS-${{ needs.manifest.outputs.ios_asset_version }}-unsigned.ipa",
            "dist/linux-x64-release/XDRemux-Linux-${{ needs.manifest.outputs.linux_asset_version }}-x64.AppImage",
            "dist/linux-x64-release/XDRemux-Linux-${{ needs.manifest.outputs.linux_asset_version }}-x64.tar.gz",
            "dist/linux-x64-release/XDRemux-Linux-${{ needs.manifest.outputs.linux_asset_version }}-x64.sha256",
        ):
            with self.subTest(asset=expected):
                files = block.split("          files: |", 1)[1]
                self.assertEqual(files.count(expected.strip()), 1)
        self.assertLess(block.index("Re-verify the seven downloaded assets"), block.index("Publish release"))

    def test_release_is_read_only_by_default_and_only_publish_may_write(self):
        header = RELEASE.split("\njobs:\n", 1)[0]
        self.assertIn("permissions:\n  contents: read\n", header)
        self.assertNotIn("contents: write", header)
        self.assertEqual(RELEASE.count("contents: write"), 1)
        self.assertIn("permissions:\n      contents: write", job_block(RELEASE, "publish"))
        for job in ("version", "windows", "android", "macos", "ios", "linux", "manifest"):
            with self.subTest(job=job):
                self.assertNotIn("contents: write", job_block(RELEASE, job))

    def test_linux_reuse_is_read_only_and_standalone_attach_keeps_write(self):
        wrapper_header = LINUX.split("\njobs:\n", 1)[0]
        self.assertIn("permissions:\n  contents: read\n", wrapper_header)
        self.assertNotIn("contents: write", wrapper_header)
        self.assertEqual(LINUX.count("contents: write"), 1)
        self.assertNotIn("workflow_call:", wrapper_header)
        self.assertNotIn("contents: write", job_block(LINUX, "linux-x64"))
        attach = job_block(LINUX, "attach-release")
        self.assertIn("contents: write", attach)
        self.assertIn("github.workflow == 'Linux'", attach)
        self.assertIn("github.event_name == 'workflow_dispatch'", attach)
        self.assertIn("inputs.attach_release_tag != ''", attach)
        self.assertIn("workflow_dispatch:", wrapper_header)
        self.assertIn("attach_release_tag:", wrapper_header)
        self.assertIn("pull_request:", wrapper_header)
        wrapper_job = job_block(LINUX, "linux-x64")
        self.assertIn("uses: ./.github/workflows/linux-build.yml", wrapper_job)
        self.assertIn("version: ${{ inputs.version }}", wrapper_job)

        # The only workflow reused by Release cannot ask for write access, so a
        # read-only default Release permissions block is accepted by GitHub.
        build_header = LINUX_BUILD.split("\njobs:\n", 1)[0]
        self.assertIn("permissions:\n  contents: read\n", build_header)
        self.assertNotIn("contents: write", LINUX_BUILD)
        self.assertIn("workflow_call:", build_header)
        self.assertNotIn("workflow_dispatch:", build_header)
        self.assertNotIn("pull_request:", build_header)
        self.assertIn("outputs:\n      version:", build_header)
        self.assertIn("value: ${{ jobs.linux-x64.outputs.version }}", build_header)
        self.assertNotIn("gh release upload", LINUX_BUILD)
        self.assertIn("version: ${{ needs.version.outputs.linux_asset_version }}", job_block(RELEASE, "linux"))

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
        self.assertIn('--build-name="${{ steps.version.outputs.package_version }}"', LINUX_BUILD)
        self.assertIn('--build-number="${{ steps.version.outputs.build_number }}"', LINUX_BUILD)
        self.assertNotIn('"$GITHUB_REF_NAME"', LINUX_BUILD)
        self.assertNotIn('"${GITHUB_REF_NAME#v}"', LINUX_BUILD)


if __name__ == "__main__":
    unittest.main()
