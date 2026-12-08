#!/usr/bin/env python3

# 历史文档，勿当现状。归档日期：2026-12-08；原始写作日期与适用范围见同名 Markdown。
# 注意：该脚本保留研究现场状态，infe 解析的已知偏移问题未在归档时修复。
"""Read-only HEIF Styles/Portrait graph inventory (research R1).

Parses the ISOBMFF meta box of a HEIC and dumps the item graph:
item info (types / names / URNs), item locations, item references,
and associated properties. Used to document the structure the Rust
writer must reproduce. No modification of any file.

Usage: python3 heif_graph_inventory-20260817.py <file.heic>
"""
import struct
import sys


def fourcc(data, off):
    return data[off:off + 4].decode("latin1")


def walk_boxes(data, start, end, depth, out):
    off = start
    while off + 8 <= end:
        size = struct.unpack(">I", data[off:off + 4])[0]
        btype = fourcc(data, off + 4)
        header = 8
        if size == 1:
            size = struct.unpack(">Q", data[off + 8:off + 16])[0]
            header = 16
        elif size == 0:
            size = end - off
        if size < header or off + size > end:
            out.append("  " * depth + f"!! bad box {btype} size={size}")
            return
        yield (off, size, header, btype, depth)
        off += size


def dump(data):
    lines = []
    # locate meta box in moov-free area: HEIF keeps meta at file level or in moov
    for off, size, header, btype, depth in walk_boxes(data, 0, len(data), 0, lines):
        lines.append(f"{btype} @{off} size={size}")
        if btype == "meta":
            dump_meta(data, off + header + 4, off + size, 1, lines)  # skip version/flags
    return lines


def dump_meta(data, start, end, depth, lines):
    for off, size, header, btype, d in walk_boxes(data, start, end, depth, lines):
        pad = "  " * d
        lines.append(f"{pad}{btype} @{off} size={size}")
        body = off + header
        if btype == "iinf":
            dump_iinf(data, body, off + size, d + 1, lines)
        elif btype == "iloc":
            dump_iloc(data, body, off + size, d + 1, lines)
        elif btype == "iref":
            dump_iref(data, body, off + size, d + 1, lines)
        elif btype == "iprp":
            dump_iprp(data, body, off + size, d + 1, lines)


def dump_iinf(data, start, end, depth, lines):
    # iinf: version/flags(4) entry-count(2) [v0] then infe boxes
    for off, size, header, btype, d in walk_boxes(data, start + 6, end, depth, lines):
        if btype != "infe":
            continue
        body = off + header
        version = data[body]
        if version >= 2:
            if version == 2:
                item_id = struct.unpack(">H", data[body + 4:body + 6])[0]
                p = body + 12
            else:
                item_id = struct.unpack(">I", data[body + 4:body + 8])[0]
                p = body + 14
            itype = fourcc(data, p)
            name_end = data.index(0, p + 4)
            name = data[p + 4:name_end].decode("latin1", "replace")
            pad = "  " * d
            extra = ""
            if itype == "mime":
                ct_end = data.index(0, name_end + 1)
                content_type = data[name_end + 1:ct_end].decode("latin1", "replace")
                extra = f" content_type={content_type}"
            lines.append(f"{pad}item {item_id}: type={itype} name={name!r}{extra}")


