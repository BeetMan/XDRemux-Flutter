#!/usr/bin/env python3
"""OPPO/ColorOS 全量 OTA（update_engine payload.bin）只读解析与分区提取。

只用 Python 3 标准库，不依赖 protobuf / payload_dumper。研究对象是
ColorOS 全量包的 manifest，实测有两点与 AOSP `update_metadata.proto` 不同：

1. 分区数组在 protobuf 的 **field 13**（AOSP 是 field 2）；
   `PartitionUpdate.new_partition_info` 在 **7**、`operations` 在 **8**。
2. 数据区起点 = `24 + manifest_size + 267`。多出的 267 字节是一个
   protobuf 头；不跳过它，lzma 会「解压成功但得到垃圾」。

分区镜像实际是 EROFS（magic `0xE0F5E1E2` @ 1024），manifest 里却写 ext4，
解出后需用 `fsck.erofs --extract=DIR` 再展开。

用法：
    python3 oppo_payload_extract.py list payload.bin
    python3 oppo_payload_extract.py extract payload.bin OUT_DIR [partition ...]

extract 不指定分区则解全部分区；已存在且大小一致的分区跳过。
"""

from __future__ import annotations

import argparse
import bz2
import lzma
import os
import sys
import time
from concurrent.futures import ThreadPoolExecutor

BLOCK_SIZE = 4096
# OPPO 在 manifest 与 op 数据之间插入的 protobuf 头长度（实测值，见模块 docstring）。
DATA_PREFIX = 267

OP_NAMES = {
    0: "REPLACE",
    1: "REPLACE_BZ",
    2: "MOVE",
    3: "BSDIFF",
    4: "SOURCE_COPY",
    5: "SOURCE_BSDIFF",
    6: "ZERO",
    7: "DISCARD",
    8: "REPLACE_XZ",
    9: "PUFFDIFF",
    10: "BROTLI_BSDIFF",
    11: "ZUCCHINI",
    12: "LZ4DIFF_BSDIFF",
    13: "LZ4DIFF_PUFFDIFF",
}


class Message:
    """极简 protobuf 消息：字段号 -> 值列表。"""

    __slots__ = ("fields",)

    def __init__(self, fields):
        self.fields = fields

    def get(self, num, default=None):
        values = self.fields.get(num)
        return values[0] if values else default

    def all(self, num):
        return self.fields.get(num, [])


def _varint(buf, pos):
    result = 0
    shift = 0
    while True:
        byte = buf[pos]
        pos += 1
        result |= (byte & 0x7F) << shift
        if not byte & 0x80:
            return result, pos
        shift += 7
        if shift > 70:
            raise ValueError("varint too long")


def decode(buf):
    """通用 protobuf 解码；length-delimited 字段保留原始 bytes。"""
    pos = 0
    end = len(buf)
    fields = {}
    while pos < end:
        key, pos = _varint(buf, pos)
        num, wire = key >> 3, key & 7
        if wire == 0:
            value, pos = _varint(buf, pos)
        elif wire == 1:
            value = buf[pos:pos + 8]
            pos += 8
        elif wire == 5:
            value = buf[pos:pos + 4]
            pos += 4
        elif wire == 2:
            length, pos = _varint(buf, pos)
            value = bytes(buf[pos:pos + length])
            pos += length
        else:
            raise ValueError(f"unsupported wire type {wire}")
        fields.setdefault(num, []).append(value)
    return Message(fields)


class Partition:
    def __init__(self, raw):
        msg = decode(raw) if isinstance(raw, (bytes, bytearray)) else raw
        self.msg = msg
        self.name = msg.get(1).decode()
        fs = msg.get(4)
        self.filesystem = fs.decode() if fs else None
        info = msg.get(7)
        self.size = decode(info).get(1) if info else None
        self.operations = msg.all(8)


