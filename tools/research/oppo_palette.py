#!/usr/bin/env python3
"""Read-only OPPO ColorOS Palette (调色盘) private-tail inspector/validator.

Research scope: ColorOS 17.0.2.300 on PKJ110, camera 7.006.430.  The layout
was reconstructed from 11 finalized real camera outputs; see
docs/research/oppo-color-palette-p1-structure-20261217.md.  The tool never
modifies its input files.

Subcommands:
  inspect FILE...              Print tail/filter.info summary.
  validate FILE...             Structural checks; exit 1 on errors (or warnings
                               with --strict). Does not reject unknown future
                               fields solely because they were not observed.
  diff A B                     Compare final OPPO metadata of two files.
  pixel-compare A B            Exploratory differences between decoded SDR
                               previews (needs macOS `sips`; not raw pixels or
                               gain-map/HDR reconstruction).

All except pixel-compare use only the Python standard library.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import math
import os
import re
import shutil
import struct
import subprocess
import sys
import tempfile
from pathlib import Path

# jxrs/jxrsq: camera capture tail (incl. Palette active). wtmk: observed after
# OPPO Gallery "edit -> save as new image" of a Palette photo; same outer
# footer framing, but entries are Gallery edit-project data + filter.info.
TAIL_TAGS = ("jxrs", "jxrsq", "wtmk")
FILTER_INFO_LEN_OBSERVED = 228
FORMAT_LABEL = {
    "heic": "HEIC / HEIF (ftyp)",
    "jpeg": "JPEG (FF D8)",
    "unknown": "unknown",
}
FILTER_FIELD_NAMES = (
    "intensity", "srcOrientation", "srcMirror", "softLightEnable",
    "softLightType", "filterEnable", "filterType", "colorTemperature",
    "luxIndex", "filterSaturation", "isPalette", "paletteAlgoUsed",
    "portraitMaskUsed", "filterTone", "captureMode",
)
MASK_NAMES = ("portrait_mask_jpeg", "portrait_mask_jpeg_crypt")
HEIC_PALETTE_EXPECTED = {
    "filter.info", "hdr.transform.data", "src.image",
    "local.uhdr.gainmap.data", "local.uhdr.gainmap.info",
    "private.emptyspace",
}
HEIC_BASELINE_EXPECTED = {
    "hdr.transform.data", "local.uhdr.gainmap.data",
    "local.uhdr.gainmap.info", "private.emptyspace",
}
QUICK_JPEG_EXPECTED = {"private.emptyspace"}


def _run_tool(args):
    proc = subprocess.run(args, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    if proc.returncode != 0:
        msg = proc.stderr.decode("utf-8", "replace").strip()
        raise RuntimeError("%s failed (%d): %s" % (args[0], proc.returncode, msg[:400]))
    return proc.stdout


def _sha256(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(4 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def detect_format(data, path=None):
    result = {"actual": "unknown", "extension_mismatch": False, "extension": None}
    if path is not None:
        ext = Path(str(path)).suffix.lower().lstrip(".")
        result["extension"] = ext
    if data.startswith(b"\xff\xd8"):
        result["actual"] = "jpeg"
    elif len(data) >= 12 and data[4:8] == b"ftyp":
        result["actual"] = "heic"
        size = struct.unpack_from(">I", data, 0)[0]
        result["ftyp_size"] = size
        if 8 <= size <= len(data) and (size - 8) % 4 == 0:
            result["major_brand"] = data[8:12].decode("latin1")
            result["compatible_brands"] = [
                data[i:i + 4].decode("latin1")
                for i in range(16, size, 4)
            ]
    ext = result.get("extension")
    if ext in ("heic", "heif") and result["actual"] != "heic":
        result["extension_mismatch"] = True
    if ext in ("jpg", "jpeg") and result["actual"] != "jpeg":
        result["extension_mismatch"] = True
    return result


def _decode_c_string(raw, label):
    """Return (text, null_padding_nonzero_count, used_length, terminated)."""
    nul = raw.find(b"\x00")
    used = raw if nul < 0 else raw[:nul]
    text = used.decode("utf-8", "strict")
    pad = b"" if nul < 0 else raw[nul + 1:]
    return text, sum(1 for b in pad if b != 0), len(used), nul >= 0


def parse_filter_info(raw):
    """Decode the 228-byte Palette filter.info structure.

    Names for the first fields follow the Gallery reverse-engineering notes;
    exact firmware meanings of filterEnable/softLight* beyond observed values
    remain research questions. Unknown version/length is reported, not hidden.
    """
    out = {"declared_bytes": len(raw)}
    if len(raw) < 140:
        out["parse_error"] = "shorter than 140-byte fixed prefix"
        return out
    out["version_raw"] = struct.unpack_from("<f", raw, 0)[0]
    out["version"] = round(out["version_raw"], 3)
    (out["intensity"], out["srcOrientation"], out["srcMirror"],
     out["softLightEnable"], out["softLightType"],
     out["filterEnable"]) = struct.unpack_from("<6i", raw, 4)
    try:
        text, badpad, used, terminated = _decode_c_string(raw[28:128], "filterType")
        out.update(filterType=text, filterType_bytes_used=used,
                   filterType_terminated=terminated,
                   filterType_nonzero_padding=badpad)
    except UnicodeDecodeError:
        out.update(filterType=None, filterType_utf8_error=True,
                   filterType_hex=raw[28:128].hex())
    (out["colorTemperature"], out["luxIndex"],
     out["filterSaturation"]) = struct.unpack_from("<3f", raw, 128)
    (out["isPalette"], out["paletteAlgoUsed"], out["portraitMaskUsed"],
     out["filterTone"]) = struct.unpack_from("<4i", raw, 140)
    if len(raw) >= 206:
        try:
            text, badpad, used, terminated = _decode_c_string(raw[156:206], "captureMode")
            out.update(captureMode=text, captureMode_bytes_used=used,
                       captureMode_terminated=terminated,
                       captureMode_nonzero_padding=badpad)
        except UnicodeDecodeError:
            out.update(captureMode=None, captureMode_utf8_error=True,
                       captureMode_hex=raw[156:206].hex())
    if len(raw) >= 228:
        out["reserved_206_215_hex"] = raw[206:216].hex()
        out["avgLuma@216"], out["brightLuma@220"], out["darkLuma@224"] = struct.unpack_from("<3f", raw, 216)
        out["extra_tail_bytes"] = len(raw) - FILTER_INFO_LEN_OBSERVED
        out["extra_tail_hex"] = raw[228:].hex()[:128]
    return out


def parse_tail(data):
    """Parse OPPO's private FileExtendedContainer footer/manifest.

    Footer observed: NUL + tag + little-endian u32(manifest_json_len + footer_size),
    where footer_size = 1 + len(tag) + 4. Payload offsets are subtracted from
    the manifest JSON start. Strings inside JSON carry no embedded NULs.
    """
    report = {"tag": None, "entries": [], "errors": []}
    if len(data) < 12:
        report["errors"].append("file too short for private footer")
        return report
    attempts = []
    for tag in TAIL_TAGS:
        tb = tag.encode("ascii")
        foot_len = 1 + len(tb) + 4
        suffix = data[-foot_len:]
        if len(suffix) == foot_len and suffix[0] == 0 and suffix[1:1 + len(tb)] == tb:
            attempts.append((tag, foot_len, suffix))
    if not attempts:
        report["errors"].append("no NUL+jxrs/jxrsq footer at EOF")
        return report
    # Prefer the longer jxrsq marker if both could match.
    tag, foot_len, suffix = attempts[0]
    footer_pos = len(data) - foot_len
    footer_value = struct.unpack_from("<I", data, len(data) - 4)[0]
    report.update(tag=tag, footer_offset=footer_pos, footer_bytes=foot_len,
                  footer_value=footer_value, footer_hex=suffix.hex())
    expected_json_len = footer_value - foot_len
    report["manifest_length_from_footer"] = expected_json_len
    if expected_json_len <= 2 or expected_json_len > footer_pos:
        report["errors"].append("footer u32 minus footer size yields invalid manifest length")
        return report
    json_start = footer_pos - expected_json_len
    manifest_raw = data[json_start:footer_pos]
    report["manifest_start"] = json_start
    report["manifest_end"] = footer_pos
    report["manifest_length"] = len(manifest_raw)
    try:
        manifest = json.loads(manifest_raw.decode("utf-8"))
    except (UnicodeDecodeError, json.JSONDecodeError) as exc:
        report["errors"].append("manifest JSON invalid: %s" % exc)
        return report
    if not isinstance(manifest, list):
        report["errors"].append("manifest is not a JSON array")
        return report
    report["manifest_entries"] = len(manifest)
    report["manifest_raw_sha256"] = hashlib.sha256(manifest_raw).hexdigest()
    for i, obj in enumerate(manifest):
        if not isinstance(obj, dict):
            report["errors"].append("manifest[%d] not an object" % i)
            continue
        name = obj.get("name")
        length = obj.get("length")
        offset = obj.get("offset")
        version = obj.get("version")
        if not isinstance(name, str) or not name:
            report["errors"].append("manifest[%d] has invalid name" % i)
            continue
        if not all(isinstance(v, int) and not isinstance(v, bool) for v in (length, offset, version)):
            report["errors"].append("manifest[%d] has non-integer length/offset/version" % i)
            continue
        start = json_start - offset
        end = start + length
        in_bounds = 0 <= start <= end <= json_start
        entry = {"name": name, "length": length, "offset": offset,
                 "version": version, "start": start, "end": end,
                 "in_bounds": in_bounds,
                 "head_hex": data[start:start + 12].hex() if in_bounds else None,
                 "payload_sha256": hashlib.sha256(data[start:end]).hexdigest() if in_bounds else None}
        report["entries"].append(entry)
        if not in_bounds:
            report["errors"].append("entry %s outside payload area before manifest" % name)
    names = [e["name"] for e in report["entries"]]
    report["names"] = names
    report["names_sorted"] = names == sorted(names)
    report["duplicate_names"] = sorted({n for n in names if names.count(n) > 1})
    ordered = sorted(report["entries"], key=lambda e: e["start"])
    gaps = []
    for a, b in zip(ordered, ordered[1:]):
        if b["start"] != a["end"]:
            gaps.append({"after": a["name"], "before": b["name"],
                         "gap_bytes": b["start"] - a["end"]})
    report["payload_order"] = [e["name"] for e in ordered]
    report["payload_gaps"] = gaps
    report["payload_tail_gap_to_manifest"] = (
        json_start - ordered[-1]["end"] if ordered else None)
    report["payload_first_start"] = ordered[0]["start"] if ordered else None
    report["payload_contiguous_to_manifest"] = bool(
        ordered and not gaps and ordered[-1]["end"] == json_start)
    report["payload_area_bytes"] = (
        json_start - ordered[0]["start"] if ordered else 0)
    return report


def _entry_bytes(data, tail, name):
    for e in tail.get("entries", []):
        if e["name"] == name and e.get("in_bounds"):
            return data[e["start"]:e["end"]]
    return None


def parse_gallery_edit(data, tail):
    """Summarize Gallery's edit project when the private tag is `wtmk`.

    Observed after OPPO Gallery "edit -> save as new image" of a Palette HEIC:
    output is JPEG Ultra HDR with a wtmk-tagged tail. `filter.info` still
    carries the original camera-capture values, while current Gallery edit
    parameters live in edit.project.config (NUL-terminated JSON). Missing or
    unusual project entries are reported as None, never synthesized.
    """
    if tail.get("tag") != "wtmk":
        return None
    result = {}
    for key in ("edit.project.config", "edit.project.entity", "edit.project.save_option"):
        raw = _entry_bytes(data, tail, key)
        if raw is None:
            result[key] = None
            continue
        try:
            result[key] = json.loads(raw.rstrip(b"\x00").decode("utf-8"))
        except (UnicodeDecodeError, json.JSONDecodeError):
            result[key] = {"parse_error": True, "bytes": len(raw), "head_hex": raw[:48].hex()}
    cfg = result.get("edit.project.config")
    if isinstance(cfg, list) and cfg and isinstance(cfg[0], dict):
        result["effectName"] = cfg[0].get("effectName")
        result["arguments"] = cfg[0].get("arguments")
        result["effect_version"] = cfg[0].get("version")
    return result


def inspect_bytes(data, path=None):
    fmt = detect_format(data, path)
    tail = parse_tail(data)
    rep = {
        "path": str(path) if path is not None else None,
        "bytes": len(data),
        "sha256": hashlib.sha256(data).hexdigest(),
        "format": fmt,
        "tail": tail,
        "filter": None,
        "gallery_edit": parse_gallery_edit(data, tail),
    }
    raw_filter = _entry_bytes(data, tail, "filter.info")
    if raw_filter is not None:
        rep["filter"] = parse_filter_info(raw_filter)
    # Helpful non-claiming labels for the P1 sample workflow.
    names = set(tail.get("names", []))
    rep["classification"] = classify(rep, names)
    return rep


def inspect_file(path, compute_hash=True):
    data = Path(path).read_bytes()
    rep = inspect_bytes(data, path)
    if not compute_hash:
        rep.pop("sha256", None)
    return rep


def classify(rep, names=None):
    names = set(names if names is not None else rep.get("tail", {}).get("names", []))
    actual = rep["format"]["actual"]
    f = rep.get("filter")
    if f is not None:
        if f.get("isPalette") == 1 and f.get("paletteAlgoUsed") == 1:
            return "palette_active"
        if f.get("isPalette") == 1 and f.get("paletteAlgoUsed") == 0:
            return "palette_requested_not_applied"
        if f.get("isPalette") == 0:
            return "filter_info_not_palette"
        return "filter_info_other"
    if actual == "jpeg" and names == QUICK_JPEG_EXPECTED:
        return "likely_quick_jpeg_intermediate"
    if actual == "heic" and names == HEIC_BASELINE_EXPECTED:
        return "heic_baseline_no_palette_metadata"
    if actual == "heic" and names == HEIC_PALETTE_EXPECTED:
        # Palette-shaped tail without filter.info is structurally inconsistent.
        return "heic_palette_tail_without_filter_info"
    return "no_palette_metadata"


def _finite(x):
    return isinstance(x, (int, float)) and math.isfinite(x)


def validate_report(rep, data=None):
    """Return {valid, errors,warnings,checks,classification}.

    Errors are structural violations against the observed P1 contract.
    Warnings cover unobserved combinations, unusual values, policy-relevant
    mask inconsistencies, or likely intermediate outputs. Unknown future tail
    names are listed as observations, not rejected by default.
    """
    errs, warns, infos = [], [], []

    def err(code, msg, **kw):
        errs.append(dict(code=code, message=msg, **kw))

    def warn(code, msg, **kw):
        warns.append(dict(code=code, message=msg, **kw))

    fmt = rep["format"]
    actual = fmt["actual"]
    if actual == "unknown":
        err("FORMAT_UNKNOWN", "neither JPEG SOI nor ISOBMFF ftyp HEIC recognized")
    if fmt.get("extension_mismatch"):
        warn("EXTENSION_MISMATCH", "filename extension .%s conflicts with actual %s bytes" %
             (fmt.get("extension"), actual))
    tail = rep["tail"]
    for msg in tail.get("errors", []):
        err("TAIL", msg)
    if tail.get("tag"):
        if tail.get("manifest_length") != tail.get("manifest_length_from_footer"):
            err("FOOTER_LENGTH", "footer length does not match located manifest JSON")
        if tail.get("duplicate_names"):
            err("DUPLICATE_ENTRY", "duplicate private-tail entry names: %s" % tail["duplicate_names"])
        if not tail.get("names_sorted", True):
            warn("MANIFEST_ORDER", "manifest names are not lexicographically sorted as observed")
        if not tail.get("payload_contiguous_to_manifest", False):
            warn("TAIL_GAPS", "payload entries are not contiguous up to manifest JSON",
                 gaps=tail.get("payload_gaps"), tail_gap=tail.get("payload_tail_gap_to_manifest"))
    names = set(tail.get("names", []))
    for n in sorted(names & set(MASK_NAMES)):
        infos.append({"code": "MASK_ENTRY", "message": "contains %s" % n})

    f = rep.get("filter")
    if f is not None:
        length = f.get("declared_bytes")
        if length < FILTER_INFO_LEN_OBSERVED:
            err("FILTER_SHORT", "filter.info is %d B; observed Palette structure needs 228 B" % length)
        elif length > FILTER_INFO_LEN_OBSERVED:
            warn("FILTER_EXTRA", "filter.info has %d extra bytes beyond observed 228-B layout" %
                 (length - FILTER_INFO_LEN_OBSERVED))
        if "parse_error" in f:
            err("FILTER_PARSE", f["parse_error"])
            f = None
    if f is not None:
        v = f.get("version_raw")
        if not _finite(v) or v <= 0:
            err("FILTER_VERSION", "invalid filter.info version")
        elif abs(v - 5.1) < 0.01:
            infos.append({"code": "VERSION_5_1_OBSERVED", "message": "observed Palette version 5.1"})
        elif abs(v - 5.2) < 0.01:
            infos.append({"code": "VERSION_5_2_STATIC_ONLY", "message": "version 5.2 expected by static Gallery code; not yet observed in P0 samples"})
        else:
            warn("VERSION_UNKNOWN", "filter.info version %.3f outside observed 5.1 / statically expected 5.2" % v)
        for key in ("filterType", "captureMode"):
            if f.get(key + "_utf8_error"):
                err("FILTER_UTF8", "%s is not valid UTF-8" % key)
            elif f.get(key + "_nonzero_padding"):
                warn("FILTER_PADDING", "%s has nonzero bytes after NUL terminator" % key)
        for key in ("colorTemperature", "luxIndex", "filterSaturation"):
            if not _finite(f.get(key)):
                err("FILTER_NONFINITE", "%s is not finite" % key)
        if f.get("luxIndex", 0) < 0:
            warn("LUX_NEGATIVE", "negative luxIndex")
        if f.get("filterSaturation", 0) <= 0:
            warn("SATURATION_POSITIVE", "filterSaturation is not positive")
        if not 0 <= f.get("intensity", -1) <= 100:
            warn("INTENSITY_RANGE", "filterIntensity %r outside observed UI range 0..100" % f.get("intensity"))
        if not -100 <= f.get("filterTone", 0) <= 100:
            warn("TONE_RANGE", "filterTone %r outside observed UI range -100..100" % f.get("filterTone"))
        if f.get("srcOrientation") not in (0, 90, 180, 270):
            warn("ORIENTATION", "srcOrientation not in 0/90/180/270: %r" % f.get("srcOrientation"))
        for key in ("isPalette", "paletteAlgoUsed", "portraitMaskUsed", "filterEnable"):
            if f.get(key) not in (0, 1):
                warn("FLAG_RANGE", "%s is not 0/1: %r" % (key, f.get(key)))
        for key in ("avgLuma@216", "brightLuma@220", "darkLuma@224"):
            if key in f and not _finite(f[key]):
                warn("TRAILING_NONFINITE", "%s is not finite" % key)
        version = f.get("version_raw", 0.0)
        mask_used = f.get("portraitMaskUsed", 0)
        if version >= 5.2 - 0.005 and mask_used == 1:
            if "portrait_mask_jpeg_crypt" not in names:
                warn("MASK_CRYPT_MISSING", "version >=5.2 with portraitMaskUsed=1: Gallery static code expects portrait_mask_jpeg_crypt")
            if "portrait_mask_jpeg" in names and "portrait_mask_jpeg_crypt" not in names:
                warn("MASK_OLD_ON_NEW", "only plaintext portrait_mask_jpeg present for >=5.2")
        elif version >= 5.0 - 0.005 and version < 5.2 - 0.005 and mask_used == 1:
            if "portrait_mask_jpeg" not in names:
                warn("MASK_PLAIN_MISSING", "5.0<=version<5.2 with portraitMaskUsed=1: Gallery static code expects portrait_mask_jpeg")
        elif mask_used == 0 and (names & set(MASK_NAMES)):
            warn("MASK_ORPHAN", "portraitMaskUsed=0 but mask tail entry present")

    classification = rep.get("classification", classify(rep))
    if classification == "palette_active":
        if actual == "heic":
            missing = sorted(HEIC_PALETTE_EXPECTED - names)
            extra = sorted(names - HEIC_PALETTE_EXPECTED - set(MASK_NAMES))
            if missing:
                warn("PK110_PALETTE_PROFILE", "active Palette HEIC lacks entries seen in all 8 P0 HEIC positives: %s" % missing)
            if extra:
                warn("UNKNOWN_TAIL_NAMES", "additional private-tail entries: %s" % extra)
        if actual == "jpeg":
            if "live.subVideo" in names or "filter.info" in names:
                infos.append({"code": "JPEG_CARRIER", "message": "Palette metadata in JPEG tail; HEIC-only src.image/local.uhdr.gainmap expectations do not apply"})
    elif classification == "likely_quick_jpeg_intermediate":
        warn("LIKELY_QUICK_INTERMEDIATE", "JPEG with only 4-byte private.emptyspace placeholder resembles camera's quick intermediate; wait for final replacement before treating as final output")
    elif classification == "heic_baseline_no_palette_metadata":
        infos.append({"code": "HEIC_BASELINE", "message": "ordinary OPPO UHDR tail without Palette filter.info"})
    elif classification == "heic_palette_tail_without_filter_info":
        err("MISSING_FILTER_INFO", "tail has Palette-shaped HEIC entries but no filter.info")
    elif classification == "no_palette_metadata" and actual == "jpeg":
        infos.append({"code": "JPEG_UNCLASSIFIED", "message": "JPEG has a private tail but no Palette filter.info"})
    if tail.get("tag") == "wtmk" and rep.get("gallery_edit") is not None:
        infos.append({"code": "GALLERY_WTMK",
                      "message": "Gallery-edited wtmk tail: filter.info is retained capture metadata; saved edit state is in gallery_edit.arguments"})

    # Observations of payload magic useful when reviewing final files.
    checks = {}
    for name, expected in (("src.image", b"\xff\xd8"), ("local.uhdr.gainmap.data", b"\xff\xd8")):
        raw = _entry_bytes(data, tail, name) if data is not None else None
        if raw is not None:
            ok = raw.startswith(expected)
            checks[name + "_starts_jpeg_soi"] = ok
            if not ok:
                warn("PAYLOAD_MAGIC", "%s does not start with JPEG SOI" % name)
    if "hdr.transform.data" in set(tail.get("names", [])):
        e = next(e for e in tail["entries"] if e["name"] == "hdr.transform.data")
        checks["hdr_transform_bytes"] = e["length"]
    return {"valid": not errs, "classification": classification,
            "errors": errs, "warnings": warns, "info": infos, "checks": checks}


def validate_file(path, strict=False):
    data = Path(path).read_bytes()
    rep = inspect_bytes(data, path)
    vr = validate_report(rep, data)
    vr["path"] = str(path)
    vr["strict_valid"] = vr["valid"] and (not strict or not vr["warnings"])
    return rep, vr


def _filter_diff(a, b):
    fa, fb = a.get("filter"), b.get("filter")
    if fa is None or fb is None:
        return {"kind": "presence", "a": fa is not None, "b": fb is not None}
    keys = ["version", "intensity", "srcOrientation", "srcMirror",
            "softLightEnable", "softLightType", "filterEnable", "filterType",
            "colorTemperature", "luxIndex", "filterSaturation", "isPalette",
            "paletteAlgoUsed", "portraitMaskUsed", "filterTone", "captureMode"]
    changed = {}
    for k in keys:
        va, vb = fa.get(k), fb.get(k)
        if isinstance(va, float) or isinstance(vb, float):
            if isinstance(va, float) and isinstance(vb, float):
                same = abs(va - vb) <= 1e-6 * max(1.0, abs(va), abs(vb))
            else:
                same = va == vb
        else:
            same = va == vb
        if not same:
            changed[k] = {"a": va, "b": vb}
    return changed


def diff_reports(a, b):
    ta, tb = a["tail"], b["tail"]
    ma = {e["name"]: e["length"] for e in ta.get("entries", [])}
    mb = {e["name"]: e["length"] for e in tb.get("entries", [])}
    out = {
        "a": {"path": a.get("path"), "bytes": a["bytes"], "sha256": a.get("sha256"),
              "actual": a["format"]["actual"], "classification": a["classification"]},
        "b": {"path": b.get("path"), "bytes": b["bytes"], "sha256": b.get("sha256"),
              "actual": b["format"]["actual"], "classification": b["classification"]},
        "format_changed": a["format"]["actual"] != b["format"]["actual"],
        "filter_changes": _filter_diff(a, b),
        "tail_entries_added_in_b": sorted(set(mb) - set(ma)),
        "tail_entries_removed_in_b": sorted(set(ma) - set(mb)),
        "tail_length_changes": {k: {"a": ma[k], "b": mb[k]} for k in sorted(set(ma) & set(mb)) if ma[k] != mb[k]},
        "size_delta_b_minus_a": b["bytes"] - a["bytes"],
    }
    return out


# ---------------------------------------------------------------------------
# Exploratory decoded-preview statistics (macOS ImageIO via `sips`).
# ---------------------------------------------------------------------------

def parse_bmp(data):
    """Parse uncompressed 24/32-bit BMP. Return (width,height,array('f'))."""
    if len(data) < 54 or data[:2] != b"BM":
        raise ValueError("not a BMP")
    pixel_offset = struct.unpack_from("<I", data, 10)[0]
    dib_size = struct.unpack_from("<I", data, 14)[0]
    if dib_size < 40:
        raise ValueError("unsupported BMP DIB header")
    width, height_signed = struct.unpack_from("<ii", data, 18)
    planes, bpp = struct.unpack_from("<HH", data, 26)
    compression = struct.unpack_from("<I", data, 30)[0]
    if width <= 0 or height_signed == 0 or planes != 1 or bpp not in (24, 32):
        raise ValueError("unsupported BMP layout w=%r h=%r bpp=%r" % (width, height_signed, bpp))
    if compression != 0:
        raise ValueError("compressed BMP not expected from sips (compression=%d)" % compression)
    height = abs(height_signed)
    top_down = height_signed < 0
    bytes_pp = bpp // 8
    stride = ((width * bpp + 31) // 32) * 4
    if pixel_offset + stride * height > len(data):
        raise ValueError("truncated BMP pixels")
    # Store bytes in row-major visual order RGB to keep stdlib simple.
    pixels = bytearray(width * height * 3)
    for row in range(height):
        src_row = row if top_down else height - 1 - row
        base = pixel_offset + src_row * stride
        line = data[base:base + width * bytes_pp]
        out = row * width * 3
        if bytes_pp == 3:
            # BGR -> RGB
            pixels[out:out + width * 3:3] = line[2::3]
            pixels[out + 1:out + width * 3:3] = line[1::3]
            pixels[out + 2:out + width * 3:3] = line[0::3]
        else:
            pixels[out:out + width * 3:3] = line[2::4]
            pixels[out + 1:out + width * 3:3] = line[1::4]
            pixels[out + 2:out + width * 3:3] = line[0::4]
    return width, height, pixels


def _percentile(sorted_values, p):
    if not sorted_values:
        return None
    # Nearest-rank-like interpolation on zero-based index.
    idx = (len(sorted_values) - 1) * p / 100.0
    lo = int(math.floor(idx))
    hi = int(math.ceil(idx))
    if lo == hi:
        return sorted_values[lo]
    return sorted_values[lo] * (hi - idx) + sorted_values[hi] * (idx - lo)


def preview_stats_from_bmp(width, height, pixels):
    """Statistics of encoded/sRGB preview values, not linear-light HDR."""
    n = width * height
    sum_r = sum_g = sum_b = 0
    lum_sum = lum_sum2 = 0.0
    chroma_sum = sat_sum = 0.0
    lumas = []
    r = pixels[0::3]
    g = pixels[1::3]
    b = pixels[2::3]
    for i in range(n):
        rr, gg, bb = r[i], g[i], b[i]
        sum_r += rr
        sum_g += gg
        sum_b += bb
        y = 0.2126 * rr + 0.7152 * gg + 0.0722 * bb
        lum_sum += y
        lum_sum2 += y * y
        lumas.append(y)
        mx = max(rr, gg, bb)
        mn = min(rr, gg, bb)
        chroma_sum += mx - mn
        sat_sum += (mx - mn) / mx if mx else 0.0
    mean_y = lum_sum / n
    var_y = max(0.0, lum_sum2 / n - mean_y * mean_y)
    lumas.sort()
    q = lambda p: _percentile(lumas, p)
    return {
        "width": width, "height": height, "pixels": n,
        "value_domain": "decoded display-referred sRGB-encoded RGB 0..255 (not linear light, not HDR gain reconstruction)",
        "mean_rgb": [sum_r / n, sum_g / n, sum_b / n],
        "mean_luma_bt709": mean_y,
        "std_luma_bt709": math.sqrt(var_y),
        "luma_percentiles": {"p01": q(1), "p05": q(5), "p50": q(50), "p95": q(95), "p99": q(99)},
        "mean_chroma_max_minus_min": chroma_sum / n,
        "mean_hsv_saturation": sat_sum / n,
        "dark_fraction_luma_le_2": sum(1 for y in lumas if y <= 2.0) / n,
        "bright_fraction_luma_ge_253": sum(1 for y in lumas if y >= 253.0) / n,
    }


def decode_preview_bmp(path, max_dim=256, sips="sips"):
    """Decode a camera final to a small BMP using macOS sips/ImageIO.

    HEIC in this research is an HEVC tile-grid; ffmpeg CLI exposed per-tile
    streams, whereas sips rendered the primary image correctly. This backend is
    deliberately optional and only for exploratory decoded-SDR previews.
    """
    exe = shutil.which(sips)
    if not exe:
        raise RuntimeError("pixel statistics require macOS sips/ImageIO; not found")
    if max_dim < 16 or max_dim > 4096:
        raise ValueError("max_dim outside 16..4096")
    with tempfile.TemporaryDirectory(prefix="oppo-palette-pixels-") as td:
        out = os.path.join(td, "preview.bmp")
        proc = subprocess.run([exe, "-s", "format", "bmp", "-Z", str(max_dim), str(path), "--out", out],
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        if proc.returncode != 0 or not os.path.exists(out):
            raise RuntimeError("sips decode failed: %s" % proc.stderr.decode("utf-8", "replace")[:500])
        return Path(out).read_bytes()


def pixel_compare(path_a, path_b, max_dim=256):
    wa, ha, pa = parse_bmp(decode_preview_bmp(path_a, max_dim))
    wb, hb, pb = parse_bmp(decode_preview_bmp(path_b, max_dim))
    if (wa, ha) != (wb, hb):
        raise ValueError("decoded preview dimensions differ: %dx%d vs %dx%d" % (wa, ha, wb, hb))
    n = wa * ha
    # Raw bytes are sRGB-encoded preview values. Differences are descriptive,
    # not colorimetric DeltaE and not a HDR/gain-map measurement.
    sum_abs_channel = 0
    sum_r = sum_g = sum_b = 0
    sum_dy = sum_dy2 = 0.0
    dys = []
    changed_gt2 = 0
    for i in range(n):
        dr = pb[i * 3] - pa[i * 3]
        dg = pb[i * 3 + 1] - pa[i * 3 + 1]
        db = pb[i * 3 + 2] - pa[i * 3 + 2]
        sum_abs_channel += abs(dr) + abs(dg) + abs(db)
        sum_r += dr
        sum_g += dg
        sum_b += db
        dy = 0.2126 * dr + 0.7152 * dg + 0.0722 * db
        sum_dy += dy
        sum_dy2 += dy * dy
        dys.append(abs(dy))
        if abs(dr) > 2 or abs(dg) > 2 or abs(db) > 2:
            changed_gt2 += 1
    dys.sort()
    return {
        "a": str(path_a), "b": str(path_b), "b_minus_a": True,
        "scope": "macOS sips decoded SDR preview at max_dim=%d; display-referred values; exploratory only, not native palette formula or HDR gain-map pixels" % max_dim,
        "width": wa, "height": ha, "pixels": n,
        "mean_abs_rgb_channel_delta_0_255": sum_abs_channel / (3.0 * n),
        "mean_delta_rgb_signed": [sum_r / n, sum_g / n, sum_b / n],
        "mean_delta_luma_bt709_signed": sum_dy / n,
        "mean_abs_delta_luma_bt709": sum(dys) / n,
        "rms_delta_luma_bt709": math.sqrt(sum_dy2 / n),
        "abs_delta_luma_percentiles": {"p50": _percentile(dys, 50), "p90": _percentile(dys, 90),
                                       "p95": _percentile(dys, 95), "p99": _percentile(dys, 99)},
        "fraction_pixels_any_channel_abs_delta_gt2": changed_gt2 / n,
        "stats_a": preview_stats_from_bmp(wa, ha, pa),
        "stats_b": preview_stats_from_bmp(wb, hb, pb),
    }


# ---------------------------------------------------------------------------
# Command line
# ---------------------------------------------------------------------------

def _print_inspect(rep):
    fmt = rep["format"]
    print("%s: %d bytes actual=%s sha256=%s classification=%s" %
          (rep.get("path"), rep["bytes"], fmt["actual"], rep.get("sha256"), rep["classification"]))
    if fmt.get("major_brand"):
        print("  brands: major=%s compatible=%s" % (fmt.get("major_brand"), ",".join(fmt.get("compatible_brands", []))))
    if fmt.get("extension_mismatch"):
        print("  WARNING extension .%s conflicts with actual %s" % (fmt.get("extension"), fmt["actual"]))
    t = rep["tail"]
    if t.get("tag"):
        print("  tail: tag=%s footer@%d footer_value=%d json=%d B entries=%d contiguous=%s" %
              (t["tag"], t["footer_offset"], t["footer_value"], t.get("manifest_length", -1),
               len(t.get("entries", [])), t.get("payload_contiguous_to_manifest")))
        for e in sorted(t["entries"], key=lambda x: x["start"]):
            suffix = ""
            if e["name"] == "filter.info" and rep.get("filter"):
                f = rep["filter"]
                suffix = " v%s palette=%s algo=%s mask=%s" % (f.get("version"), f.get("isPalette"), f.get("paletteAlgoUsed"), f.get("portraitMaskUsed"))
            print("    %-28s %9d B @ %d%s" % (e["name"], e["length"], e["start"], suffix))
    else:
        for msg in t.get("errors", []):
            print("  tail error:", msg)
    f = rep.get("filter")
    if f:
        print("  filter.info:")
        for k in ("version", "intensity", "srcOrientation", "srcMirror", "softLightEnable",
                  "softLightType", "filterEnable", "filterType", "colorTemperature",
                  "luxIndex", "filterSaturation", "isPalette", "paletteAlgoUsed",
                  "portraitMaskUsed", "filterTone", "captureMode", "avgLuma@216",
                  "brightLuma@220", "darkLuma@224"):
            if k in f:
                print("    %-20s %r" % (k, f[k]))
    ge = rep.get("gallery_edit")
    if ge:
        print("  gallery edit project (wtmk): effectName=%r version=%r" %
              (ge.get("effectName"), ge.get("effect_version")))
        args = ge.get("arguments")
        if isinstance(args, dict):
            # Print the editing-relevant values compactly; no license/path clutter.
            keep = {k: v for k, v in args.items()
                    if k not in ("meicam_licence_file_path", "global_key_cache_keyword", "global_key_execute_command")}
            print("    saved arguments:", json.dumps(keep, ensure_ascii=False, sort_keys=True))
        print("    save_option:", json.dumps(ge.get("edit.project.save_option"), ensure_ascii=False))


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = parser.add_subparsers(dest="cmd", required=True)
    pi = sub.add_parser("inspect")
    pi.add_argument("files", nargs="+")
    pi.add_argument("--json", action="store_true")
    pv = sub.add_parser("validate")
    pv.add_argument("files", nargs="+")
    pv.add_argument("--json", action="store_true")
    pv.add_argument("--strict", action="store_true", help="treat warnings as failure")
    pd = sub.add_parser("diff")
    pd.add_argument("a")
    pd.add_argument("b")
    pd.add_argument("--json", action="store_true")
    pp = sub.add_parser("pixel-compare")
    pp.add_argument("a")
    pp.add_argument("b")
    pp.add_argument("--max-dim", type=int, default=256)
    pp.add_argument("--json", action="store_true")
    ps = sub.add_parser("pixel-stats")
    ps.add_argument("file")
    ps.add_argument("--max-dim", type=int, default=256)
    ps.add_argument("--json", action="store_true")
    a = parser.parse_args(argv)

    if a.cmd == "inspect":
        if a.json:
            reps = [inspect_file(p) for p in a.files]
            print(json.dumps(reps, ensure_ascii=False, indent=2))
        else:
            for p in a.files:
                _print_inspect(inspect_file(p))
        return 0
    if a.cmd == "validate":
        results = []
        for p in a.files:
            rep, vr = validate_file(p, strict=a.strict)
            results.append(vr)
            if not a.json:
                ok = vr["strict_valid"] if a.strict else vr["valid"]
                print("%s: %s [%s] errors=%d warnings=%d" %
                      (p, "PASS" if ok else "FAIL", vr["classification"], len(vr["errors"]), len(vr["warnings"])))
                for e in vr["errors"]:
                    print("  ERROR %s: %s" % (e["code"], e["message"]))
                for w in vr["warnings"]:
                    print("  WARN  %s: %s" % (w["code"], w["message"]))
                for i in vr["info"]:
                    print("  note  %s: %s" % (i["code"], i["message"]))
        if a.json:
            print(json.dumps(results if len(results) != 1 else results[0], ensure_ascii=False, indent=2))
        return 0 if all((r["strict_valid"] if a.strict else r["valid"]) for r in results) else 1
    if a.cmd == "diff":
        d = diff_reports(inspect_file(a.a), inspect_file(a.b))
        if a.json:
            print(json.dumps(d, ensure_ascii=False, indent=2))
        else:
            print("A: %s (%d B, %s, %s)" % (a.a, d["a"]["bytes"], d["a"]["actual"], d["a"]["classification"]))
            print("B: %s (%d B, %s, %s)" % (a.b, d["b"]["bytes"], d["b"]["actual"], d["b"]["classification"]))
            print("size delta B-A: %+d B" % d["size_delta_b_minus_a"])
            if d["format_changed"]:
                print("format changed: %s -> %s" % (d["a"]["actual"], d["b"]["actual"]))
            print("filter.info changes:")
            for k, v in d["filter_changes"].items():
                print("  %-20s %r -> %r" % (k, v["a"], v["b"]))
            print("tail entries added in B: %s" % d["tail_entries_added_in_b"])
            print("tail entries removed in B: %s" % d["tail_entries_removed_in_b"])
            print("tail payload length changes: %s" % d["tail_length_changes"])
        return 0
    if a.cmd == "pixel-stats":
        w, h, px = parse_bmp(decode_preview_bmp(a.file, a.max_dim))
        st = preview_stats_from_bmp(w, h, px)
        if a.json:
            print(json.dumps(st, ensure_ascii=False, indent=2))
        else:
            print("%s: %dx%d meanRGB=%s meanY=%.3f stdY=%.3f p50Y=%.3f meanChroma=%.3f meanHSV_S=%.4f dark=%.4f bright=%.4f" %
                  (a.file, w, h, [round(x, 3) for x in st["mean_rgb"]], st["mean_luma_bt709"], st["std_luma_bt709"],
                   st["luma_percentiles"]["p50"], st["mean_chroma_max_minus_min"], st["mean_hsv_saturation"],
                   st["dark_fraction_luma_le_2"], st["bright_fraction_luma_ge_253"]))
        return 0
    if a.cmd == "pixel-compare":
        res = pixel_compare(a.a, a.b, a.max_dim)
        if a.json:
            print(json.dumps(res, ensure_ascii=False, indent=2))
        else:
            print("scope:", res["scope"])
            print("A meanY=%.3f meanRGB=%s" % (res["stats_a"]["mean_luma_bt709"], [round(x, 3) for x in res["stats_a"]["mean_rgb"]]))
            print("B meanY=%.3f meanRGB=%s" % (res["stats_b"]["mean_luma_bt709"], [round(x, 3) for x in res["stats_b"]["mean_rgb"]]))
            print("B-A: meanRGBdelta=%s meanYdelta=%+.4f meanAbsRGBdelta=%.4f meanAbsYdelta=%.4f rmsYdelta=%.4f >2pixelFraction=%.4f" %
                  ([round(x, 4) for x in res["mean_delta_rgb_signed"]], res["mean_delta_luma_bt709_signed"],
                   res["mean_abs_rgb_channel_delta_0_255"], res["mean_abs_delta_luma_bt709"], res["rms_delta_luma_bt709"],
                   res["fraction_pixels_any_channel_abs_delta_gt2"]))
        return 0
    return 2


if __name__ == "__main__":
    sys.exit(main())
