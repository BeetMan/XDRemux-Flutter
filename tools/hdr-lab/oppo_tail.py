#!/usr/bin/env python3
"""OPPO 兼容标记（QTI 尾部）提取 / 裁剪 / 注入工具。

研究分支专用：共享管线拒绝把 ISO 标准源导出成 OPPO 兼容 HEIC，所以「OPPO 兼容标记
是否就是 ColorOS 点亮 HDR 的充分条件」只能靠手工构造容器来验证。本工具做三件事：

* `list`    —— 列出某个文件尾部清单里的条目（名称 / 长度 / 载荷偏移）；
* `extract` —— 把 donor 文件的尾部（从 `QTI ` 盒头到文件末尾）原样导出；
* `inject`  —— 把尾部注入目标文件，可选把若干条目名在清单里「中和」
                （把名字首字节改成 `x`，与 Rust 侧 `neutralize_named_tail_entries`
                一致：载荷与偏移都不动，只让读端认不出该条目）。

注入位置默认是「最后一个 `mpvd` 之前」：Google Motion Photo 用
`Container:Directory` 的 `Item:Length` 从文件末尾反推视频，尾部若追加在视频之后，
视频就定位不到了；插在 `mdat` 与 `mpvd` 之间则两边都保持有效。

    python3 tools/hdr-lab/oppo_tail.py list --file out_oppo-heic.heic
    python3 tools/hdr-lab/oppo_tail.py extract --donor out_oppo-heic.heic --out tail.bin
    python3 tools/hdr-lab/oppo_tail.py inject --target motion.heic --tail tail.bin \
        --neutralize local.hdr.linear.mask --out variant.heic
"""
import argparse
import json
import struct
import sys
from pathlib import Path

QTI_MARKERS = (b"QTI Debug", b"QTI ")
MOTION_TRAILER_BOX = b"mpvd"


def find_tail_start(data: bytes) -> int:
    """尾部起点：`QTI ` 标记前 4 字节（盒尺寸头）。"""
    for marker in QTI_MARKERS:
        pos = data.find(marker)
        if pos >= 4:
            return pos - 4
    raise SystemExit("no QTI tail in this file")


def parse_manifest(tail: bytes):
    """定位尾部清单 JSON，返回 (条目, json_start, json_end)。

    Rust 侧 `parse_manifest` 取整段数据里最后一个 `[{`；尾部后面还跟着 Motion Photo
    视频时，视频里的随机字节可能冒充 `[{`，所以这里优先用 `jxrs` 页脚锚定：
    页脚之前的最后一个 `]` 与它之前最后一个 `[`。
    """
    footer = tail.rfind(b"\x00jxrsq")
    if footer < 0:
        footer = tail.rfind(b"\x00jxrs")
    if footer >= 0:
        json_end = tail.rfind(b"]", 0, footer)
        json_start = tail.rfind(b"[", 0, json_end) if json_end >= 0 else -1
        if json_start >= 0 and tail[json_start : json_start + 2] == b"[{":
            return json.loads(tail[json_start : json_end + 1].decode("utf-8")), json_start, json_end + 1
    json_start = tail.rfind(b"[{")
    if json_start < 0:
        raise SystemExit("no tail manifest found")
    json_end = tail.find(b"]", json_start)
    if json_end < 0:
        raise SystemExit("unterminated tail manifest")
    entries = json.loads(tail[json_start : json_end + 1].decode("utf-8"))
    return entries, json_start, json_end + 1


def entry_payload(tail: bytes, entries, json_start: int, name: str):
    """条目载荷 = `json_start - offset` 起、length 字节（与 OPPO 读法一致）。"""
    for entry in entries:
        if entry.get("name") == name:
            start = json_start - int(entry["offset"])
            end = start + int(entry["length"])
            if start < 0 or end > len(tail):
                return None
            return tail[start:end]
    return None


def neutralize(tail: bytes, names) -> bytes:
    """清单里把条目名首字节改成 `x`，载荷与偏移保持不变。"""
    _, json_start, json_end = parse_manifest(tail)
    result = bytearray(tail)
    for name in names:
        needle = name.encode("utf-8")
        window = tail[json_start:json_end]
        relative = window.find(needle)
        if relative < 0:
            raise SystemExit(f"entry not found in manifest: {name}")
        result[json_start + relative] = ord("x")
    return bytes(result)


def top_level_boxes(data: bytes):
    boxes = []
    pos = 0
    while pos + 8 <= len(data):
        size, kind = struct.unpack(">I4s", data[pos : pos + 8])
        header = 8
        if size == 1:
            size = struct.unpack(">Q", data[pos + 8 : pos + 16])[0]
            header = 16
        elif size == 0:
            size = len(data) - pos
        boxes.append((pos, size, kind))
        pos += size
    return boxes


def inject_offset(data: bytes, placement: str) -> int:
    if placement == "eof":
        return len(data)
    trailers = [offset for offset, _, kind in top_level_boxes(data) if kind == MOTION_TRAILER_BOX]
    if trailers:
        return trailers[-1]
    return len(data)


def command_list(arguments):
    data = arguments.file.read_bytes()
    start = find_tail_start(data)
    tail = data[start:]
    entries, json_start, _ = parse_manifest(tail)
    report = {
        "file": str(arguments.file),
        "tailStart": start,
        "tailLength": len(tail),
        "manifestStart": json_start,
        "entries": [
            {
                "name": entry.get("name"),
                "length": entry.get("length"),
                "offset": entry.get("offset"),
                "payloadOffsetInTail": json_start - int(entry["offset"]),
            }
            for entry in entries
        ],
    }
    print(json.dumps(report, ensure_ascii=False, indent=1))


def command_extract(arguments):
    data = arguments.donor.read_bytes()
    start = find_tail_start(data)
    arguments.out.write_bytes(data[start:])
    print(f"tail {len(data) - start} bytes from {arguments.donor} → {arguments.out}")


def command_inject(arguments):
    target = arguments.target.read_bytes()
    tail = arguments.tail.read_bytes()
    if arguments.neutralize:
        tail = neutralize(tail, arguments.neutralize)
    at = inject_offset(target, arguments.placement)
    arguments.out.write_bytes(target[:at] + tail + target[at:])
    entries, _, _ = parse_manifest(tail)
    print(
        f"injected {len(tail)} bytes at {at} ({arguments.placement}) → {arguments.out}\n"
        f"entries: {', '.join(str(e.get('name')) for e in entries)}"
        + (f"\nneutralized: {', '.join(arguments.neutralize)}" if arguments.neutralize else "")
    )


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    sub = parser.add_subparsers(dest="command", required=True)

    listing = sub.add_parser("list", help="list tail entries of a file")
    listing.add_argument("--file", type=Path, required=True)
    listing.set_defaults(handler=command_list)

    extract = sub.add_parser("extract", help="export the raw tail of a donor file")
    extract.add_argument("--donor", type=Path, required=True)
    extract.add_argument("--out", type=Path, required=True)
    extract.set_defaults(handler=command_extract)

    inject = sub.add_parser("inject", help="inject a tail into a target file")
    inject.add_argument("--target", type=Path, required=True)
    inject.add_argument("--tail", type=Path, required=True)
    inject.add_argument("--out", type=Path, required=True)
    inject.add_argument("--neutralize", action="append", default=[],
                        help="entry name to neutralize in the manifest (repeatable)")
    inject.add_argument("--placement", choices=("before-mpvd", "eof"), default="before-mpvd")
    inject.set_defaults(handler=command_inject)

    arguments = parser.parse_args()
    arguments.handler(arguments)


if __name__ == "__main__":
    sys.exit(main())
