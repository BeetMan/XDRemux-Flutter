#!/usr/bin/env python3
"""Isolated QuickTime `moov` dissector for Apple Live Photo MOV research.

Proposal: docs/research/proposals/04-apple-live-photo-styles3-mov.md (Step 1).
Research-only tool: lives under tools/research/, never linked into the
production crates. Reads a .mov, prints the top-level box inventory, the
movie-level `meta` keys, and one summary line per `trak` (handler, codec,
tagc / mebx key identity, sample count, first-sample payload decode for
`mebx` metadata tracks).

Usage:
    live_photo_moov_dump.py FILE.mov [FILE2.mov ...] [--samples N]
    live_photo_moov_dump.py --json OUT.json FILE.mov [...]
"""
import argparse
import json
import plistlib
import struct
import sys

CONTAINER = {b"moov", b"trak", b"mdia", b"minf", b"stbl", b"edts", b"udta",
             b"meta", b"ilst", b"dinf", b"tref", b"gmhd", b"stsd"}


def boxes(buf, start, end):
    out = []
    pos = start
    while pos + 8 <= end:
        size, kind = struct.unpack_from(">I4s", buf, pos)
        hdr = 8
        if size == 1:
            size = struct.unpack_from(">Q", buf, pos + 8)[0]
            hdr = 16
        elif size == 0:
            size = end - pos
        if size < hdr or pos + size > end:
            break
        out.append((pos, size, kind, hdr))
        pos += size
    return out


def child(buf, parent, kind):
    for pos, size, k, hdr in boxes(buf, parent[0] + parent[3], parent[0] + parent[1]):
        if k == kind:
            return (pos, size, k, hdr)
    return None


def handler_type(buf, trak):
    mdia = child(buf, trak, b"mdia")
    if not mdia:
        return b"????"
    hdlr = child(buf, mdia, b"hdlr")
    if not hdlr:
        return b"????"
    return bytes(buf[hdlr[0] + 8 + 8: hdlr[0] + 8 + 12])


def tkhd_info(buf, trak):
    t = child(buf, trak, b"tkhd")
    if not t:
        return {}
    p = t[0] + t[3]  # payload: version/flags at p
    ver = buf[p]
    if ver == 1:  # ctime/mtime are u64: tid@20, duration@28, matrix@52
        tid, dur = struct.unpack_from(">IQ", buf, p + 20)
        mat_at = p + 52
    else:  # v0: tid@12, duration@20, matrix@40
        tid, dur = struct.unpack_from(">II", buf, p + 12)[:1] + \
            struct.unpack_from(">I", buf, p + 20)
        mat_at = p + 40
    w, h = struct.unpack_from(">II", buf, mat_at + 36)
    return {"id": tid, "duration": dur, "width": w / 65536, "height": h / 65536}


def mdhd_timescale(buf, trak):
    mdia = child(buf, trak, b"mdia")
    m = child(buf, mdia, b"mdhd") if mdia else None
    if not m:
        return None
    p = m[0] + m[3]
    return struct.unpack_from(">I", buf, p + (20 if buf[p] == 1 else 12))[0]


