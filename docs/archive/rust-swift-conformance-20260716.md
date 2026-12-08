# Rust ↔ Swift 一致性验证方案

> 历史文档，勿当现状。归档日期：2026-12-08；原始写作日期与适用范围见正文。

## 目标

验证 `xdremux/rust/` 重写版本与原版 `xdremux/swift-cli/XDRemux.swift` / `xdremux/python/` 的功能等价性，为后续接入 Flutter 跨平台提供信心。Python 版作为"第三方裁决者"（tiebreaker）参与比对。

## 现状盘点

### 三实现的编解码依赖差异

| 组件 | Python | Swift | Rust |
|------|--------|-------|------|
| HEIC 容器解析 | `isobmff_patch.py`（手写） | Apple ImageIO + 手写 ISOBMFF | `isobmff.rs`（手写） |
| HEVC 解码 | pillow-heif/libheif | ImageIO + VideoToolbox | 不解码（只搬运或重新编码） |
| HEVC 编码 | pillow-heif → libx265 | VideoToolbox `kCMVideoCodecType_HEVC` | ffmpeg subprocess → libx265 |
| JPEG 解码 | Pillow/libjpeg-turbo | ImageIO | `jpeg_decode.rs`（纯 Rust） |
| JPEG 编码 | Pillow/libjpeg | ImageIO | `jpeg_decode.rs` 内联编码 |

**结论：HEVC/JPEG 实际编码字节在三个实现之间不可能 bit-exact**。验证只能分层：

## 验证分层（Tiered strategy）

### Tier 1 — 数值与算法等价（应完全一致）

入口：`xdremux_inspect`（Rust FFI）vs `container.extract_lhdr` + `edr.edr_scale_calculator` + `iso21496.build_iso21496_metadata[_from_uhdr]`（Python/Swift 对应函数）。

比对项：
- `extracted.mode`（`"lhdr"` / `"uhdr"`）
- `extracted.meta_floats` 逐元素（长度、每个 f32 值容差 1e-6）
- `extracted.mask_data.len()`（仅长度，字节由 libjpeg 决定不要求一致）
- `extracted.gainmap_data.len()`
- `edr_scale_calculator(meta_floats)` 返回值（容差 1e-6）
- UHDR 路径的 `scale = meta_floats[18]` 与 `ratio_max = max(mf[4..6])`
- `family` 判定（`"x7"` vs `"x6"`：`mf[0] >= 3.0 || mode=="uhdr"`）

准则：**两两实现结果应在 1e-6 以内相同**。差异即候选 bug。

### Tier 2 — GainMapMetadata 二进制载荷等价（应完全一致）

入口：`iso21496.rs::build_iso21496_metadata*` vs Python `iso21496.build_iso21496_metadata*` vs Swift 等价方法。

ISO 21496-1 附录 C 的 `GainMapMetadata` 大端二进制结构在三个实现里都是同样的字面序列化。比对方式：
1. 给定同一组 `meta_floats`，分别调用三实现的序列化函数，得到 raw bytes。
2. 对字节做精确比对（hex dump）。
3. 任何字节差异都意味着序列化或大小端错误。

字段覆盖：`version`、`is_multichannel`、`use_base_colour_space`、`base/alternate_hdr_headroom_num/den`、每个 `GainMapChannel` 的 `min/max/gamma/base_offset/alternate_offset` 分子分母。

### Tier 3 — ISOBMFF 结构等价（结构规范化后比对）

入口：三实现各自的 `write_lhdr_iso_output` / `write_uhdr_iso_output` 写出的最终 .heic。

由于 box 顺序、`iinf` 版本号、`item_id` 具体编号属于"实现自由度"，不能 byte 比对。定义**规范化结构摘要 JSON**：

