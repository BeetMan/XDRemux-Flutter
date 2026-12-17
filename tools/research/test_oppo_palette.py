#!/usr/bin/env python3
"""Self-contained tests for the read-only OPPO Palette research tool."""
import json
import struct
import unittest
from unittest import mock

import oppo_palette as op


def make_filter(**overrides):
    values = dict(
        version=5.1, intensity=100, srcOrientation=90, srcMirror=0,
        softLightEnable=0, softLightType=0, filterEnable=1,
        filterType="qing_tou.bin", colorTemperature=4555.0,
        luxIndex=395.0, filterSaturation=1.0, isPalette=1,
        paletteAlgoUsed=1, portraitMaskUsed=0, filterTone=0,
        captureMode="common", avgLuma=0.0, brightLuma=0.0, darkLuma=0.0,
    )
    values.update(overrides)
    b = bytearray(228)
    struct.pack_into("<f", b, 0, values["version"])
    struct.pack_into("<6i", b, 4, values["intensity"], values["srcOrientation"],
                     values["srcMirror"], values["softLightEnable"],
                     values["softLightType"], values["filterEnable"])
    encoded = values["filterType"].encode("utf-8")
    if len(encoded) > 100:
        raise ValueError("filterType too long")
    b[28:28 + len(encoded)] = encoded
    struct.pack_into("<3f", b, 128, values["colorTemperature"],
                     values["luxIndex"], values["filterSaturation"])
    struct.pack_into("<4i", b, 140, values["isPalette"], values["paletteAlgoUsed"],
                     values["portraitMaskUsed"], values["filterTone"])
    encoded = values["captureMode"].encode("utf-8")
    if len(encoded) > 50:
        raise ValueError("captureMode too long")
    b[156:156 + len(encoded)] = encoded
    struct.pack_into("<3f", b, 216, values["avgLuma"], values["brightLuma"], values["darkLuma"])
    return bytes(b)


def make_tail(entries, tag="jxrs"):
    # entries is physical order [(name, bytes)]. Manifest is sorted by name.
    payload = bytearray()
    starts = {}
    for name, raw in entries:
        starts[name] = len(payload)
        payload.extend(raw)
    total = len(payload)
    manifest = []
    for name, raw in sorted(entries, key=lambda pair: pair[0]):
        manifest.append({"length": len(raw), "name": name,
                         "offset": total - starts[name], "version": 1})
    json_raw = json.dumps(manifest, separators=(",", ":")).encode("utf-8")
    footer_size = 1 + len(tag) + 4
    return bytes(payload) + json_raw + b"\x00" + tag.encode() + struct.pack("<I", len(json_raw) + footer_size)


def heic_header():
    return struct.pack(">I4s4sI4s4s", 24, b"ftyp", b"heic", 0, b"mif1", b"heic")


def jpeg_header():
    return b"\xff\xd8\xff\xe0\x00\x10JFIF\x00"


def dummy_jpeg(n=64):
    return jpeg_header() + b"\xaa" * max(0, n - len(jpeg_header()) - 2) + b"\xff\xd9"


def base_entries(with_palette=True, filter_bytes=None, extra=()):
    entries = [
        ("private.emptyspace", b"\x00\x00\x00\x00"),
        ("hdr.transform.data", b"\x33\x33\xb3\x3f" + b"\x00" * 4296),
    ]
    if with_palette:
        entries.append(("src.image", dummy_jpeg(120)))
    entries.append(("filter.info", filter_bytes if filter_bytes is not None else make_filter()))
    if with_palette:
        entries.extend([
            ("local.uhdr.gainmap.data", dummy_jpeg(96)),
            ("local.uhdr.gainmap.info", b"\x00\x00\x80\x3f" * 4 + b"\x00" * 64),
        ])
    else:
        # baseline has the same UHDR entries but no src.image/filter.info
        entries.extend([
            ("local.uhdr.gainmap.data", dummy_jpeg(96)),
            ("local.uhdr.gainmap.info", b"\x00\x00\x80\x3f" * 4 + b"\x00" * 64),
        ])
    entries.extend(extra)
    return entries


def heic_palette(**overrides):
    return heic_header() + make_tail(base_entries(True, make_filter(**overrides)))


