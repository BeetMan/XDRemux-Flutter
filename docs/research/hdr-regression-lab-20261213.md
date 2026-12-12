# 2026-12-13 · 跨系统真机 HDR 回归实验室（首轮全矩阵 + ColorOS Motion Photo HEIC 排查）

> 分支 `research/hdr-regression-lab`（worktree `/Volumes/MacData/XDRemux/wt-hdr-lab`），基线 `dev/0.5.0 @ cf76e3b4`。
> 立项文档：[proposals/07-cross-platform-hdr-regression-lab.md](proposals/07-cross-platform-hdr-regression-lab.md)。
> 本轮原始产物：`/Volumes/MacData/XDRemux/test-media/hdr-lab-out/r2/`（`report.md`、`android-report.md`、`rust-results.json`、`jobs.json`）。

---

## 1. 结论

| 退出标准 | 结论 |
| --- | --- |
| **回归实验室**：一条命令跑完「批量转换 → 像素校验 → macOS 探针 → Android ADB 探针」并出 Markdown 报告 | **[已实测] 部分达成**。一条命令已跑通全链路（`python3 tools/hdr-lab/run_lab.py`），35 个任务、28 个文件在 macOS 27.2.1 与 OPPO PKJ110（Android 17 / API 37）两端都有结果，回归标记 0 条。但总耗时约 8–9 分钟，超过 5 分钟门槛（见 §5），且本轮未启用 P0-1 像素阶段。 |
| **ColorOS 排查**：给出 Google Motion Photo HEIC 点亮 HDR 的最小充分条件，或确认为平台边界 | **[已实测] 根因已定位**：ColorOS 17 / Android 17 的 `ImageDecoder` 只有在 HEIC 携带 **OPPO 私有尾部**时才把 ISO 21496-1 `tmap` 增益映射识别为 GainMap；**追加 MP4 不是原因**。最小充分条件仍缺变体 ② 的直接验证（[推断] + [未验证]，见 §4）。 |

---

## 2. 实验室构成

| 文件 | 作用 |
| --- | --- |
| `tools/hdr-lab/manifest.example.json` | 黄金样本清单模板（8 类输入、配方、实况对、未覆盖类别）。本机用 `manifest.json`（不入 Git）。 |
| `tools/hdr-lab/run_lab.py` | 编排器：生成任务 → Rust 批处理 → macOS 探针 → Android 探针 →（可选）P0-1 像素阶段 → 合并 Markdown 并标红回归。 |
| `tools/hdr-lab/macos_probe.swift` | macOS 系统层探针：ImageIO 类型/尺寸/方向、`kCGImageAuxiliaryDataTypeHDRGainMap` 与 `…ISOGainMap`、Core Image `expandToHDR` 下的 `contentHeadroom` / `contentAverageLightLevel`、线性扩展 sRGB 渲染峰值。 |
| `tools/hdr-lab/android_stage.py` | Android 阶段驱动：APK 只装一次，逐文件推送 + `am instrument`（带超时），复用 `tools/android/hdr_probe.py` 的构建、解析与渲染。 |
| `xdremux/rust/src/bin/hdr_lab.rs` | Rust 批处理驱动：`convert` / `motion` / `pair` / `inspect` 四类任务，产物统一做结构回读（尺寸、方向、容器变换、item 构成、iref、auxC URN、增益图结构、双层 JPEG / Motion Photo 校验）。 |

**样本覆盖**：OPPO LHDR、OPPO UHDR（竖/横各一）、iPhone 16e 原片、iPhone 18 Pro GM Styles 3 原片、iPhone Styles 2 实况（IMG_3715）、iPhone 18 Pro 实况（IMG_0004）、两个损坏样本；配方覆盖 Apple HEIC、OPPO 兼容 HEIC、Apple HEIC + Styles 3、双层 HDR JPEG（Q95 / Q75）、Google Motion Photo（HEIC / JPEG）、Apple `.pvt`。
**未覆盖**：OPPO 人像 + 动态照片原片（本机只有转换件）、华为 XMAGE 原片。

---

## 3. 首轮全矩阵（[已实测]）

完整表格见 `hdr-lab-out/r2/report.md`，要点：

- **转换与结构**：35 个任务中 32 个成功，3 个失败全部是预期的 fail-closed 拒绝（损坏样本报 `cannot promote an existing 4:2:0 gain map to high-spec 4:4:4 …` 与 `Huawei HDR is not an OPPO LHDR/UHDR container`）。所有产物的显示尺寸与有效方向（容器 `imir`/`irot` 优先，否则 Exif）与源一致。
- **macOS**：全部产物都被识别为 HDR，`contentHeadroom` 与预期一致——LHDR `1.18`、UHDR `4.93`、iPhone 16e `3.77`、iPhone 18 Pro `2.98`、IMG_3715 `5.01`；OPPO 原片本身 `1.00`（ImageIO 不解析私有尾部）。
- **Android**：OPPO 兼容 HEIC、双层 HDR JPEG、Google Motion Photo JPEG 被识别为增益映射；**所有 Apple 标准 ISO HEIC（含 iPhone 原片、Styles 3 产物、Motion Photo HEIC、`.pvt` 静帧）均无增益映射**。
- **回归标记**：0 条。

---

## 4. ColorOS 17 · Google Motion Photo HEIC 不点亮 HDR

### 4.1 实测对照（OPPO PKJ110，Android 17 / API 37）