```jsonc
{
  "ftyp": { "major": "...", "compat": ["mif1","heic","tmap",...] },
  "meta_children": ["hdlr","pitm","iinf","iref","iprp","idat","iloc"],   // 作为一个集合，无序
  "pitm": <primary_id>,
  "iinf": [
    { "id": 1, "type": "hvc1", "hidden": false },
    { "id": 11,"type": "tmap","hidden": false },
    { "id": 100,"type": "grid","hidden": true }
    // ...
  ],
  "iloc": [
    { "id": 2, "cm": 1, "extents": [[o,len]] }
    // 注意（o,len）会随编码而变化 → 仅保留 cm + extent_count
  ],
  "iref": [
    { "from": 11, "type": "dimg", "to": [1, 6] },
    { "from": 1,  "type": "dimg", "to": [2,3,4,5] }
  ],
  "ipco": [
    { "index": 1, "type": "ispe", "width": 4032, "height": 3024 },
    { "index": 2, "type": "hvcC", "size": 145 },
    { "index": 3, "type": "colr", "kind": "nclx", "prim":1,"tf":1,"matrix":1,"full":1 },
    { "index": 4, "type": "pixi", "bits": [8,8,8] },
    { "index": 5, "type": "clli", "maxsse": 0 },
    { "index": 7, "type": "auxC", "urn": "urn:iso:std:iso:ts:21496:-1" }
  ],
  "ipma": [
    { "id": 1,  "props": [ { "i":1,"ess":0 }, {"i":2,"ess":1}, {"i":3,"ess":1}, {"i":7,"ess":1} ] }
  ],
  "gainmap_item": {
    "id": 6, "type": "grid", "hidden": true,
    "payload": { "rows": 3, "cols": 4, "w": 1008, "h": 756 }
  },
  "tmap_item": {
    "id": 11, "type": "tmap",
    "metadata_hex_md5": "..."   // Tier 2 已验证，这里再校验一次嵌入位置
  }
}
```

规范化的具体细节：
- `iloc` 仅保留每个 item 的 `cm` 和 `extent_count`；
- `ipco` 的记录**按四字符代码排序**后输出，避免属性表顺序差异；
- `ipma` 的关联 `props` **按 `(property_index, essential)` 排序**；
- `iinf` 按 `(type, hidden)` 的细粒度风格排序；
- 实现可能把 Exif 作为单独的 `Exif` 项或塞进 `mime` 项——区分对待；
- `auxC` URN、`colr` nclx 各字段必须完全一致；
- `hvcC` 不比较二进制（含 VPS/SPS/PPS，随编码器而变），只比较 **`chroma_format_idc`、`bit_depth_luma/chroma_minus8`、`length_size_minus_one`、`profile_byte`、`compat_flags`、`level_idc`** 这几个能被确定性推导出的字段。

差异处理：
- 主项 `tmap` + `dimg` 引用方向、`altr` 实体组格式、`auxC` URN —— **必须一致**；
- `grid` 的 `rows/cols/output_width/output_height` —— 应一致；
- `iinf` 版本号、`hvc1` 的总数（依赖源瓦片数）—— 应一致；
- box 顺序 —— 忽略。

### Tier 4 — 解码后像素等价（容差比对）

入口：三实现各自的输出增益图瓦片解码 → YUV/灰度像素矩阵。

过程：
1. 用 ffmpeg (libx265 → yuv444p) 把每个实现的输出 gain map 主瓦片解码到 `rawvideo`；
2. 计算三矩阵的 RMS 误差：`Δ(Swift,Rust)`、`Δ(Python,Rust)`、`Δ(Swift,Python)`；
3. 也对 SDR 基础解码图像做同样比对（基础图未重编码，应**完全一致**，原始字节搬运）；
4. 阈值（松紧随阈值不同）：
   - SDR 基础瓦片：bit-exact（直接从 mdat 搬运）；
   - LHDR/LQ 增益灰度图：PSNR ≥ 55 dB；
   - OPPO RGB 增益图：PSNR ≥ 50 dB（因为 RGB→YUV444 转换有舍入差异）；
   - 低于阈值说明编解码参数或颜色矩阵偏离参照实现。

注：这层依赖 ffmpeg，与 Rust 编码同源，正值归零用 Python vs Swift 做参照，可降权。

### Tier 5 — 端到端可识别性（smoke）

入口：消费侧。
- Rust 的 `verify_iso_gain_map(path)` 已内置；同规则在 Swift 端复用同样三个判据：`auxC` 含 ISO URN、`iinf` 含 `tmap`、`iref` 有 `tmap→primary` 的 `dimg`。
- macOS Preview / iOS Photos：是否显示为 HDR？是否识别为 >1档余量？—— 作为人工 smoke 项。

## 验证 harness 设计

### 目录与产出新增

```
tests/
├── conformance/                    # 新增：跨实现一致性 harness
│   ├── Cargo.toml                  # 集成 xdremux_core；纯 std，无 platform deps
│   ├── src/
│   │   ├── main.rs                 # CLI：inspect|dump|convert|compare
│   │   ├── inspect.rs              # 输入 .heic → 摘要 JSON（Tier 3 schema）
│   │   ├── compare.rs              # 两份摘要 JSON → diff 报告
│   │   ├── gain_map_meta.rs        # 解析嵌入式 GainMapMetadata → 字段化 JSON
│   │   └── verify.rs               # 复用 lib.rs 的 verify_iso_gain_map
│   └── golden/                      # 用例 expected 摘要快照
│       └── IMG20260707155054.swift.json
└── driver.py                       # 跑 Swift + Python + Rust → 输出 + 摘要比对
```

