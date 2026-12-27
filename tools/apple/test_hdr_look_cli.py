"""Static HDR Look CLI. Uses copies of camera originals in an isolated directory."""

import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[2]
CLI = ROOT / "apps/apple/Packages/XDRemuxKit/.build/release/xdremux"
MEDIA = os.environ.get("XDREMUX_MEDIA_ROOT")


@unittest.skipUnless(CLI.is_file(), "requires the macOS release CLI")
class HDRLook(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory(prefix="hdr look ")
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name)
        self.src = self.root / "原片"
        self.src.mkdir()

    def invoke(self, *args, adapter=True):
        env = os.environ.copy()
        if not adapter:
            env["XDREMUX_TEXTURE_ADAPTER"] = str(self.root / "missing-adapter")
        return subprocess.run([CLI, "hdr-look", *args], cwd=self.root, env=env,
                              text=True, capture_output=True)

    def report(self, *args, code=0, adapter=True):
        p = self.invoke(*args, "--json", adapter=adapter)
        self.assertEqual(p.returncode, code, (p.stderr, p.stdout))
        data = json.loads(p.stdout)
        self.assertEqual(data["command"], "hdr-look")
        self.assertEqual(data["schema_version"], 2)
        rows = data["items" if "--dry-run" in args else "results"]
        self.assertEqual(data["failures"], sum(row["status"] == "failed" for row in rows))
        return data

    def test_invalid_inputs_and_disabled_modes(self):
        src = self.src / "a.heic"
        src.write_bytes(b"broken")
        args = [src, "-o", "out"]
        self.assertEqual(self.invoke(*args, "--no-de-ltm", "--no-hdr-upconvert").returncode, 2)
        self.assertIn("HEIC", self.report(*args, code=1)["results"][0]["error"])
        self.assertNotEqual(self.invoke(*args, "--motion-format", "pvt").returncode, 0)
        mov = self.src / "a.MOV"
        mov.write_bytes(b"MOV")
        self.assertNotEqual(self.invoke(mov, "-o", "out").returncode, 0)
        self.assertFalse((self.root / "out").exists())
        self.assertEqual(src.read_bytes(), b"broken")

    def test_recursion_exclusions_and_collisions(self):
        for folder in ["A", "B", ".hidden", "live.PVT", "HDR-Look-previous", "nested.hdr-look", "out"]:
            directory = self.src / folder
            directory.mkdir()
            (directory / "same.HEIC").write_bytes(b"broken")
        (self.src / "old.hdr-look.heic").write_bytes(b"previous")
        (self.src / "alias.HEIC").symlink_to(self.src / "A/same.HEIC")
        args = [self.src, self.src / "A/same.HEIC", "-r", "--dry-run", "-o", self.src / "out"]
        plan = self.report(*args, code=1)
        self.assertEqual(plan["failures"], 2)
        self.assertEqual(len({row["output"] for row in plan["items"]}), 2)
        self.assertTrue(all(row["output"].endswith(".hdr-look.heic") for row in plan["items"]))
        self.assertNotEqual(self.invoke(self.src / "live.PVT/same.HEIC").returncode, 0)
        self.assertNotEqual(self.invoke(self.src, "-o", self.src / "live.PVT").returncode, 0)

    @unittest.skipUnless(MEDIA, "requires XDREMUX_MEDIA_ROOT")
    def test_preservation_plan_partial_success_and_output_protection(self):
        original = Path(MEDIA) / "sources/iphone-outdoor-live/IMG_3675/IMG_3675.HEIC"
        data = original.read_bytes()
        for folder in ["A", "B"]:
            directory = self.src / folder
            directory.mkdir()
            (directory / "same.HEIC").write_bytes(data)
        plan = self.report(self.src, "-r", "--dry-run", adapter=False)
        self.assertTrue(plan["de_ltm"] and plan["hdr_upconvert"])
        self.assertEqual(len(plan["items"]), 2)
        self.assertTrue(Path(plan["output_dir"]).name.startswith("HDR-Look-"))
        self.assertFalse(Path(plan["output_dir"]).exists())
        (self.src / "broken.heic").write_bytes(b"broken")
        args = [self.src, "-r", "-o", "out", "--no-de-ltm", "--hdr-upconvert"]
        first = self.report(*args, code=1, adapter=False)
        self.assertEqual(first["failures"], 1)
        results = [Path(r["output"]) for r in first["results"] if r["status"] == "success"]
        self.assertEqual(len(results), 2)
        self.assertEqual(set((self.root / "out").iterdir()), set(results))
        self.assertTrue(all(p.read_bytes() == data for p in results))
        results[0].write_bytes(b"KEEP")
        again = self.report(*args, code=1, adapter=False)
        self.assertEqual(again["failures"], 3)
        self.assertEqual(results[0].read_bytes(), b"KEEP")
        self.assertEqual(results[1].read_bytes(), data)
        self.assertTrue(all(p.read_bytes() == data for p in self.src.glob("*/same.HEIC")))

    @unittest.skipUnless(MEDIA, "requires XDREMUX_MEDIA_ROOT")
    def test_missing_styles_and_adapter_are_explicit(self):
        root = Path(MEDIA) / "sources/iphone-18-pro-live/IMG_3265"
        edited = shutil.copyfile(root / "IMG_E3265.heic", self.src / "edited.heic")
        original = shutil.copyfile(root / "IMG_3265.HEIC", self.src / "original.heic")
        results = self.report(edited, original, "-o", "out", adapter=False, code=1)["results"]
        self.assertIn("Styles metadata", results[0]["error"])
        self.assertIn("adapter", results[1]["error"])
        self.assertFalse((self.root / "out").exists())

    @unittest.skipUnless(MEDIA, "requires XDREMUX_MEDIA_ROOT, Apple Silicon and macOS 27+")
    def test_portrait_render_and_iso_roundtrip(self):
        photo = Path(MEDIA) / "sources/iphone-live-3715/IMG_3715.HEIC"
        src = shutil.copyfile(photo, self.src / photo.name)
        original = src.read_bytes()
        result = self.report(src, "-o", "render", "--no-hdr-upconvert")["results"][0]
        self.assertEqual(result["mode"], "de-ltm")
        gain = result["gain_map"]
        self.assertEqual((gain["format"], gain["channels"]), ("iso", 3))
        self.assertGreater(gain["headroom"], 1)
        self.assertLessEqual(gain["headroom"], 1000 / 203 + 0.001)
        rendered = Path(result["output"])
        self.assertEqual(list(rendered.parent.iterdir()), [rendered])
        self.assertNotEqual(rendered.read_bytes(), original)
        self.assertEqual(src.read_bytes(), original)
        preserved = self.report(rendered, "--no-de-ltm", "-o", "copy", adapter=False)
        self.assertEqual(Path(preserved["results"][0]["output"]).read_bytes(), rendered.read_bytes())


if __name__ == "__main__":
    unittest.main()