| 变体 | 文件 | Android `ImageDecoder` | macOS 27.2.1 |
| --- | --- | --- | --- |
| ① 当前 `google-heic` 输出 | `IMG_3715_apple-heic_MP.heic` | 无增益映射 | 余量 5.01，ISO + HDR 增益图 |
| ③ 静态 Apple 标准 ISO HEIC（无视频） | `IMG_3715_apple-heic.heic` | 无增益映射 | 余量 5.01，ISO + HDR 增益图 |
| 对照 · 同一实况的 `google-jpeg` | `IMG_3715_apple-heic_MP.jpg` | 有 2142×2856，5.01× | 余量 5.01，ISO 增益图 |
| 对照 · 同一张 OPPO LHDR → Apple 标准 | `IMG20260802135928_apple-heic.heic` | 无 | 余量 1.18 |
| 对照 · 同一张 OPPO LHDR → OPPO 兼容 | `IMG20260802135928_oppo-heic.heic` | 有 2048×1536，1.18× | 余量 1.18 |
| 对照 · 同一张 OPPO UHDR → Apple 标准 | `IMG20260807144352_apple-heic.heic` | 无 | 余量 4.93 |
| 对照 · 同一张 OPPO UHDR → OPPO 兼容 | `IMG20260807144352_oppo-heic.heic` | 有 1622×2722，4.93× | 余量 4.93 |

### 4.2 结论

1. **[已实测] 追加 MP4（`mpvd`）不是原因**：同一张静帧，带视频与不带视频在 Android 上都是「无增益映射」，而 macOS 两侧都给出 5.01 的余量。
2. **[已实测] 决定因素是 OPPO 私有尾部**：同一份源、同一套 item 图（`Exif` + 2×`grid` + `hvc1` + `mime` + `tmap`）、同一个 `auxC` URN（`urn:iso:std:iso:ts:21496:-1`），仅「是否带尾部 `QTI ` 及其私有数据」不同 —— 带尾部的被识别为增益映射，不带的没有。UHDR 这一对尤其干净：两侧增益图结构校验都通过（1622×2722、3 通道），差异只有尾部。
3. **[推断] 最小充分条件**：HEIC 需同时具备 ISO 21496-1 `tmap` 增益映射与 OPPO 私有尾部标记；单纯 ISO `tmap`（或 Apple `auxC` HDR gain map）在 ColorOS 上不生效。
4. **[未验证] 变体 ②（带 OPPO 兼容标记的 Motion Photo HEIC）**：共享管线拒绝把 ISO 源导出为 OPPO 兼容 HEIC（`a standard ISO HDR HEIC is exported unchanged only with OPPO compatibility off`），因此该变体必须手工构造容器后再上机，才能把「尾部标记」这一条从相关升级为充分。
5. 相册肉眼验收沿用 2026-12-12 的结论：当时探针判定与相册实看一致（[v0.5.0-device-acceptance-20261212.md](../validation/v0.5.0-device-acceptance-20261212.md)），本轮未重复肉眼验收。

---

## 5. 附带发现

1. **[已实测] 整批 `am instrument` 会挂死**：28 个文件一次性跑时，设备端 `com.xdremux.hdrprobe` 进程存活但 CPU 时间 6 秒内零增长、25/30 线程睡眠、无样本文件句柄，且因为报告只在最后写出，整批无结果。改成逐文件跑之后 28 个文件全部成功、无一超时。
2. **[已实测] 设备休眠时 `adb install` 无限挂住**，唤醒后 47 秒完成；`tools/android/hdr_probe.py` 每次调用都会重编译并重装 APK，是「每次都要装一遍」的来源。`android_stage.py` 改为装一次 + `--skip-install` 复用。
3. **[已实测] Apple 模式产物在 LHDR 源上的结构不一致**：`tmap` 的 `pixi` 声明 3 通道，而增益图 `hvcC` 为单色（`chroma_format_idc 0`），仓库加固校验器判为不一致；macOS 27 仍识别并给出 1.18 余量，Android 不识别。UHDR 源的 Apple 产物不存在该现象。
4. **[已实测] Google Motion Photo 输出文件名必须在扩展名前以 `MP` 结尾**（核心校验），编排器已按此命名。
5. **[已实测] 已带 Photographic Styles 3 的原片再套 Styles 3 配方会被核心拒绝**；Styles 3 纹理后处理需要 `xdremux/apple-texture-adapter` 的 release 构建。
6. **[已实测] Motion Photo JPEG 尾部带视频，严格的双层 JPEG 校验不再适用**（会误判失败），应以 Motion Photo 校验为准。

---

## 6. 耗时与后续

- **耗时（本机实测）**：Rust 批处理 132 秒；macOS 探针约 1 分钟；Android 逐文件阶段约 5 分钟（28 个文件，无线 ADB）。合计约 8–9 分钟，**未达 5 分钟门槛**。可压缩方向：Android 阶段只推产物不推源样本、并行推送、或按样本子集分批。
- **待办**：
  1. 构造变体 ②（手工给 Motion Photo HEIC 加 OPPO 兼容标记）并上机，验证 §4.3 的充分性；
  2. 补 OPPO 人像 / 动态照片原片与华为 XMAGE 原片；
  3. 启用 `--pixels` 把 P0-1 像素阶段并入常规回归；
  4. 把 §5.3 的 `pixi` / `hvcC` 不一致作为独立缺陷跟进（当前仅记录）。