### CLI 范例

```bash
# 让任一实现对源文件做转换，输出到指定目录
swift xdremux/swift-cli/XDRemux.swift convert --input SAMPLE/IMG_001.heic --output /tmp/swift_out.heic
python -m xdremux.python.XDRemux   convert --input SAMPLE/IMG_001.heic --output /tmp/python_out.heic
cargo run -p xdremux-conformance -- convert SAMPLE/IMG_001.heic /tmp/rust_out.heic

# 对三份输出做结构摘要
cargo run -p xdremux-conformance -- inspect /tmp/swift_out.heic  > /tmp/swift.json
cargo run -p xdremux-conformance -- inspect /tmp/rust_out.heic   > /tmp/rust.json

# 报告差异
cargo run -p xdremux-conformance -- compare /tmp/swift.json /tmp/rust.json
```

`driver.py` 串联：遍历 `--sample-dir` 给的样本，依次跑三种实现 → 落盘 → 对比 → 输出汇总报告（Markdown 表 + 必要 hex 差异）。样本路径**永远从参数读，不写死**（遵循 `fixtures/README.md` 的策略）。

### 比对报告示例

```
SAMPLE: IMG20260707155054.heic
  Tier 1  metadata numerics       ✅ pass  (edr diff 2.3e-7, family diff 0)
  Tier 2  GainMapMetadata bytes   ✅ pass  (248B identical)
  Tier 3  ISOBMFF structure       ⚠ diff  (1)
        - ipco[3].colr.nclx.full_range_flag: Swift=0, Rust=1    [inconclusive]
  Tier 4  decoded gain-map PSNR   ✅ pass  (Swift vs Rust: 58.2 dB)
  Tier 5  verify_iso_gain_map     ✅ pass
```

## 实施步骤（按阶段）

1. **Tier 1 / 2**（一天内可达成的核心信心）
   - 把 Rust `xdremux-rust` 增加一个 `inspect` 子命令，调用已有 `container::extract_lhdr`、`edr::edr_scale_calculator`、对增益图元数据解码并序列化字段化 JSON。
   - 对 Swift 与 Python 添加一个相同的 `--inspect` 子命令，或用 `Python -c` 调用其底层模块输出 JSON。
   - 写 `tests/driver.py` 做 Tier 1/2 输出对比。

2. **Tier 3**
   - 在 `tests/conformance/src/inspect.rs` 里编写规范化 ISOBMFF 摘要器（复用 `xdremux-core` 的 `isobmff` 模块）。
   - 三实现输出 → 摘要 → diff，循环迭代修复 Rust 端差异（如 `full_range_flag`、`auxC` URI、`colr` nclx 顺序、`iinf` flags）。

3. **Tier 4**
   - `tests/conformance/src/decode.rs`：用 `std::process::Command` 调 `ffmpeg -i out.heic -map 0:<id> -f rawvideo -`，计算 PSNR。
   - 样本路径外部喂入，无 ffmpeg 时跳过并打 warning。

4. **Tier 5**
   - 集成已有 `verify_iso_gain_map` 到 conformance 的 CLI。
   - iOS Photos 实拍验证只做一次 release 前的人工 checklist。

5. **样本清单**
   - `fixtures/samples.toml`（不入库二进制）记录每个样本的 `sample_id / sha256 / source / format_family / notes`。
   - 至少覆盖：
     - LHDR 单图（`IMG20260707155054.heic`）
     - UHDR 单图（`IMG20260711121521.heic`）
     - 启用 OPPO compatible 的输出
     - 启用 RGB gain map 的样本
     - 4:2:0 与 4:4:4 chroma 各一个

## 验收标准

-.Lerp 全部样本：
  - Tier 1：三实现数值误差 ≤ 1e-6；
  - Tier 2：GainMapMetadata 二进制 100% 一致；
  - Tier 3：结构摘要一致，允许差异仅限"已知实现自由度"并记录在 `tests/conformance/exemptions.toml`；
  - Tier 4：增益图 PSNR ≥ 55 dB（gray）/ 50 dB（RGB）；基础 SDR bit-exact；
  - Tier 5：iOS Photos 显示为 HDR 且通过 Rust 内建 `verify_iso_gain_map`。

## 不在本次范围

- `--apple-portrait` OPPO 人像补偿路径（依赖 Apple Vision / macOS 专有 API，需要单独立项）；
- 性能 / 启动时间基准（与一致性正交）；
- Flutter FFI 绑定冒烟测试（先确信核心正确性再向上层接入）。