def heic_baseline():
    entries = [
        ("private.emptyspace", b"\x00\x00\x00\x00"),
        ("hdr.transform.data", b"\x33\x33\xb3\x3f" + b"\x00" * 4296),
        ("local.uhdr.gainmap.data", dummy_jpeg(96)),
        ("local.uhdr.gainmap.info", b"\x00\x00\x80\x3f" * 4 + b"\x00" * 64),
    ]
    return heic_header() + make_tail(entries)


def bmp_bytes(width=2, height=2, top_down=True, bpp=24):
    """Tiny uncompressed BMP for parser/statistics tests. rows top to bottom RGB."""
    rows = [
        [(255, 0, 0), (0, 255, 0)],
        [(0, 0, 255), (255, 255, 255)],
    ] if (width, height) == (2, 2) else []
    bytes_pp = bpp // 8
    stride = ((width * bpp + 31) // 32) * 4
    pixels = bytearray()
    order = rows if top_down else list(reversed(rows))
    for row in order:
        line = bytearray()
        for r, g, b in row:
            line.extend((b, g, r) if bytes_pp == 3 else (b, g, r, 0))
        line.extend(b"\x00" * (stride - len(line)))
        pixels.extend(line)
    h_signed = -height if top_down else height
    dib = struct.pack("<IiiHHIIiiII", 40, width, h_signed, 1, bpp, 0, len(pixels), 2835, 2835, 0, 0)
    offset = 14 + len(dib)
    return b"BM" + struct.pack("<IHHI", offset + len(pixels), 0, 0, offset) + dib + bytes(pixels)


class FilterInfoTest(unittest.TestCase):
    def test_all_fields_and_padding(self):
        raw = make_filter(filterTone=100, filterSaturation=2.0, intensity=52,
                          filterType="", filterEnable=0, colorTemperature=4572.0,
                          luxIndex=394.78894)
        f = op.parse_filter_info(raw)
        self.assertEqual(f["declared_bytes"], 228)
        self.assertAlmostEqual(f["version_raw"], 5.1, places=5)
        self.assertEqual(f["version"], 5.1)
        self.assertEqual(f["intensity"], 52)
        self.assertEqual(f["filterEnable"], 0)
        self.assertEqual(f["filterType"], "")
        self.assertEqual(f["filterSaturation"], 2.0)
        self.assertEqual(f["filterTone"], 100)
        self.assertEqual(f["captureMode"], "common")
        self.assertEqual(f["filterType_nonzero_padding"], 0)
        self.assertEqual(f["extra_tail_bytes"], 0)
        self.assertEqual(f["avgLuma@216"], 0.0)

    def test_nonzero_padding_and_short_length_are_reported(self):
        raw = bytearray(make_filter(filterType="x"))
        raw[30] = 0x41  # after NUL terminator at29
        f = op.parse_filter_info(bytes(raw))
        self.assertEqual(f["filterType"], "x")
        self.assertEqual(f["filterType_nonzero_padding"], 1)
        f = op.parse_filter_info(b"\x00" * 100)
        self.assertIn("parse_error", f)

    def test_filter_bytes_are_not_mutated(self):
        raw = make_filter()
        before = bytes(raw)
        op.parse_filter_info(raw)
        self.assertEqual(raw, before)


class TailAndValidateTest(unittest.TestCase):
    def test_active_heic_has_expected_layout_and_payload_magic(self):
        raw = heic_palette()
        rep = op.inspect_bytes(raw, "fixture.heic")
        self.assertEqual(rep["format"]["actual"], "heic")
        self.assertEqual(rep["classification"], "palette_active")
        tail = rep["tail"]
        self.assertEqual(tail["tag"], "jxrs")
        self.assertTrue(tail["payload_contiguous_to_manifest"])
        self.assertTrue(tail["payload_gaps"] == [] and tail["payload_tail_gap_to_manifest"] == 0)
        self.assertEqual(tail["payload_order"], [
            "private.emptyspace", "hdr.transform.data", "src.image",
            "filter.info", "local.uhdr.gainmap.data", "local.uhdr.gainmap.info"])
        self.assertEqual(tail["names"], sorted(tail["names"]))
        self.assertEqual(tail["footer_value"], tail["manifest_length"] + 9)
        vr = op.validate_report(rep, raw)
        self.assertTrue(vr["valid"])
        self.assertEqual(vr["warnings"], [])
        self.assertTrue(vr["checks"]["src.image_starts_jpeg_soi"])

    def test_jxrsq_footer_variant_is_supported(self):
        raw = heic_header() + make_tail(base_entries(True), tag="jxrsq")
        rep = op.inspect_bytes(raw, "fixture.heic")
        self.assertEqual(rep["tail"]["tag"], "jxrsq")
        self.assertEqual(rep["classification"], "palette_active")
        self.assertTrue(op.validate_report(rep, raw)["valid"])

    def test_baseline_is_not_classified_as_palette_or_error(self):
        raw = heic_baseline()
        rep = op.inspect_bytes(raw, "baseline.heic")
        self.assertEqual(rep["classification"], "heic_baseline_no_palette_metadata")
        self.assertEqual([e["name"] for e in sorted(rep["tail"]["entries"], key=lambda e: e["start"])],
                         ["private.emptyspace", "hdr.transform.data", "local.uhdr.gainmap.data", "local.uhdr.gainmap.info"])
        self.assertEqual(rep["filter"], None)
        vr = op.validate_report(rep, raw)
        self.assertTrue(vr["valid"])
        self.assertEqual(vr["warnings"], [])

    def test_quick_jpeg_named_heic_is_only_a_warning(self):
        raw = jpeg_header() + b"payload" + make_tail([("private.emptyspace", b"\x00" * 4)])
        rep = op.inspect_bytes(raw, "quick.heic")
        self.assertEqual(rep["format"]["actual"], "jpeg")
        self.assertTrue(rep["format"]["extension_mismatch"])
        self.assertEqual(rep["classification"], "likely_quick_jpeg_intermediate")
        vr = op.validate_report(rep, raw)
        self.assertTrue(vr["valid"])
        self.assertEqual({w["code"] for w in vr["warnings"]}, {"EXTENSION_MISMATCH", "LIKELY_QUICK_INTERMEDIATE"})

    def test_palette_metadata_in_final_jpeg_is_valid_but_heic_profile_not_applied(self):
        entries = [("filter.info", make_filter()), ("private.emptyspace", b"\0" * 4)]
        raw = jpeg_header() + b"scan" + make_tail(entries)
        rep = op.inspect_bytes(raw, "final.jpg")
        self.assertEqual(rep["classification"], "palette_active")
        vr = op.validate_report(rep, raw)
        self.assertTrue(vr["valid"])
        self.assertEqual(vr["warnings"], [])
        self.assertTrue(any(i["code"] == "JPEG_CARRIER" for i in vr["info"]))

    def test_gallery_wtmk_keeps_capture_filter_info_and_records_current_edit(self):
        config = [{"effectName": "FilterEffect", "arguments": {
            "qing_tou.bin": 0.97, "tone": 100, "filter_saturation": 2.0,
            "paletteAlgoUsed": True, "portraitMaskUsed": False,
        }, "version": 0.1}]
        entity = {"originalFileSubPath": "/edit/parametric/files/origin_1.heic",
                  "contentEditFileSubPath": "/edit/parametric/files/content_edit_1.jpg",
                  "hasContentEdit": False}
        save = {"sizeGradeValue": 100, "customLongSide": 0, "qualityValue": 97}
        entries = [
            ("private.emptyspace", b"\0"), ("hdr.transform.data", b"T" * 32),
            ("edit.project.config", json.dumps(config, separators=(",", ":")).encode() + b"\0"),
            ("edit.project.entity", json.dumps(entity, separators=(",", ":")).encode() + b"\0"),
            ("edit.project.save_option", json.dumps(save, separators=(",", ":")).encode() + b"\0"),
            ("watermark.device", b"\0" * 8),
            ("image.quality.enhanced", b"\0"),
            ("filter.info", make_filter(intensity=52)),
        ]
        raw = jpeg_header() + b"scan" + make_tail(entries, tag="wtmk")
        rep = op.inspect_bytes(raw, "gallery_new.jpg")
        self.assertEqual(rep["tail"]["tag"], "wtmk")
        self.assertEqual(rep["classification"], "palette_active")
        self.assertEqual(rep["filter"]["intensity"], 52)
        ge = rep["gallery_edit"]
        self.assertEqual(ge["effectName"], "FilterEffect")
        self.assertEqual(ge["arguments"]["qing_tou.bin"], 0.97)
        self.assertEqual(ge["edit.project.save_option"]["qualityValue"], 97)
        vr = op.validate_report(rep, raw)
        self.assertTrue(vr["valid"])
        self.assertEqual(vr["warnings"], [])
        self.assertIn("GALLERY_WTMK", {i["code"] for i in vr["info"]})

    def test_truncated_or_corrupt_tail_is_error(self):
        raw = heic_palette()
        good = op.inspect_bytes(raw, "good.heic")
        rep = op.inspect_bytes(raw[:-1], "bad.heic")
        vr = op.validate_report(rep, raw[:-1])
        self.assertFalse(vr["valid"])
        self.assertTrue(any(e["code"] == "TAIL" for e in vr["errors"]))
        # valid footer length but invalid JSON character
        bad = bytearray(raw)
        j = good["tail"]["manifest_start"]
        bad[j + 2] = 0x7e  # '~' in JSON
        rep2 = op.inspect_bytes(bytes(bad), "badjson.heic")
        vr2 = op.validate_report(rep2, bytes(bad))
        self.assertFalse(vr2["valid"])
        self.assertTrue(any(e["code"] == "TAIL" for e in vr2["errors"]))

    def test_six_byte_tag_is_not_confused_with_jxrsq(self):
        raw = heic_header() + make_tail(base_entries(True))
        # Valid jxrs file still picks exactly the last 9 bytes, not a prefix.
        rep = op.inspect_bytes(raw, "fixture.heic")
        self.assertEqual(rep["tail"]["footer_bytes"], 9)
        self.assertEqual(rep["tail"]["tag"], "jxrs")


class MaskVersionPolicyTest(unittest.TestCase):
    def _active(self, **kw):
        extra = kw.pop("extra", ())
        raw = heic_header() + make_tail(base_entries(True, make_filter(**kw), extra))
        rep = op.inspect_bytes(raw, "mask.heic")
        return op.validate_report(rep, raw)

    def test_v52_mask_used_requires_crypt_entry(self):
        vr = self._active(version=5.2, portraitMaskUsed=1)
        self.assertTrue(vr["valid"])
        self.assertIn("MASK_CRYPT_MISSING", {w["code"] for w in vr["warnings"]})

    def test_v52_with_crypt_entry_meets_static_consumer_expectation(self):
        vr = self._active(version=5.2, portraitMaskUsed=1, extra=[("portrait_mask_jpeg_crypt", b"\xaa" * 48)])
        self.assertTrue(vr["valid"])
        self.assertNotIn("MASK_CRYPT_MISSING", {w["code"] for w in vr["warnings"]})
        self.assertNotIn("UNKNOWN_TAIL_NAMES", {w["code"] for w in vr["warnings"]})

    def test_old_version_uses_plaintext_entry(self):
        vr = self._active(version=5.1, portraitMaskUsed=1)
        self.assertIn("MASK_PLAIN_MISSING", {w["code"] for w in vr["warnings"]})
        vr = self._active(version=5.1, portraitMaskUsed=1, extra=[("portrait_mask_jpeg", b"\xff\xd8jpeg")])
        self.assertNotIn("MASK_PLAIN_MISSING", {w["code"] for w in vr["warnings"]})
        self.assertNotIn("UNKNOWN_TAIL_NAMES", {w["code"] for w in vr["warnings"]})

    def test_mask_orphan_and_nonfinite_fields_warn(self):
        vr = self._active(version=5.1, portraitMaskUsed=0, extra=[("portrait_mask_jpeg_crypt", b"x")])
        self.assertIn("MASK_ORPHAN", {w["code"] for w in vr["warnings"]})
        vr = self._active(version=5.1, luxIndex=float("nan"), filterSaturation=float("nan"))
        self.assertFalse(vr["valid"])
        self.assertIn("FILTER_NONFINITE", {e["code"] for e in vr["errors"]})

    def test_unknown_version_and_extra_tail_are_not_rejected_by_default(self):
        vr = self._active(version=5.3, intensity=52, extra=[("future.vendor.entry", b"abc")])
        self.assertTrue(vr["valid"])
        self.assertIn("VERSION_UNKNOWN", {w["code"] for w in vr["warnings"]})
        self.assertIn("UNKNOWN_TAIL_NAMES", {w["code"] for w in vr["warnings"]})

    def test_classification_distinguishes_not_applied(self):
        raw = heic_palette(paletteAlgoUsed=0)
        rep = op.inspect_bytes(raw, "requested.heic")
        self.assertEqual(rep["classification"], "palette_requested_not_applied")


class DiffAndPixelsTest(unittest.TestCase):
    def test_diff_reports_only_actual_metadata_changes(self):
        a = op.inspect_bytes(heic_palette(filterTone=100, filterSaturation=2.0, intensity=100), "a.heic")
        b = op.inspect_bytes(heic_palette(filterTone=100, filterSaturation=2.0, intensity=52), "b.heic")
        d = op.diff_reports(a, b)
        self.assertEqual(set(d["filter_changes"]), {"intensity"})
        self.assertEqual(d["filter_changes"]["intensity"], {"a": 100, "b": 52})
        self.assertEqual(d["tail_entries_added_in_b"], [])
        self.assertEqual(d["tail_entries_removed_in_b"], [])
        self.assertFalse(d["format_changed"])

    def test_diff_baseline_to_palette_reports_entries(self):
        a = op.inspect_bytes(heic_baseline(), "a.heic")
        b = op.inspect_bytes(heic_palette(), "b.heic")
        d = op.diff_reports(a, b)
        self.assertEqual(d["filter_changes"], {"kind": "presence", "a": False, "b": True})
        self.assertEqual(d["tail_entries_added_in_b"], ["filter.info", "src.image"])

    def test_bmp_parser_handles_top_down_and_bottom_up(self):
        for top_down in (True, False):
            for bpp in (24, 32):
                w, h, pixels = op.parse_bmp(bmp_bytes(top_down=top_down, bpp=bpp))
                self.assertEqual((w, h), (2, 2))
                self.assertEqual(list(pixels[0:3]), [255, 0, 0])
                self.assertEqual(list(pixels[3:6]), [0, 255, 0])
                self.assertEqual(list(pixels[6:9]), [0, 0, 255])
                self.assertEqual(list(pixels[9:12]), [255, 255, 255])

    def test_preview_stats_on_known_rgb_values(self):
        w, h, px = op.parse_bmp(bmp_bytes())
        s = op.preview_stats_from_bmp(w, h, px)
        self.assertAlmostEqual(s["mean_rgb"][0], 127.5)
        self.assertAlmostEqual(s["mean_rgb"][1], 127.5)
        self.assertAlmostEqual(s["mean_rgb"][2], 127.5)
        self.assertAlmostEqual(s["mean_luma_bt709"], 127.5)
        self.assertAlmostEqual(s["mean_hsv_saturation"], 0.75)
        self.assertAlmostEqual(s["mean_chroma_max_minus_min"], 191.25)
        self.assertEqual(s["dark_fraction_luma_le_2"], 0.0)
        self.assertEqual(s["bright_fraction_luma_ge_253"], 0.25)

    def test_pixel_compare_plumbing_with_mocked_decoder(self):
        # B is identical to A with every channel for first pixel turned off;
        # this checks arithmetic and scope labelling, not any camera result.
        bmp_b = bytearray(bmp_bytes())
        # pixel data starts at54; top-down first pixel BGR=(0,0,255).
        bmp_b[54:57] = b"\x00\x00\x00"
        with mock.patch.object(op, "decode_preview_bmp", side_effect=[bmp_bytes(), bytes(bmp_b)]):
            res = op.pixel_compare("a", "b")
        self.assertEqual((res["width"], res["height"]), (2, 2))
        self.assertLess(res["mean_delta_luma_bt709_signed"], 0.0)
        self.assertGreater(res["mean_abs_delta_luma_bt709"], 0.0)
        self.assertEqual(res["fraction_pixels_any_channel_abs_delta_gt2"], 0.25)
        self.assertIn("not native palette formula", res["scope"])


if __name__ == "__main__":
    unittest.main(verbosity=2)
