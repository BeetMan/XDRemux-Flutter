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

    def test_neutralize_exact_name_only(self):
        name = "local.hdr.linear.mask"
        payload = name.encode()
        manifest = [{"name": "src." + name, "length": 1, "offset": 2},
                    {"name": name, "length": 1, "offset": 1}]
        tail = payload + json.dumps(manifest).encode() + b"\x00jxrs"
        updated = oppo_tail.neutralize(tail, [name])
        manifest[1]["name"] = "xocal.hdr.linear.mask"
        self.assertEqual(updated, payload + json.dumps(manifest).encode() + b"\x00jxrs")
        with self.assertRaisesRegex(SystemExit, "entry not found"):
            oppo_tail.neutralize(updated, [name])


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

    def render(self, *options, samples=None, extra_results=None):
        manifest = {
            "mediaRoot": str(self.root), "outputRoot": str(self.root),
            "samples": samples or [self.sample], "recipes": {"apple-heic": self.recipe},
        }
        self.manifest.write_text(json.dumps(manifest), encoding="utf-8")
        results = {"x::source": {"success": True, "readback": {"items": {"hvc1": 1}}},
                   "x::apple-heic": self.result}
        results.update(extra_results or {})
        if "--reuse" in options:
            work = self.root / "batch"
            jobs, _ = run_lab.build_jobs(run_lab.load_manifest(self.manifest), work, set())
            (work / "jobs.json").write_text(json.dumps({"jobs": jobs}), encoding="utf-8")
            saved = [{"id": key, **result} for key, result in results.items()]
            (work / "rust-results.json").write_text(json.dumps({"results": saved}), encoding="utf-8")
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
        report = (self.root / "batch" / "report.md").read_text(encoding="utf-8")
        self.assertIn("x_apple-heic.heic", report)
        self.assertIn("像素校验", report)

    def test_pixel_paths_preserve_drive_letters_and_separators(self):
        samples = [r"C:\media\镜像 文件.heic", r"D:\two;files\other.heic", "/tmp/a:b.heic"]
        with patch.object(run_lab, "run") as command, contextlib.redirect_stdout(io.StringIO()):
            command.return_value.stdout = command.return_value.stderr = ""
            run_lab.pixel_stage(samples, self.root, False)
        env = command.call_args.kwargs["env"]
        self.assertEqual(json.loads(env["XDREMUX_HDR_PIXEL_SAMPLES_JSON"]), samples)

    def test_pixel_stage_uses_inspected_heic_sources_only(self):
        jpeg = self.root / "photo.jpg"
        jpeg.touch()
        (self.root / "batch" / "jpeg").mkdir()
        (self.root / "batch" / "jpeg" / "photo_apple-heic.heic").touch()
        sample = {"id": "jpeg", "path": jpeg.name, "recipes": ["apple-heic"]}
        extras = {"jpeg::source": {"success": True, "readback": {"hdrJpegValid": True}},
                  "jpeg::apple-heic": self.result}
        for kind in ("hvc1", "hev1"):
            extras["x::source"] = {"success": True, "readback": {"items": {kind: 1}}}
            with self.subTest(kind=kind), patch.object(run_lab, "pixel_stage", return_value=(True, None)) as stage:
                self.assertEqual(self.render("--no-android", "--no-macos",
                                             samples=[self.sample, sample], extra_results=extras), 0)
                stage.assert_called_once_with([str(self.source)], self.root / "batch", False)

    def test_full_mode_requires_cached_source_decodes_but_not_source_gainmaps(self):
        opts = ["--no-macos", "--no-pixels", "--reuse", "--reuse-android"]
        entries = [{"path": str(self.output), "gainMap": {"present": False}}]
        report = self.root / "batch" / "android-report.json"
        report.write_text(json.dumps({"files": entries}), encoding="utf-8")
        self.assertEqual(self.render(*opts), 0)
        self.assertEqual(self.render(*opts, "--mode", "full"), 1)
        self.assertEqual(self.render(*opts, "--android-include-sources"), 1)
        for source, expected in [({"error": "timeout"}, 1), ({"decodeError": "bad source"}, 1),
                                 ({"gainMap": {"present": False}}, 0)]:
            files = [*entries, {"path": str(self.source), **source}]
            report.write_text(json.dumps({"files": files}), encoding="utf-8")
            self.assertEqual(self.render(*opts, "--mode", "full"), expected)

    def test_renamed_oppo_recipe_requires_android_gainmap(self):
        entry = {"path": str(self.output), "gainMap": {"present": False}}
        report = {"files": [entry]}
        with patch.object(run_lab, "android_probe", return_value=({entry["path"]: entry}, report)):
            for config, expected in [({}, 1), ({"outputMode": "oppo", "oppoCompatibility": "tail"}, 1),
                                     ({"oppoCompatibility": "off"}, 0), ({"outputMode": "apple"}, 0)]:
                self.recipe = config
                self.assertEqual(self.render("--no-macos", "--no-pixels"), expected)
        self.assertTrue(run_lab.android_gainmap_expected({"outputMode": "apple", "outputContainer": "jpg"}))

    def test_source_decode_errors_fail_without_android(self):
        with patch.object(run_lab, "macos_probe", return_value=({
            str(self.output): {"coreImage": {"contentHeadroom": 2}},
            str(self.source): {"coreImageError": "unreadable"},
        }, "macOS")):
            self.assertEqual(self.render("--no-android", "--no-pixels"), 1)
        self.assertEqual(self.render("--no-android", "--no-macos", "--no-pixels",
                                     extra_results={"x::source": {"readback": {"error": "missing"}}}), 1)

    def test_unavailable_probe_is_not_a_pass(self):
        with patch.object(run_lab, "android_probe", return_value=None):
            self.assertEqual(self.render("--no-macos", "--no-pixels"), 1)
        with patch.object(run_lab, "macos_probe", return_value=({}, "macOS")):
            self.assertEqual(self.render("--no-android", "--no-pixels"), 1)


if __name__ == "__main__":
    unittest.main()
