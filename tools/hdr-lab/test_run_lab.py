"""Regression checks for lab verdicts that need no phone, codec or personal photos."""

import contextlib
import io
import json
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

import oppo_tail
import run_lab


class TailTests(unittest.TestCase):
    def test_tail_stops_before_video(self):
        primary = b"\0\0\0\x0cmdatQTI "
        tail = b"\0\0\0\x08QTI \0\0\0\x08data"
        video = b"\0\0\0\x0cmpvdftyp"
        self.assertEqual(oppo_tail.qti_tail(primary + tail + video), (len(primary), tail))


class OrientationTests(unittest.TestCase):
    def test_container_order_precedes_exif(self):
        mirror, turn = ["imir", 1], ["irot", 1]
        source = {"exifOrientation": 2, "containerTransforms": [mirror, turn]}
        self.assertEqual(run_lab.effective_transform(source),
                         run_lab.effective_transform({"exifOrientation": 5}))
        source["containerTransforms"].reverse()
        self.assertEqual(run_lab.effective_transform(source),
                         run_lab.effective_transform({"exifOrientation": 7}))

    def test_vertical_mirror_and_display_dimensions(self):
        source = {"containerTransforms": [["imir", 0], ["irot", 0]],
                  "details": {"width": 300, "height": 200}}
        self.assertEqual(run_lab.effective_transform(source),
                         run_lab.effective_transform({"exifOrientation": 4}))
        source["containerTransforms"].append(["irot", 1])
        self.assertEqual(run_lab.display_size(source), (200, 300))


class ReportTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name).resolve()
        self.manifest = self.root / "manifest.json"
        self.source = self.root / "x.heic"
        self.source.touch()
        self.sample = {"id": "x", "path": "x.heic", "recipes": ["apple-heic"]}
        self.recipe = {"outputMode": "apple"}
        self.output = self.root / "batch" / "x" / "x_apple-heic.heic"
        self.output.parent.mkdir(parents=True)
        self.output.touch()
        structure = {"valid": True, "width": 32, "height": 32, "columns": 1, "rows": 1, "channelCount": 3}
        self.result = {"success": True, "readback": {"gainMapStructure": structure}}

    def render(self, *options):
        self.manifest.write_text(json.dumps({
            "mediaRoot": str(self.root), "outputRoot": str(self.root),
            "samples": [self.sample], "recipes": {"apple-heic": self.recipe},
        }))
        results = {"x::source": {"success": True, "readback": {}}, "x::apple-heic": self.result}
        args = ["run_lab", "--manifest", str(self.manifest), "--run-id", "batch", *options]
        with patch.object(sys, "argv", args), contextlib.redirect_stdout(io.StringIO()):
            with patch.object(run_lab, "run_rust", return_value=results):
                return run_lab.main()

    def test_negative_requires_matching_rejection_and_no_output(self):
        self.sample.update(expectFailure=True, expectError="styles linkage")
        self.result = {"success": False, "pipeline": {"errorMessage": "styles linkage"}}
        options = ["--no-macos", "--no-android", "--no-pixels"]
        self.assertEqual(self.render(*options), 1)
        self.output.unlink()
        self.assertEqual(self.render(*options), 0)
        self.result["pipeline"]["errorMessage"] = "unreadable input"
        self.assertEqual(self.render(*options), 1)
        self.source.unlink()
        self.assertEqual(self.render(*options), 1)

    def test_invalid_heic_fails_but_lhdr_graph_with_rgb_pixi_is_readable(self):
        options = ["--no-macos", "--no-android", "--no-pixels"]
        self.result["readback"] = {"gainMapStructure": {"valid": False}}
        self.assertEqual(self.render(*options), 1)
        self.result["readback"]["gainMapGraphValid"] = True
        self.assertEqual(self.render(*options), 0)

    def test_pixel_failure_propagates_without_losing_report(self):
        with patch.object(run_lab, "pixel_stage", return_value=(False, None)):
            self.assertEqual(self.render("--no-android", "--no-macos"), 1)
        report = (self.root / "batch" / "report.md").read_text()
        self.assertIn("x_apple-heic.heic", report)
        self.assertIn("像素校验", report)

    def test_unavailable_probe_is_not_a_pass(self):
        with patch.object(run_lab, "android_probe", return_value=None):
            self.assertEqual(self.render("--no-macos", "--no-pixels"), 1)
        with patch.object(run_lab, "macos_probe", return_value=({}, "macOS")):
            self.assertEqual(self.render("--no-android", "--no-pixels"), 1)


if __name__ == "__main__":
    unittest.main()
