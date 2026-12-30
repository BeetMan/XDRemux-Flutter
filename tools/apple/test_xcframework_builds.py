"""Exercise the Apple build scripts with failing tools and cached libraries."""

import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[2]
IMAGE = "xdremux/rust/build_apple.sh"
TRANSFER = "tools/apple/build_transfer_xcframework.sh"


@unittest.skipUnless(os.name == "posix", "requires Bash")
class XCFrameworkBuildTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory(prefix="apple builds ")
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.bin = self.root / "bin"
        self.bin.mkdir()
        for script in (IMAGE, TRANSFER):
            (self.root / script).parent.mkdir(parents=True)
            shutil.copyfile(ROOT / script, self.root / script)
        self.tool("sysctl", "echo 2")
        self.tool("xcrun", 'test "$1" = --sdk || exit 95; echo "/mock SDK"')
        self.tool("cargo", """
if [ "$1" = metadata ]; then
  printf '{"target_directory":"%s/target"}\n' "$TEST_ROOT"
else
  exit 42
fi""")
        for tool in ("libtool", "lipo", "xcodebuild"):
            self.tool(tool, 'touch "$TEST_ROOT/packaged"; exit 96')

    def tool(self, name, body):
        path = self.bin / name
        path.write_text("#!/bin/sh\nset -e\n" + body + "\n")
        path.chmod(0o755)

    def assert_stopped(self, script, status, **options):
        env = dict(os.environ, PATH=str(self.bin) + os.pathsep + os.environ["PATH"],
                   TEST_ROOT=str(self.root), **options)
        result = subprocess.run(["bash", str(self.root / script)], env=env,
                                text=True, capture_output=True)
        self.assertEqual(result.returncode, status, result.stderr)
        self.assertFalse((self.root / "packaged").exists())
        self.assertNotIn("done:", result.stdout)

    def test_core_rejects_cached_archive_after_cargo_failure(self):
        cached = self.root / "target/aarch64-apple-ios/release/libxdremux_core.a"
        cached.parent.mkdir(parents=True)
        cached.touch()
        self.assert_stopped(IMAGE, 42, XDREMUX_APPLE_SLICES="ios", XDREMUX_APPLE_HEVC="vt")

    def test_x265_stages_headers_and_never_merges_after_cargo_failure(self):
        vendor = self.root / "xdremux/rust/vendor/x265"
        (vendor / "source").mkdir(parents=True)
        (vendor / "source/x265.h").write_text("header")
        self.tool("cmake", """
if [ "$1" = -S ]; then
  mkdir -p "$4"
  echo config > "$4/x265_config.h"
fi""")
        self.assert_stopped(IMAGE, 42, XDREMUX_APPLE_SLICES="ios", XDREMUX_APPLE_HEVC="vt+x265")
        self.assertEqual((vendor / "include/x265.h").read_text(), "header")
        self.assertEqual((vendor / "include/x265_config.h").read_text(), "config\n")

    def test_x265_configure_and_build_failures_stop_before_cargo(self):
        for stage in ("-S", "--build"):
            with self.subTest(stage=stage):
                self.tool("cmake", f'if [ "$1" = "{stage}" ]; then exit 43; fi')
                self.assert_stopped(IMAGE, 43, XDREMUX_APPLE_SLICES="ios",
                                    XDREMUX_APPLE_HEVC="vt+x265")

    def test_transfer_rejects_cached_dylib_after_cargo_failure(self):
        for platform, triple in (("ios", "aarch64-apple-ios"),
                                 ("macos", "aarch64-apple-darwin")):
            with self.subTest(platform=platform):
                cached = (self.root / "crates/xdremux-transfer-ffi/target" / triple
                          / "release/libxdremux_transfer.dylib")
                cached.parent.mkdir(parents=True)
                cached.touch()
                self.assert_stopped(TRANSFER, 42, XDREMUX_TRANSFER_SLICES=platform)


if __name__ == "__main__":
    unittest.main()
