from pathlib import Path
import unittest


ROOT = Path(__file__).resolve().parents[2]
RELEASE = (ROOT / ".github/workflows/release.yml").read_text(encoding="utf-8")
LINUX = (ROOT / ".github/workflows/linux.yml").read_text(encoding="utf-8")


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
        self.assertIn("needs: [windows, windows-arm64, android, macos, ios, linux]", block)
        self.assertIn("always() && github.event_name == 'push'", block)
        self.assertIn("startsWith(github.ref, 'refs/tags/v')", block)
        for job in ("windows", "android", "macos", "ios", "linux"):
            with self.subTest(job=job):
                self.assertIn(f"needs.{job}.result == 'success'", block)
        self.assertIn("draft: true", block)
        self.assertIn("prerelease: ${{ contains(github.ref_name, '-') }}", block)
        self.assertIn("body_path: tools/installer/RELEASE_NOTES_${{ github.ref_name }}.md", block)

    def test_every_flutter_build_uses_the_same_package_version_and_build_number(self):
        self.assertIn('--build-name="$env:APP_VERSION" --build-number="$env:APP_BUILD_NUMBER"', RELEASE)
        self.assertIn('--build-name="$APP_VERSION" --build-number="$APP_BUILD_NUMBER"', RELEASE)
        self.assertIn('--build-name="${{ steps.version.outputs.package_version }}"', LINUX)
        self.assertIn('--build-number="${{ steps.version.outputs.build_number }}"', LINUX)
        self.assertNotIn('"$GITHUB_REF_NAME"', LINUX)
        self.assertNotIn('"${GITHUB_REF_NAME#v}"', LINUX)


if __name__ == "__main__":
    unittest.main()