class Payload:
    def __init__(self, path):
        self.path = path
        with open(path, "rb") as f:
            header = f.read(24)
            if header[:4] != b"CrAU":
                raise SystemExit(f"{path}: not an update_engine payload")
            self.version = int.from_bytes(header[4:12], "big")
            manifest_size = int.from_bytes(header[12:20], "big")
            manifest = f.read(manifest_size)
        self.manifest_size = manifest_size
        self.data_offset = 24 + manifest_size + DATA_PREFIX
        self.partitions = [Partition(raw) for raw in decode(manifest).all(13)]


def cmd_list(args):
    payload = Payload(args.payload)
    print(f"{'name':28s} {'size':>12s} {'ops':>6s}  op types")
    total = 0
    for part in payload.partitions:
        from collections import Counter

        kinds = Counter(
            OP_NAMES.get(decode(op).get(1, -1), "?") for op in part.operations
        )
        size = part.size or 0
        total += size
        print(f"{part.name:28s} {size / 2**20:9.1f} MiB {len(part.operations):6d}  {dict(kinds)}")
    print(f"{'total':28s} {total / 2**30:9.1f} GiB")
    return 0


def _extract_chunk(job):
    payload_path, data_offset, out_path, ops = job
    fd_in = os.open(payload_path, os.O_RDONLY)
    fd_out = os.open(out_path, os.O_WRONLY)
    try:
        for dtype, data_offset_op, data_length, extents in ops:
            if dtype == 6:  # ZERO / DISCARD
                continue
            raw = os.pread(fd_in, data_length, data_offset + data_offset_op)
            if dtype == 8:
                data = lzma.decompress(raw)
            elif dtype == 1:
                data = bz2.decompress(raw)
            else:
                data = raw
            pos = 0
            for start, nblocks in extents:
                length = nblocks * BLOCK_SIZE
                os.pwrite(fd_out, data[pos:pos + length], start * BLOCK_SIZE)
                pos += length
    finally:
        os.close(fd_in)
        os.close(fd_out)


def cmd_extract(args):
    payload = Payload(args.payload)
    os.makedirs(args.out_dir, exist_ok=True)
    wanted = set(args.partitions)
    for part in payload.partitions:
        if wanted and part.name not in wanted:
            continue
        ops = []
        for raw in part.operations:
            msg = decode(raw)
            extents = [
                (decode(e).get(1, 0), decode(e).get(2, 0)) for e in msg.all(6)
            ]
            ops.append((msg.get(1, 0), msg.get(2, 0), msg.get(3, 0), extents))
        out_path = os.path.join(args.out_dir, part.name + ".img")
        if os.path.exists(out_path) and os.path.getsize(out_path) == (part.size or 0):
            print(f"skip {part.name}")
            continue
        with open(out_path, "wb") as f:
            f.truncate(part.size or 0)
        started = time.time()
        workers = max(1, min(len(ops), (os.cpu_count() or 4) * 2))
        chunk = max(1, (len(ops) + workers - 1) // workers)
        jobs = [
            (args.payload, payload.data_offset, out_path, ops[i:i + chunk])
            for i in range(0, len(ops), chunk)
        ]
        with ThreadPoolExecutor(len(jobs)) as pool:
            list(pool.map(_extract_chunk, jobs))
        print(
            f"{part.name:20s} {(part.size or 0) / 2**20:8.1f} MiB "
            f"{time.time() - started:6.1f}s",
            flush=True,
        )
    return 0


def main(argv=None):
    parser = argparse.ArgumentParser(
        description="OPPO/ColorOS 全量包 payload.bin 解析与分区提取"
    )
    sub = parser.add_subparsers(dest="command", required=True)

    p_list = sub.add_parser("list", help="列出分区与 operation 类型")
    p_list.add_argument("payload")
    p_list.set_defaults(func=cmd_list)

    p_extract = sub.add_parser("extract", help="解出分区镜像（EROFS）")
    p_extract.add_argument("payload")
    p_extract.add_argument("out_dir")
    p_extract.add_argument("partitions", nargs="*", help="默认解全部分区")
    p_extract.set_defaults(func=cmd_extract)

    args = parser.parse_args(argv)
    return args.func(args)


if __name__ == "__main__":
    sys.exit(main())
