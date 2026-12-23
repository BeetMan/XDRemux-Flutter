"""Exercise the release CLI against an isolated folder of originals."""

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
class Categorize(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory(prefix="organize cli ")
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name)
        self.src = self.root / "input"
        self.src.mkdir()

    def invoke(self, *args):
        return subprocess.run([CLI, "categorize", *args], cwd=self.root, text=True, capture_output=True)

    def report(self, *args, code=0):
        p = self.invoke(*args, "--json")
        self.assertEqual(p.returncode, code, (p.stderr, p.stdout))
        data = json.loads(p.stdout)
        self.assertEqual(data["command"], "categorize")
        self.assertEqual(data["schema_version"], 1)
        self.assertEqual(data["processed"], len(data["items"]))
        return data

    def test_preview_recursion_and_occupied_destination(self):
        (self.src / "a.jpg").write_bytes(b"Oplus_2048")
        (self.src / "notes").write_text("skip")
        for folder in ["nested", "bundle.PVT", ".hidden"]:
            (self.src / folder).mkdir()
            (self.src / folder / "a.jpg").write_bytes(b"Oplus_2048")
        (self.src / "alias.jpg").symlink_to(self.src / "a.jpg")
        args = ["input", "input/a.jpg", "-o", "input/output"]
        out = self.src / "output"
        shallow = self.report(*args, "--dry-run")
        self.assertEqual(shallow["dry_run"], 1)
        self.assertFalse(out.exists())
        first = Path(shallow["items"][0]["destination"])
        self.assertEqual(first.parts[-3:], ("静态照片", "夜景", "a.jpg"))
        first.parent.mkdir(parents=True)
        first.write_bytes(b"KEEP")
        preview = self.report(*args, "-r", "--dry-run")
        self.assertEqual(preview["dry_run"], 2)
        self.assertEqual(list(first.parent.iterdir()), [first])
        applied = self.report(*args, "--recursive")
        self.assertEqual(applied["copied"], 2)
        self.assertEqual(applied["failed"], 0)
        for plan, result in zip(preview["items"], applied["items"]):
            self.assertEqual(plan["destination"], result["destination"])
            self.assertEqual(Path(result["destination"]).read_bytes(), Path(result["source"]).read_bytes())
        self.assertEqual(first.read_bytes(), b"KEEP")
        copied = applied["items"][0]["destination"]
        self.assertEqual(self.report(copied, "-o", out)["duplicates"], 1)

    def test_output_alias_and_in_place_categories_are_excluded(self):
        (self.src / "a.jpg").write_bytes(b"source")
        (self.src / "Export").mkdir()
        (self.src / "Export/previous.jpg").write_bytes(b"KEEP")
        if (self.src / "export").exists():
            report = self.report("input", "-o", "input/export", "-r")
            self.assertEqual(report["copied"], 1)
        categories = ["静态照片", "实况照片", "Still Photos", "Live Photos"]
        for folder in categories:
            (self.src / folder).mkdir()
            (self.src / folder / "previous.jpg").write_bytes(b"KEEP")
        preview = self.report("input", "-o", "input", "-r", "--dry-run")
        for row in preview["items"]:
            source = Path(row["source"]).resolve().relative_to(self.src.resolve())
            self.assertNotIn(source.parts[0], categories)

    def test_multiple_spellings_of_in_place_root_are_scanned_once(self):
        if not (self.root / "INPUT").exists():
            self.skipTest("case-sensitive filesystem")
        (self.src / "a.jpg").write_bytes(b"source")
        (self.src / "Still Photos").mkdir()
        (self.src / "Still Photos/old.jpg").write_bytes(b"KEEP")
        preview = self.report("input", "INPUT", "-o", "Input", "-r", "--dry-run")
        self.assertEqual([Path(row["source"]).name for row in preview["items"]], ["a.jpg"])

    def test_unreadable_subdirectory_is_reported_without_losing_siblings(self):
        (self.src / "a.jpg").write_bytes(b"source")
        blocked = self.src / "unreadable"
        blocked.mkdir()
        self.addCleanup(blocked.chmod, 0o700)
        blocked.chmod(0)
        if os.access(blocked, os.R_OK):
            self.skipTest("process can read mode-000 directories")
        report = self.report("input", "-o", "out", "-r", code=1)
        self.assertEqual(report["copied"], 1)
        self.assertIn("unreadable", report["scan_errors"][0])
        self.assertEqual(Path(report["items"][0]["destination"]).read_bytes(), b"source")

    def test_failure_does_not_stop_other_folders(self):
        (self.src / "a.jpg").write_bytes(b"Oplus_2048")
        (self.src / "b.jpg").write_bytes(b"Oplus_16")
        still = self.root / "out/静态照片"
        still.mkdir(parents=True)
        (still / "夜景").write_bytes(b"KEEP")
        data = self.report("input", "-o", "out", code=1)
        self.assertEqual((data["failed"], data["copied"]), (1, 1))
        self.assertTrue(data["items"][0]["error"])
        self.assertEqual((still / "夜景").read_bytes(), b"KEEP")
        self.assertEqual((still / "人像/b.jpg").read_bytes(), b"Oplus_16")

    def test_invalid_and_bundle_inputs_do_not_write(self):
        bundle = self.src / "a.pvt"
        bundle.mkdir()
        member = bundle / "a.HEIC"
        member.write_bytes(b"original")
        for item in ["missing.jpg", "input", bundle, member]:
            self.assertNotEqual(self.invoke(item, "-o", "out", "-r").returncode, 0)
        self.assertFalse((self.root / "out").exists())
        good = self.src / "a.jpg"
        good.write_bytes(b"ok")
        self.assertNotEqual(self.invoke(good, "-o", bundle).returncode, 0)
        self.assertEqual(list(bundle.iterdir()), [member])
        self.assertEqual(member.read_bytes(), b"original")

    @unittest.skipUnless(MEDIA, "requires XDREMUX_MEDIA_ROOT")
    def test_explicit_image_picks_only_valid_sibling_and_shares_asset_id(self):
        live = Path(MEDIA) / "sources/iphone-18-pro-live/IMG_0004"
        for ext in [".HEIC", ".MOV"]:
            shutil.copyfile(live / ("IMG_0004" + ext), self.src / ("a" + ext))
        (self.src / "unrelated.jpg").write_bytes(b"other")
        occupied = self.root / "out/实况照片/a.mov"
        occupied.parent.mkdir(parents=True)
        occupied.write_bytes(b"KEEP")
        data = self.report("input/a.HEIC", "-o", "out")
        self.assertEqual(data["copied"], 2)
        image, video = data["items"]
        self.assertEqual(image["asset_id"], video["asset_id"])
        self.assertEqual([image["role"], video["role"]], ["primary-image", "paired-video"])
        for item in data["items"]:
            dest = Path(item["destination"])
            self.assertEqual(dest.stem, "a (2)")
            self.assertEqual(dest.read_bytes(), Path(item["source"]).read_bytes())
        self.assertEqual(occupied.read_bytes(), b"KEEP")


if __name__ == "__main__":
    unittest.main()
