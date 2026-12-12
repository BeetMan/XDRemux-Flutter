"""Tests for the host-side report handling of the Android HDR probe."""
import unittest

import hdr_probe


def report(*rows):
    return {
        "sdk": 35,
        "release": "15",
        "manufacturer": "Google",
        "model": "Pixel 9",
        "files": list(rows),
    }


def row(name, **fields):
    return {"file": name, "bytes": 10, "tracks": [{"mime": "image/heic", "width": 4032, "height": 3024,
                                                   "colorTransfer": 6, "colorStandard": 6, "colorRange": 2}],
            **fields}


class AndroidHdrProbeReportTest(unittest.TestCase):
    def test_a_photo_with_a_gain_map_is_recognised(self):
        rows = hdr_probe.summarize(report(
            row("a.heic", decoderSize="4032x3024", exifOrientation="6",
                gainMap={"present": True, "width": 2016, "height": 1512,
                         "displayRatioForFullHdr": 8.0,
                         "ratioMax": [8.0, 8.0, 8.0],
                         "gamma": [1.0, 1.0, 1.0],
                         "epsilonHdr": [0.001, 0.001, 0.001]}),
        ))
        self.assertEqual(rows[0]["verdict"], "识别增益映射")
        self.assertIn("2016x1512", rows[0]["gain"])
        self.assertIn("fullHdr 8.00x", rows[0]["gain"])
        self.assertIn("上限 8.00x", rows[0]["gain"])
        self.assertIn("gamma 1.00", rows[0]["gain"])
        self.assertNotIn("None", rows[0]["gain"])
        self.assertEqual(rows[0]["size"], "4032x3024")
        self.assertEqual(rows[0]["exif"], "6")
        self.assertEqual(rows[0]["tracks"], "heic 4032x3024 BT.2020/PQ/limited")

    def test_gain_text_omits_missing_optional_metrics_and_formats_rgb_triples(self):
        rows = hdr_probe.summarize(report(
            row("only_full.heic", gainMap={"present": True, "width": 100, "height": 80,
                                           "displayRatioForFullHdr": 4.9261}),
            row("rgb_gamma.heic", gainMap={"present": True, "width": 100, "height": 80,
                                           "ratioMax": [4.0, 4.5, 5.0],
                                           "gamma": [1.0, 1.1, 1.2]}),
        ))
        self.assertEqual(rows[0]["gain"], "有 100x80 fullHdr 4.93x")
        self.assertEqual(rows[1]["gain"], "有 100x80 上限 4.00/4.50/5.00x gamma 1.00/1.10/1.20")

    def test_a_decodable_photo_without_a_gain_map_is_reported_as_such(self):
        rows = hdr_probe.summarize(report(row("b.heic", gainMap={"present": False})))
        self.assertEqual(rows[0]["verdict"], "可解码，无增益映射")
        self.assertEqual(rows[0]["gain"], "无")

    def test_a_device_older_than_android_14_reports_the_gain_map_as_unknown(self):
        rows = hdr_probe.summarize(report(row("c.heic", gainMap={"present": None})))
        self.assertEqual(rows[0]["verdict"], "可解码，增益映射未知")

    def test_decoding_failures_and_probe_errors_are_kept_apart(self):
        rows = hdr_probe.summarize(report(
            row("d.heic", decodeError="not supported"),
            {"file": "e.heic", "error": "java.io.IOException"},
        ))
        self.assertEqual([r["verdict"] for r in rows], ["无法解码", "失败"])
        self.assertEqual(rows[0]["error"], "not supported")
        self.assertEqual(rows[0]["size"], "-")

    def test_the_report_is_read_out_of_the_instrumentation_output(self):
        output = ("INSTRUMENTATION_STATUS: id=ActivityManager\n"
                  "INSTRUMENTATION_RESULT: stream=\n"
                  '\n{"sdk": 34, "files": [{"file": "a.heic"}]}\n'
                  "INSTRUMENTATION_CODE: -1\n")
        self.assertEqual(hdr_probe.parse_report(output),
                         {"sdk": 34, "files": [{"file": "a.heic"}]})

    def test_the_markdown_names_the_device_and_lists_every_file(self):
        data = report(row("a.heic", gainMap={"present": True, "width": 1, "height": 1}),
                      row("b.heic", decodeError="broken"))
        text = hdr_probe.render_markdown(data, hdr_probe.summarize(data))
        self.assertIn("Google Pixel 9，Android 15（API 35）", text)
        self.assertIn("| a.heic |", text)
        self.assertIn("| b.heic |", text)
        self.assertIn("b.heic：broken", text)


if __name__ == "__main__":
    unittest.main()