def stsd_entries(buf, trak):
    mdia = child(buf, trak, b"mdia")
    minf = child(buf, mdia, b"minf") if mdia else None
    stbl = child(buf, minf, b"stbl") if minf else None
    stsd = child(buf, stbl, b"stsd") if stbl else None
    if not stsd:
        return []
    p = stsd[0] + stsd[3] + 8  # skip version/flags(4) + entry_count(4)
    entries = []
    for _ in range(struct.unpack_from(">I", buf, stsd[0] + stsd[3] + 4)[0]):
        if p + 8 > stsd[0] + stsd[1]:
            break
        size, kind = struct.unpack_from(">I4s", buf, p)
        extra = []
        codec = kind.decode("latin1")
        if kind in (b"hvc1", b"hev1", b"avc1", b"mp4v", b"png ", b"jpeg"):
            w, h = struct.unpack_from(">HH", buf, p + 32)
            extra.append(f"{w}x{h}")
            child_at = p + 86  # visual sample entry fixed fields
        elif kind == b"mebx":
            child_at = p + 16  # 8 header + 6 reserved + 2 dref
        else:
            child_at = p + size  # unknown layout: no child scan
        for pos, sz, k, hdr in boxes(buf, child_at, p + size):
            if k == b"colr":
                extra.append("colr:" + buf[pos + hdr:pos + sz].hex())
            elif k == b"logs":
                extra.append("logs:" + bytes(buf[pos + hdr:pos + sz]).decode("latin1"))
            elif k == b"hvcC":
                extra.append(f"hvcC:{sz - hdr}B")
            elif k == b"keys":
                # mebx stsd keys atom: child atoms named by index bytes.
                kb = buf[pos + hdr: pos + sz]
                names = []
                q = 4  # skip entry count
                while q + 8 <= len(kb):
                    ksz, = struct.unpack_from(">I", kb, q)
                    if ksz < 8 or q + ksz > len(kb):
                        break
                    body = kb[q + 8: q + ksz]
                    # Key atom body: nested keyd box whose payload is
                    # b"mdta" + dotted key name.
                    at = body.find(b"mdta")
                    if at >= 0:
                        tail = body[at + 4:]
                        # Key name ends at the next box header (dtyp).
                        end = len(tail)
                        for marker in (b"dtyp", b"sdpd", b"setu"):
                            j = tail.find(marker)
                            if j > 0:
                                end = min(end, j - 4)
                        names.append(tail[:end].decode("utf-8", "replace"))
                    q += ksz
                extra.append("mebx-keys:" + ",".join(names))
                extra.append("mebx-stsd-hex:" + bytes(buf[p:p + size]).hex())
        entries.append((codec, extra))
        p += size
    return entries


def sample_table(buf, trak):
    mdia = child(buf, trak, b"mdia")
    minf = child(buf, mdia, b"minf") if mdia else None
    stbl = child(buf, minf, b"stbl") if minf else None
    if not stbl:
        return {}
    info = {}
    stsz = child(buf, stbl, b"stsz")
    if stsz:
        p = stsz[0] + stsz[3]
        const, count = struct.unpack_from(">II", buf, p + 4)
        info["samples"] = count
        if const:
            info["const_size"] = const
    stco = child(buf, stbl, b"stco") or child(buf, stbl, b"co64")
    if stco:
        info["chunk_box"] = stco[2].decode()
    return info


def first_samples(buf, trak, n=1):
    """Return the first n sample byte strings via stsz/stco (single chunk assumed
    for small tracks; multi-chunk handled by walking stsc-less concat order)."""
    mdia = child(buf, trak, b"mdia")
    minf = child(buf, mdia, b"minf") if mdia else None
    stbl = child(buf, minf, b"stbl") if minf else None
    if not stbl:
        return []
    stsz = child(buf, stbl, b"stsz")
    stco = child(buf, stbl, b"stco") or child(buf, stbl, b"co64")
    if not stsz or not stco:
        return []
    p = stsz[0] + stsz[3]  # version/flags at p, const_size p+4, count p+8
    const, count = struct.unpack_from(">II", buf, p + 4)
    sizes = [const] * count if const else [
        struct.unpack_from(">I", buf, p + 12 + 4 * i)[0] for i in range(count)]
    cp = stco[0] + stco[3] + 4
    nchunks = struct.unpack_from(">I", buf, stco[0] + stco[3] + 4)[0]
    fmt = ">Q" if stco[2] == b"co64" else ">I"
    offs = [struct.unpack_from(fmt, buf, cp + 4 + struct.calcsize(fmt) * i)[0]
            for i in range(nchunks)]
    # stsc walk: (first_chunk, samples_per_chunk, desc_idx) runs.
    per_chunk = []
    stsc = child(buf, stbl, b"stsc")
    if stsc:
        sp = stsc[0] + stsc[3]
        runs = struct.unpack_from(">I", buf, sp + 4)[0]
        entries = [struct.unpack_from(">III", buf, sp + 8 + 12 * i) for i in range(runs)]
        for ci in range(1, nchunks + 1):
            rate = entries[0][1]
            for fc, spc, _ in entries:
                if fc <= ci:
                    rate = spc
            per_chunk.append(rate)
    else:
        per_chunk = [count] * nchunks
    out = []
    idx = 0
    for ci, off in enumerate(offs):
        if idx >= count or len(out) >= n:
            break
        cur = off
        for _ in range(per_chunk[ci]):
            if idx >= count:
                break
            out.append(bytes(buf[cur:cur + sizes[idx]]))
            cur += sizes[idx]
            idx += 1
            if len(out) >= n:
                break
    return out


