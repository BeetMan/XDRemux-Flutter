"""Still and Live Photo HDR Look CLI. Uses copies of camera originals in an isolated directory."""

import json
import os
from pathlib import Path
import plistlib
import shutil
import signal
import subprocess
import tempfile
import time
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
        self.assertNotEqual(self.invoke(*args, "--motion-format", "jpeg").returncode, 0)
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
        # Foundation and tempfile may spell the same macOS directory /var or /private/var.
        self.assertCountEqual((p.resolve() for p in (self.root / "out").iterdir()),
                              (p.resolve() for p in results))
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

    def live_pair(self, name="IMG_3675", directory=None):
        folder = "iphone-live-3715" if name == "IMG_3715" else f"iphone-outdoor-live/{name}"
        source = Path(MEDIA) / "sources" / folder
        target = directory or self.src
        movie = name + (".mov" if name == "IMG_3715" else ".MOV")
        return tuple(shutil.copyfile(source / file, target / file) for file in (name + ".HEIC", movie))

    @unittest.skipUnless(MEDIA, "requires XDREMUX_MEDIA_ROOT")
    def test_photos_editing_note_once_per_live_batch(self):
        photo, movie = self.live_pair()
        self.live_pair("IMG_3715")
        args = ["--dry-run", "-o", "out"]
        note = "In Photos on Mac"
        batch = self.invoke(self.src, *args, adapter=False)
        self.assertEqual(batch.returncode, 0, batch.stderr)
        self.assertEqual(len(json.loads(batch.stdout)["items"]), 2)
        self.assertNotIn(note, batch.stdout)
        self.assertEqual(batch.stderr.count(note), 1)
        self.assertIn("HDR playback", batch.stderr)

        still = self.invoke(photo, "--still-only", *args, adapter=False)
        self.assertEqual(still.returncode, 0, still.stderr)
        self.assertNotIn(note, still.stderr)
        movie.write_bytes(b"broken")
        failed = self.invoke(photo, *args, adapter=False)
        self.assertEqual(failed.returncode, 1)
        self.assertNotIn(note, failed.stderr)
        mixed = self.invoke(self.src, "--json", "--motion-format", "pvt", *args, adapter=False)
        self.assertEqual(mixed.returncode, 1)
        self.assertEqual(json.loads(mixed.stdout)["failures"], 1)
        self.assertEqual(mixed.stderr.count(note), 1)

    @unittest.skipUnless(MEDIA, "requires XDREMUX_MEDIA_ROOT")
    def test_pair_discovery_renames_and_mixed_batch(self):
        sub = self.src / "Live"
        sub.mkdir()
        photo, movie = self.live_pair(directory=sub)
        still = shutil.copyfile(photo, self.src / "still.heif")
        args = ["--dry-run", "-o", "out"]
        for roots in ([photo], [movie], [movie, photo], [sub, photo, movie]):
            plan = self.report(*roots, *args, adapter=False)
            self.assertEqual(len(plan["items"]), 1)
            item = plan["items"][0]
            self.assertEqual((item["motion_format"], item["video"]["frames"]), ("pair", 19))
            self.assertEqual(Path(item["output_video"]).name, "IMG_3675.hdr-look.mov")
        batch = self.report(self.src, "-r", "--motion-format", "pvt", *args, adapter=False)
        pair, single = batch["items"]
        self.assertEqual(Path(single["input"]).resolve(), still.resolve())
        self.assertNotIn("input_video", single)
        self.assertTrue(single["output"].endswith(".hdr-look.heic"))
        self.assertTrue(pair["output"].endswith(".hdr-look.pvt"))
        for key in ("output_still", "output_video", "output_metadata"):
            self.assertEqual(Path(pair[key]).parent, Path(pair["output"]))
        only = self.report(photo, "--still-only", *args, adapter=False)
        self.assertNotIn("input_video", only["items"][0])
        kept = self.report(photo, "--still-only", "--no-de-ltm", "-o", "kept", adapter=False)
        target = Path(kept["results"][0]["output"])
        self.assertEqual(list(target.parent.iterdir()), [target])
        self.assertTrue(target.read_bytes() == photo.read_bytes())
        moved = movie.rename(sub / "renamed.MoV")
        renamed = self.report(photo, moved, *args, adapter=False)
        self.assertEqual(Path(renamed["items"][0]["input_video"]).resolve(), moved.resolve())
        self.assertFalse((self.root / "out").exists())

    @unittest.skipUnless(MEDIA, "requires XDREMUX_MEDIA_ROOT")
    def test_ambiguous_or_mismatched_pairs_never_become_stills(self):
        photo, movie = self.live_pair()
        alias = shutil.copyfile(photo, photo.with_suffix(".heif"))
        p = self.invoke(self.src, "-o", "out", "--no-de-ltm")
        self.assertIn("Ambiguous", p.stderr)
        alias.unlink()
        original = movie.read_bytes()
        other = Path(MEDIA) / "sources/iphone-live-3715/IMG_3715.mov"
        shutil.copyfile(other, movie)
        bad = self.report(photo, movie, "-o", "out", "--dry-run", code=1, adapter=False)
        self.assertIn("identifiers do not match", bad["items"][0]["error"])
        wrong = movie.rename(self.src / "other.mov")
        p = self.invoke(photo, wrong, "-o", "out", "--no-de-ltm")
        self.assertNotEqual(p.returncode, 0)
        self.assertIn("content identifier", p.stderr)
        for tag, expected in [(b"video-map.smart-style-linear-thumbnail", "LinearThumbnail"),
                              (b"com.apple.quicktime.smartstyle-info", "smartstyle-info")]:
            self.assertIn(tag, original)
            movie.write_bytes(original.replace(tag, tag[:-1] + b"x"))
            bad = self.report(photo, "--dry-run", "-o", "out", code=1, adapter=False)
            self.assertIn(expected, bad["items"][0]["error"])
        self.assertFalse((self.root / "out").exists())

    @unittest.skipUnless(MEDIA, "requires XDREMUX_MEDIA_ROOT")
    def test_missing_video_adapter_and_partial_destination(self):
        photo, movie = self.live_pair()
        inputs = (photo.read_bytes(), movie.read_bytes())
        args = [photo, movie, "--no-de-ltm", "-o", "out"]
        bad = self.report(*args, code=1, adapter=False)
        self.assertIn("adapter", bad["results"][0]["error"])
        out = self.root / "out"
        self.assertFalse(out.exists())
        out.mkdir()
        for suffix in ("mov", "heic", "pvt"):
            existing = out / f"IMG_3675.hdr-look.{suffix}"
            if suffix == "pvt":
                existing.mkdir()
                target = existing / "metadata.plist"
            else:
                target = existing
            target.write_bytes(b"KEEP")
            fmt = "pvt" if suffix == "pvt" else "pair"
            error = self.report(*args, "--motion-format", fmt, code=1, adapter=False)["results"][0]["error"]
            self.assertIn("refusing to replace", error)
            self.assertEqual(list(out.iterdir()), [existing])
            self.assertEqual(target.read_bytes(), b"KEEP")
            target.unlink()
        self.assertTrue(inputs == (photo.read_bytes(), movie.read_bytes()))

    @unittest.skipUnless(MEDIA, "requires XDREMUX_MEDIA_ROOT, Apple Silicon and macOS 27+")
    def test_interrupt_during_live_render_discards_staging(self):
        photo, movie = self.live_pair()
        tmp = self.root / "scratch"
        tmp.mkdir()
        args = [CLI, "hdr-look", photo, movie, "--no-de-ltm", "--json", "-o", "out"]
        with subprocess.Popen(args, cwd=self.root, text=True, env=dict(os.environ, TMPDIR=str(tmp)),
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE) as job:
            deadline = time.monotonic() + 20
            while job.poll() is None and time.monotonic() < deadline:
                if any(tmp.glob("xdremux_tex_hdr_live_*/sdr-0.f16")):
                    job.send_signal(signal.SIGINT)
                    break
                time.sleep(0.02)
            stdout, stderr = job.communicate(timeout=30)
        self.assertEqual(job.returncode, 130, (stderr, stdout))
        result = json.loads(stdout)
        self.assertTrue(result["cancelled"])
        self.assertEqual(result["results"][0]["status"], "cancelled")
        self.assertFalse((self.root / "out").exists())
        self.assertFalse(list(tmp.glob("xdremux_tex_*")))

    @unittest.skipUnless(MEDIA, "requires XDREMUX_MEDIA_ROOT, Apple Silicon and macOS 27+")
    def test_live_de_ltm_pair_and_native_pvt(self):
        for name, fmt, count, anchor, us in [("IMG_3715", "pair", 45, 41, 1500000),
                                            ("IMG_3675", "pvt", 19, 9, 300000)]:
            with self.subTest(name=name):
                photo, movie = self.live_pair(name)
                originals = (photo.read_bytes(), movie.read_bytes())
                args = [photo, movie, "--motion-format", fmt, "-o", fmt]
                if fmt == "pvt":
                    args.extend(["--no-de-ltm", "--hdr-upconvert"])
                row = self.report(*args)["results"][0]
                video = row["video"]
                self.assertEqual((video["frames"], video["still_anchor_frame"], video["still_time_us"]),
                                 (count, anchor, us))
                self.assertEqual((video["codec"], video["transfer"]), ("hevc-main10", "hlg"))
                self.assertTrue(originals == (photo.read_bytes(), movie.read_bytes()))
                still, motion = Path(row["output_still"]), Path(row["output_video"])
                self.assertEqual(motion.stat().st_size, row["video_bytes"])
                if fmt == "pvt":
                    self.assertTrue(video["still_gain_calibrated"])
                    self.assertTrue(still.read_bytes() == originals[0])
                    plist = Path(row["output_metadata"])
                    self.assertEqual(plistlib.loads(plist.read_bytes())["PFVideoComplementMetadataVersionKey"], "1")
                    self.assertEqual(set(Path(row["output"]).iterdir()), {still, motion, plist})
                else:
                    self.assertEqual(row["gain_map"]["channels"], 3)
                    self.assertEqual(set(still.parent.iterdir()), {still, motion})
                if shutil.which("ffprobe"):
                    self.check_live_video(movie, motion, count)

    @unittest.skipUnless(MEDIA, "requires XDREMUX_MEDIA_ROOT, Apple Silicon and macOS 27+")
    def test_camera_edit_and_sparse_exposure_tracks(self):
        # 0283 has a hidden leading sample and a 23-tick final frame.
        # 3673 keeps capturing primary frames as the two auxiliary tracks slow down.
        cases = [("iphone-18-pro-live", "IMG_0283", 54, 32, True),
                 ("iphone-outdoor-live", "IMG_3673", 44, 32, False)]
        for folder, name, frames, keys, gap in cases:
            with self.subTest(name=name):
                root = Path(MEDIA) / "sources" / folder / name
                photo = shutil.copyfile(root / f"{name}.HEIC", self.src / f"{name}.HEIC")
                movie = shutil.copyfile(root / f"{name}.MOV", self.src / f"{name}.MOV")
                row = self.report(photo, "-o", "out")["results"][0]
                video = row["video"]
                self.assertEqual((video["frames"], video["thumbnail_keyframes"]), (frames, keys))
                self.assertEqual(video["still_board_inserted"], gap)
                if shutil.which("ffprobe"):
                    self.check_live_video(movie, Path(row["output_video"]), frames)

    @unittest.skipUnless(MEDIA, "requires XDREMUX_MEDIA_ROOT, Apple Silicon and macOS 27+")
    def test_photographic_style_reversal(self):
        root = Path(MEDIA) / "sources/cast-study2/IMG_3716"
        photo = shutil.copyfile(root / "IMG_3716.HEIC", self.src / "IMG_3716.HEIC")
        movie = shutil.copyfile(root / "IMG_3716.MOV", self.src / "IMG_3716.MOV")
        row = self.report(photo, movie, "-o", "styled")["results"][0]
        self.assertFalse(row["video"]["style_bypassed"])
        self.assertTrue(row["video"]["native_reversal"])
        self.assertEqual(row["video"]["thumbnail_keyframes"], 71)
        if shutil.which("ffprobe"):
            self.check_live_video(movie, Path(row["output_video"]), 71)

    def check_live_video(self, source, rendered, count):
        def probe(path, fields, *args):
            return json.loads(subprocess.check_output(
                ["ffprobe", "-v", "error", *args, "-show_entries", fields, "-of", "json", path]))

        fields = ("stream=index,codec_tag_string,profile,width,height,time_base,duration_ts,pix_fmt,"
                  "color_transfer,color_primaries,color_space:stream_side_data=displaymatrix"
                  ":format_tags=com.apple.quicktime.content.identifier")
        before, after = [probe(p, fields) for p in (source, rendered)]
        self.assertEqual(before["format"]["tags"], after["format"]["tags"])
        self.assertEqual(before["streams"][1:], after["streams"][1:])
        src, dst = before["streams"][0], after["streams"][0]
        for key in ("width", "height", "time_base", "duration_ts"):
            self.assertEqual(src[key], dst[key])

        def orientation(track):
            return [d["displaymatrix"] for d in track.get("side_data_list", []) if "displaymatrix" in d]

        self.assertEqual(orientation(src), orientation(dst))
        self.assertEqual((dst["codec_tag_string"], dst["profile"], dst["pix_fmt"]),
                         ("hvc1", "Main 10", "yuv420p10le"))
        self.assertEqual((dst["color_primaries"], dst["color_transfer"], dst["color_space"]),
                         ("bt2020", "arib-std-b67", "bt2020nc"))

        def timeline(path):
            return [f["pts"] for f in probe(path, "frame=pts", "-select_streams", "v:0")["frames"]]

        pts = timeline(rendered)
        self.assertEqual(len(pts), count)
        self.assertEqual(pts, timeline(source))

        def companions(path):
            # Demux order between tracks can vary with HEVC reordering.
            data = path.read_bytes()
            tracks = {}
            for pkt in probe(path, "packet=stream_index,pts,dts,duration,pos,size")["packets"]:
                stream = pkt["stream_index"]
                if stream != 0:
                    start, size = int(pkt["pos"]), int(pkt["size"])
                    tracks.setdefault(stream, []).append((pkt, data[start:start + size]))
            return tracks

        original, result = companions(source), companions(rendered)
        self.assertEqual(original.keys(), result.keys())
        for stream, packets in original.items():
            self.assertTrue(packets == result[stream], f"companion track {stream} changed")


if __name__ == "__main__":
    unittest.main()