def dump_iloc(data, start, end, depth, lines):
    version = data[start]
    offset_size = data[start + 4] >> 4
    length_size = data[start + 4] & 0xF
    base_offset_size = data[start + 5] >> 4
    index_size = (data[start + 5] >> 4) if version in (1, 2) else 0
    item_count_pos = start + 6
    if version < 2:
        item_count = struct.unpack(">H", data[item_count_pos:item_count_pos + 2])[0]
        p = item_count_pos + 2
    else:
        item_count = struct.unpack(">I", data[item_count_pos:item_count_pos + 4])[0]
        p = item_count_pos + 4
    pad = "  " * depth

    def read_int(pos, size):
        if pos < 0 or pos + size > len(data) or size > 8:
            return 0
        return int.from_bytes(data[pos:pos + size], "big") if size else 0

    for _ in range(item_count):
        if version < 2:
            item_id = struct.unpack(">H", data[p:p + 2])[0]
            p += 2
        else:
            item_id = struct.unpack(">I", data[p:p + 4])[0]
            p += 4
        if version in (1, 2):
            p += 2  # construction method
        p += 2  # data reference index
        base_offset = read_int(p, base_offset_size)
        p += base_offset_size
        extent_count = struct.unpack(">H", data[p:p + 2])[0]
        p += 2
        extents = []
        if extent_count > 64 or p > len(data):
            lines.append(f"{pad}iloc item {item_id}: !! suspicious extent_count={extent_count}")
            return
        for _ in range(extent_count):
            if index_size:
                p += index_size
            extent_offset = read_int(p, offset_size) + base_offset
            p += offset_size
            extent_length = read_int(p, length_size)
            p += length_size
            extents.append((extent_offset, extent_length))
        lines.append(f"{pad}iloc item {item_id}: extents={extents}")


def dump_iref(data, start, end, depth, lines):
    # iref is a FullBox: skip 4 bytes version/flags before children.
    off = start + 4
    pad = "  " * depth
    while off + 8 <= end:
        size = struct.unpack(">I", data[off:off + 4])[0]
        btype = fourcc(data, off + 4)
        if size < 8:
            lines.append(f"{pad}!! bad iref entry {btype} size={size}")
            return
        body = off + 8
        from_id = struct.unpack(">H", data[body:body + 2])[0]
        ref_count = struct.unpack(">H", data[body + 2:body + 4])[0]
        to_ids = [
            struct.unpack(">H", data[body + 4 + i * 2:body + 6 + i * 2])[0]
            for i in range(ref_count)
        ]
        lines.append(f"{pad}{btype}: {from_id} -> {to_ids}")
        off += size


def dump_iprp(data, start, end, depth, lines):
    for off, size, header, btype, d in walk_boxes(data, start, end, depth, lines):
        pad = "  " * d
        if btype == "ipco":
            idx = 0
            for off2, size2, header2, btype2, d2 in walk_boxes(
                    data, off + header, off + size, d + 1, lines):
                idx += 1
                desc = ""
                body2 = off2 + header2
                if btype2 == "auxC":
                    urn_end = data.index(0, body2 + 4)
                    desc = "urn=" + data[body2 + 4:urn_end].decode("latin1", "replace")
                elif btype2 == "hvcC":
                    desc = f"profile={(data[body2 + 1] >> 1) & 0x1f} tier={(data[body2 + 1]) & 1}"
                lines.append(f"{pad}property #{idx}: {btype2} {desc}")
        elif btype == "ipma":
            # ipma is a FullBox: version/flags(4) then entry_count(4).
            entry_count = struct.unpack(">I", data[off + header + 4:off + header + 8])[0]
            p = off + header + 8
            pad2 = "  " * (d + 1)
            if entry_count > 4096 or p > len(data):
                lines.append(f"{pad}ipma: !! suspicious entry_count={entry_count}")
                return
            for _ in range(entry_count):
                if p + 3 > len(data):
                    return
                item_id = struct.unpack(">H", data[p:p + 2])[0]
                p += 2
                assoc_count = data[p]
                p += 1
                props = []
                for _ in range(assoc_count):
                    flag = data[p] & 0x80
                    prop = data[p] & 0x7F
                    props.append(prop)
                    p += 1
                lines.append(f"{pad2}ipma item {item_id}: properties={props}")


if __name__ == "__main__":
    data = open(sys.argv[1], "rb").read()
    print(f"# {sys.argv[1]} ({len(data)} bytes)")
    for line in dump(data):
        print(line)
