# 缺陷单：LHDR 源 Apple 模式产物 `pixi` 声明 3 通道、增益图 `hvcC` 却是单色

- 状态：待定位 / 待决策
- 发现：跨系统 HDR 回归实验室（研究分支 `research/hdr-regression-lab`，2026-12-13）
- 基线：`dev/0.5.0 @ cf76e3b4`（研究分支只新增了 `xdremux/rust/src/bin/hdr_lab.rs`，转换代码未改动）
- 关联：研究 07 报告 `docs/research/hdr-regression-lab-20261213.md` §5.3

## 现象

`IMG20260802135928.heic`（OPPO LHDR，4096×3072，容量 0–0.239）用 Apple 模式导出：

```json
{"outputMode": "apple"}
```

产物里 `tmap`（item 10063）与增益图条目声明 `pixi` 为 3 通道，但增益图 tiles（item 10050–10061）的
`hvcC` 是单色（`chroma_format_idc = 0`，`hvcC` 105 字节）。仓库自己的加固校验器因此报错：

```
iso-bmff validation: gain-map pixi declares 3 channels but hvcC chroma_format_idc 0 cannot carry it
```

同一份源的 OPPO 模式产物没有这个现象：增益图 tiles 的 `hvcC` 为 111 字节并带 `colr` 属性，
实际是 3 通道（像素阶段读数：Apple 模式「1 通道 · 单通道亮度」，OPPO 模式「3 通道 · BT.601 full」）。

## 这是有意为之，不是笔误

`xdremux/rust/src/iso_validate.rs` 的注释写明了这个偏离的动机：

> The clean output of this app declares an RGB `pixi` over a monochrome gain-map stream on purpose
> (Google Photos keys on the declared channel count), and such a file is still a complete ISO HDR HEIC
> that can be exported or given Styles without touching its pixels.

并且准入校验走的是 `validate_gain_map_graph`（`check_coding = false`），只有报告用的
`validate_gain_map_structure`（`check_coding = true`）才会报这条错。所以**默认流水线不会拒绝这种文件**，
报错只出现在回读报告里。

## 本轮新增证据：ColorOS 要的是「真的 3 通道」

在 Find X8 Ultra（PKJ110，Android 17 / API 37）上用 `ImageDecoder` 增益映射接口做因子隔离实测
（每组只改一个因子，样本与产物见 `/Volumes/MacData/XDRemux/test-media/hdr-lab-out/variant2/`）：

| 变体 | 增益图 | Exif OPPO 标记位 | 私有尾部 `QTI ` | Android 增益映射 |
| --- | --- | --- | --- | --- |
| Apple 标准（对照） | 单色 | 无 | 无 | ✗ |
| Apple 标准 + 手工注入尾部 | 单色 | 无 | 有 | ✗ |
| Apple + Exif 标记 + 尾部 | 单色 | 有 | 有 | ✗ |
| Apple + Exif 标记 | 单色 | 有 | 无 | ✗ |
| OPPO 模式（3 通道） | 3 通道 | 无 | 无 | ✗ |
| **OPPO 模式 + Exif 标记** | **3 通道** | **有** | **无** | **✓** |
| OPPO 模式 + Exif 标记 + 尾部（现行产物） | 3 通道 | 有 | 有 | ✓ |

结论：单色增益图无论 `pixi` 怎么声明、Exif 标记和私有尾部怎么加，ColorOS 都不识别；
Android 侧要的是**增益图本身能解出 3 通道**（再加上 Exif 里的 OPPO Ultra HDR 标记位）。
iPhone 原片本身就是单色增益图，Android 同样不识别——这不是我们导出方式的特例。

## 影响面

- 受影响：所有 LHDR（线性 HDR 掩码）源的 Apple 标准导出；UHDR 源的 Apple 产物没有这个现象。
- 不受影响：macOS 27 仍把该产物识别为 HDR（余量 1.18），Apple 相册、Styles 3 流程照常工作。
- 潜在收益：若 Apple 模式也写「真 3 通道」增益图，ColorOS / 一加就能在保留无损 HEIC 的前提下识别 HDR。

## 两条修法与各自的代价

1. **把 `pixi` 改成 1 通道**（与单色 `hvcC` 自洽）
   - 校验器不再报错，结构自洽。
   - 但**不会**让 ColorOS 点亮：本轮实测单色增益图在任何 Exif/尾部组合下都不识别。
   - 风险：Google Photos 正是按声明通道数走的（见上面的注释），改声明可能影响 Google Photos 侧行为，需要先验证。

2. **Apple 模式也编码真 3 通道增益图**（与 OPPO 模式一致）
   - 结构自洽，且配合 Exif OPPO 标记位后 ColorOS 可识别。
   - 代价：增益图体积变大（OPPO 模式增益图 tiles 合计 3567 字节 vs Apple 模式 4864 字节——注意 OPPO 反而更小，
     说明两边的编码参数也不同，需要一并核对）；同时要重新确认 Google Photos 与 macOS 的行为。

## 定位入口

- 校验与判定：`xdremux/rust/src/iso_validate.rs`（`parse_pixi_property`、`validate` 里的 `check_coding` 分支）
- `pixi` 属性构造与增益图通道决策：`isobmff::PIXI_RGB8_BOX` / `PIXI_MONO8_BOX` 的使用点
  （`portrait_scaffold.rs`、`styles_native.rs`、`portrait.rs` 里有现成的单色/三通道写法可参考）
- 复现命令（研究分支）：

  ```bash
  python3 tools/hdr-lab/run_lab.py --only oppo-lhdr --no-android
  ```

  产物：`/Volumes/MacData/XDRemux/test-media/hdr-lab-out/r2/oppo-lhdr/IMG20260802135928_apple-heic.heic`

## 待验证（不要在验证前改代码）

- [ ] Google Photos 对「声明 1 通道」与「真 3 通道」两种写法的实际行为差异（本轮未验证）。
- [ ] 改 `pixi` 声明后，仓库内依赖声明通道数的其他路径（Styles 3、portrait scaffold）是否需要同步调整。
- [ ] 若走修法 2：Apple 模式下 3 通道增益图是否仍被 macOS 27 识别为 HDR（余量是否仍是 1.18）。