def tref_codes(buf, trak):
    tr = child(buf, trak, b"tref")
    if not tr:
        return []
    refs = []
    for pos, size, k, hdr in boxes(buf, tr[0] + tr[3], tr[0] + tr[1]):
        ids = [struct.unpack_from(">I", buf, pos + hdr + 4 * i)[0]
               for i in range((size - hdr) // 4)]
        refs.append(f"{k.decode()}:{ids}")
    return refs


def tagc_value(buf, trak):
    udta = child(buf, trak, b"udta")
    if not udta:
        return None
    t = child(buf, udta, b"tagc")
    if not t:
        return None
    return bytes(buf[t[0] + t[3]: t[0] + t[1]]).decode("utf-8", "replace")


def decode_mebx(sample):
    """mebx sample = u32 total_len, u32 1, payload (see live_photo_styles.rs
    mebx_sample). Payload is usually a bplist."""
    if len(sample) >= 8:
        total, one = struct.unpack_from(">II", sample, 0)
        if total == len(sample) and one == 1:
            payload = sample[8:]
        else:
            payload = sample
    else:
        payload = sample
    if payload[:8] == b"bplist00":
        try:
            v = plistlib.loads(payload)
            return {"plist_keys": sorted(v.keys()) if isinstance(v, dict) else type(v).__name__,
                    "plist": _plist_safe(v)}
        except Exception as e:  # noqa: BLE001
            return {"plist_error": str(e), "hex_head": payload[:64].hex()}
    return {"len": len(payload), "hex_head": payload[:64].hex()}


def _plist_safe(v, depth=0):
    if depth > 3:
        return "<deep>"
    if isinstance(v, dict):
        return {k: _plist_safe(x, depth + 1) for k, x in v.items()}
    if isinstance(v, (list, tuple)):
        return [_plist_safe(x, depth + 1) for x in v[:8]] + (["..."] if len(v) > 8 else [])
    if isinstance(v, bytes):
        return f"<data {len(v)}B head={v[:16].hex()}>"
    return v


def meta_children(buf, meta):
    # QuickTime `meta` here carries no version/flags: children start at the
    # payload (matches live_photo_styles.rs merge_movie_meta).
    return boxes(buf, meta[0] + meta[3], meta[0] + meta[1])


def movie_meta(buf, moov):
    meta = child(buf, moov, b"meta")
    if not meta:
        return {}
    meta_kids = {k: (pos, size, k, hdr) for pos, size, k, hdr in meta_children(buf, meta)}
    keys_box = meta_kids.get(b"keys")
    ilst = meta_kids.get(b"ilst")
    names = []
    if keys_box:
        # FullBox payload: version/flags(4) + entry_count(4) + entries.
        p = keys_box[0] + keys_box[3] + 8
        count, = struct.unpack_from(">I", buf, keys_box[0] + keys_box[3] + 4)
        for _ in range(count):
            sz, = struct.unpack_from(">I", buf, p)
            names.append(bytes(buf[p + 4: p + sz]).decode("utf-8", "replace"))
            p += sz
    values = {}
    if ilst:
        for pos, size, k, hdr in boxes(buf, ilst[0] + ilst[3], ilst[0] + ilst[1]):
            idx = int.from_bytes(k, "big")
            data = child(buf, (pos, size, k, hdr), b"data")
            if data and 1 <= idx <= len(names):
                p = data[0] + data[3]
                typ, _loc = struct.unpack_from(">II", buf, p)
                raw = bytes(buf[p + 8: data[0] + data[1]])
                values[names[idx - 1]] = {"type": typ, "hex": raw.hex(),
                                          "ascii": raw.decode("utf-8", "replace") if len(raw) <= 64 else raw[:64].decode("utf-8", "replace") + "..."}
    return values


def analyse(path, n_samples=1):
    buf = open(path, "rb").read()
    top = boxes(buf, 0, len(buf))
    result = {
        "file": path,
        "size": len(buf),
        "top_boxes": [(k.decode("latin1"), s) for _, s, k, _ in top],
        "tracks": [],
    }
    moov = next((b for b in top if b[2] == b"moov"), None)
    if not moov:
        result["error"] = "no moov"
        return result
    result["movie_meta"] = movie_meta(buf, moov)
    mvhd = child(buf, moov, b"mvhd")
    if mvhd:
        p = mvhd[0] + mvhd[3]
        result["movie_timescale"] = struct.unpack_from(
            ">I", buf, p + (20 if buf[p] == 1 else 12))[0]
    for pos, size, k, hdr in boxes(buf, moov[0] + moov[3], moov[0] + moov[1]):
        if k != b"trak":
            continue
        trak = (pos, size, k, hdr)
        tk = tkhd_info(buf, trak)
        entry = {
            "id": tk.get("id"),
            "handler": handler_type(buf, trak).decode("latin1"),
            "tkhd_w": tk.get("width"), "tkhd_h": tk.get("height"),
            "timescale": mdhd_timescale(buf, trak),
            "stsd": stsd_entries(buf, trak),
            "tref": tref_codes(buf, trak),
            "tagc": tagc_value(buf, trak),
            **sample_table(buf, trak),
        }
        codec = entry["stsd"][0][0] if entry["stsd"] else None
        if codec == "mebx":
            entry["sample_decode"] = [decode_mebx(s) for s in first_samples(buf, trak, n_samples)]
        result["tracks"].append(entry)
    return result


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("files", nargs="+")
    ap.add_argument("--samples", type=int, default=1)
    ap.add_argument("--json", dest="json_out")
    args = ap.parse_args()
    results = [analyse(f, args.samples) for f in args.files]
    if args.json_out:
        with open(args.json_out, "w") as fh:
            json.dump(results, fh, indent=1, ensure_ascii=False, default=str)
        print(f"wrote {args.json_out}", file=sys.stderr)
    for r in results:
        print(f"\n=== {r['file']} ({r['size']}B) top={[t for t, _ in r['top_boxes']]}")
        print(f"movie_timescale={r.get('movie_timescale')}")
        print("movie meta keys:")
        for k, v in r.get("movie_meta", {}).items():
            print(f"  {k}  type={v['type']} hex={v['hex'][:48]} ascii={v['ascii']!r}")
        for t in r["tracks"]:
            print(f"  trak id={t['id']} handler={t['handler']} stsd={t['stsd']} "
                  f"tagc={t['tagc']!r} tref={t['tref']} ts={t['timescale']} "
                  f"samples={t.get('samples')} tkhd={t['tkhd_w']}x{t['tkhd_h']}")
            if "sample_decode" in t:
                print(f"      mebx sample[0]: {json.dumps(t['sample_decode'][0], default=str)[:600]}")


if __name__ == "__main__":
    main()
