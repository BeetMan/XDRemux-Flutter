"""Check build failures and the symbols packaged in the transfer XCFramework."""

import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[2]
IMAGE = "xdremux/rust/build_apple.sh"
TRANSFER = "tools/apple/build_transfer_xcframework.sh"
FRAMEWORK = ROOT / "apps/apple/Frameworks/XDRemuxTransferCore.xcframework"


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
        self.libheif_script('mkdir -p "$1/$2-$3/licenses/libheif"')

    def libheif_script(self, body):
        path = self.root / "tools/native/build-libheif-apple.sh"
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text("#!/bin/sh\nset -e\n" + body + "\n")
        path.chmod(0o755)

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

    def test_libheif_build_failure_stops_before_cargo(self):
        self.libheif_script("exit 44")
        self.assert_stopped(IMAGE, 44, XDREMUX_APPLE_SLICES="ios", XDREMUX_APPLE_HEVC="vt")

    def test_transfer_rejects_cached_dylib_after_cargo_failure(self):
        for platform, triple in (("ios", "aarch64-apple-ios"),
                                 ("macos", "aarch64-apple-darwin")):
            with self.subTest(platform=platform):
                cached = (self.root / "crates/xdremux-transfer-ffi/target" / triple
                          / "release/libxdremux_transfer.dylib")
                cached.parent.mkdir(parents=True)
                cached.touch()
                self.assert_stopped(TRANSFER, 42, XDREMUX_TRANSFER_SLICES=platform)


@unittest.skipUnless(FRAMEWORK.is_dir(), "requires the Apple transfer XCFramework")
class TransferSymbolsTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        info = plistlib.loads((FRAMEWORK / "Info.plist").read_bytes())
        cls.slices = []
        for lib in info["AvailableLibraries"]:
            root = FRAMEWORK / lib["LibraryIdentifier"]
            framework = root / lib["LibraryPath"]
            symbols = root / lib["DebugSymbolsPath"] / (framework.name + ".dSYM")
            cls.slices.append((framework, symbols))

    def check_symbols(self, framework, symbols):
        return subprocess.run([ROOT / "tools/apple/check_transfer_dsym.sh", framework, symbols],
                              capture_output=True, text=True)

    def test_packaged_symbols_match_each_slice(self):
        for framework, symbols in self.slices:
            with self.subTest(slice=framework.parent.name):
                result = self.check_symbols(framework, symbols)
                self.assertEqual(result.returncode, 0, result.stderr)

    def test_missing_empty_and_wrong_symbols_are_rejected(self):
        framework, _ = self.slices[0]
        with tempfile.TemporaryDirectory() as tmp:
            empty = Path(tmp) / (framework.name + ".dSYM")
            result = self.check_symbols(framework, empty)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("missing", result.stderr)
            # The stripped binary still has its UUID, but has lost its debug map.
            subprocess.run(["xcrun", "dsymutil", framework / framework.stem, "-o", empty],
                           check=True, capture_output=True)
            result = self.check_symbols(framework, empty)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("lacks source lines", result.stderr)
        if len(self.slices) > 1:
            result = self.check_symbols(framework, self.slices[1][1])
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("UUID mismatch", result.stderr)


if __name__ == "__main__":
    unittest.main()
