# 2026-12-13 · 跨系统真机 HDR 回归实验室（首轮全矩阵 + ColorOS Motion Photo HEIC 排查）

> 分支 `research/hdr-regression-lab`（worktree `/Volumes/MacData/XDRemux/wt-hdr-lab`），基线 `dev/0.5.0 @ cf76e3b4`。
> 立项文档：[proposals/07-cross-platform-hdr-regression-lab.md](proposals/07-cross-platform-hdr-regression-lab.md)。
> 原始产物（均在 `/Volumes/MacData/XDRemux/test-media/hdr-lab-out/`，不入 Git）：
> `r2/`（首轮全矩阵）、`variant2/`（变体 ② 与因子隔离）、`r4-final/`（常规回归模式最终验证）、
> `variant3/`（相册层验收的两个产物与作业描述）。

---

## 1. 结论

| 退出标准 | 结论 |
| --- | --- |
| **回归实验室**：一条命令跑完「批量转换 → 像素校验 → macOS 探针 → Android ADB 探针」并出 Markdown 报告 | **[已实测] 达成**。一条命令跑通全链路（`python3 tools/hdr-lab/run_lab.py`），35 个任务、28 个文件两端都有结果，回归标记 0 条；常规回归模式总墙钟 **258 秒**（门槛 300 秒），P0-1 像素阶段已默认并入（见 §6）。 |
| **ColorOS 排查**：给出 Google Motion Photo HEIC 点亮 HDR 的最小充分条件，或确认为平台边界 | **[已实测] 充分条件已确定**：ColorOS 17 / Android 17 的 `ImageDecoder` 要求 **增益图本身能解出 3 通道**、且 **Exif 带 OPPO Ultra HDR 标记位**，两者同时成立才把 ISO 21496-1 `tmap` 识别为 GainMap；**OPPO 私有尾部既不必要也不充分**，追加 MP4 也不是原因（见 §4）。相册层同样成立：同一张 UHDR 源，无尾部的 OPPO 模式产物亮出 ProXDR 徽标，Apple 标准产物没有（§4.3 第 6 条）。 |

> **更正**：本报告初版（首轮全矩阵后）曾写「决定因素是 OPPO 私有尾部」。变体 ② 的因子隔离实测推翻了这一结论——
> 当时的比对只覆盖 item 图 / iref / `auxC` URN（结构层面一致），没有比对条目载荷与属性取值。§4 已按实测重写。

---

## 2. 实验室构成

| 文件 | 作用 |
| --- | --- |
| `tools/hdr-lab/manifest.example.json` | 黄金样本清单模板（8 类输入、配方、实况对、未覆盖类别）。本机用 `manifest.json`（不入 Git）。 |
| `tools/hdr-lab/run_lab.py` | 编排器：生成任务 → Rust 批处理 →（macOS 探针 ‖ Android 探针 ‖ P0-1 像素阶段，三者并行）→ 合并 Markdown 并标红回归。默认 `--mode regression`（Android 只推产物、像素阶段开启），`--mode full` 连源样本一起推。 |
| `tools/hdr-lab/macos_probe.swift` | macOS 系统层探针：ImageIO 类型/尺寸/方向、`kCGImageAuxiliaryDataTypeHDRGainMap` 与 `…ISOGainMap`、Core Image `expandToHDR` 下的 `contentHeadroom` / `contentAverageLightLevel`、线性扩展 sRGB 渲染峰值。 |
| `tools/hdr-lab/android_stage.py` | Android 阶段驱动：探针 APK 已安装时自动复用、全部样本一次性批量推送后逐文件 `mv`、逐文件 `am instrument`（带超时）。复用 `tools/android/hdr_probe.py` 的构建、解析与渲染。 |
| `tools/hdr-lab/oppo_tail.py` | OPPO 兼容标记（`QTI ` 尾部）的 `list` / `extract` / `inject`：可按条目名在清单里「中和」某项、选择注入位置（`before-mpvd` / `eof`）。变体 ② 专用。 |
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

### 4.2 变体 ②：手工注入 OPPO 兼容标记（[已实测]）

共享管线拒绝把 ISO 源导出为 OPPO 兼容 HEIC，因此用新增的 `tools/hdr-lab/oppo_tail.py` 手工构造容器：
把一份 OPPO 兼容产物的完整尾部（`QTI ` + 清单 + `local.hdr.linear.mask` 476868 字节 + `local.hdr.meta.data`
144 字节 + `private.emptyspace` + `watermark.device`）注入 `IMG_3715_apple-heic_MP.heic`，注入点在 `mdat`
与 `mpvd` 之间（保持视频仍在文件末尾——Google Motion Photo 的 `Container:Directory` 用 `Item:Length` 从末尾反推视频）。

| 变体 | 注入内容 | Android |
| --- | --- | --- |
| 对照 · OPPO 兼容产物 | — | ✓ 2048×1536，1.18× |
| 对照 · 原 Motion Photo | — | ✗ |
| 全量尾部 | 4 个条目 | ✗ |
| 去 mask | 中和 `local.hdr.linear.mask` | ✗ |
| 去全部 HDR 条目 | 中和 mask + meta.data | ✗ |
| 尾部放在文件末尾 | 全量尾部，追加在 `mpvd` 之后 | ✗ |

**尾部注入无效**，与放置位置、是否带 mask 无关。

### 4.3 因子隔离：真正的充分条件（[已实测]）

管线自身提供了三个独立开关（`outputMode` / `oppoCompatibility` / `oppoCameraTail`），用同一份 LHDR 源
`IMG20260802135928.heic` 每组只改一个因子：

| 变体（配置） | 增益图 | Exif OPPO 标记 | 私有尾部 | Android |
| --- | --- | --- | --- | --- |
| Apple 标准 `{"outputMode":"apple"}` | 单色 | 无 | 无 | ✗ |
| Apple 标准 + 手工注入尾部 | 单色 | 无 | 有 | ✗ |
| `{"outputMode":"apple","oppoCompatibility":"tail","oppoCameraTail":"automatic"}` | 单色 | 有 | 有 | ✗ |
| `{"outputMode":"apple","oppoCompatibility":"tail","oppoCameraTail":"off"}` | 单色 | 有 | 无 | ✗ |
| `{"outputMode":"oppo","oppoCompatibility":"off","oppoCameraTail":"off"}` | 3 通道 | 无 | 无 | ✗ |
| **`{"outputMode":"oppo","oppoCompatibility":"tail","oppoCameraTail":"off"}`** | **3 通道** | **有** | **无** | **✓ 2048×1536，1.18×** |
| 现行 OPPO 兼容产物 | 3 通道 | 有 | 有 | ✓ |

1. **[已实测] 私有尾部既不必要也不充分**：去掉尾部照样点亮；单色增益图加任何尾部组合都不点亮。
2. **[已实测] 充分条件是「增益图本身能解出 3 通道」+「Exif 带 OPPO Ultra HDR 标记位」**：两者缺一不可
   （3 通道但无标记 ✗；单色但有标记 ✗）。iPhone 原片本身就是单色增益图，Android 同样不识别，不是我们导出方式的特例。
3. **[已实测] Motion Photo 的视频盒不影响识别**：把 `mpvd`（2856203 字节）原样追加到点亮的两组后面，
   「3 通道 + 标记」仍 ✓，「3 通道无标记」仍 ✗。
4. **[已实测] 追加 MP4（`mpvd`）不是原因**：同一张静帧，带视频与不带视频在 Android 上都是「无增益映射」，而 macOS 两侧都给出 5.01 的余量。
5. **[推断] 产品含义**：要让 google-heic 在 OPPO / 一加上既保留无损 HEIC 又点亮 HDR，需要的是**静帧按 OPPO 模式导出**
   （3 通道增益图 + Exif 标记位），而不是合成 OPPO 私有尾部。唯一阻塞点是管线那条规则
   （`a standard ISO HDR HEIC is exported unchanged only with OPPO compatibility off`），
   iPhone 源用 `{"outputMode":"oppo"}` 会被拒绝——这是范围明确的管线改动。
6. **[已实测] 相册层验收（补做）**：把同一份 UHDR 源 `IMG20260807144352.heic`（真实场景，capacity 0–2.30）按两种配方导出，
   推入 Find X8 Ultra 的 `/sdcard/DCIM/Camera/` 后用 ColorOS 相册（`com.coloros.gallery3d`）打开：
   - `IMG20260807144352_oppo-tail-off.heic`（3 通道 + Exif 标记位、**无尾部**）→ 相册左下角亮出 **ProXDR** 徽标；
   - `IMG20260807144352_apple-std.heic`（同一张、同一源，Apple 标准）→ **无徽标**。

   同一张照片只换配方，差异干净：**无尾部照样点亮，Apple 标准产物不点亮**，与系统层 `ImageDecoder` 判定一致。
   截图是 SDR 抓屏，只能证明徽标有无；高光是否真的被拉亮要在手机屏上目视（相册里还有相机原片可作第三方参照）。
7. **[已实测] 隔离实验为何用 LHDR 源，以及它不适合做观感验收**：「单色 vs 3 通道」这个因子差异只在 LHDR 源上出现
   （UHDR 源的 Apple 产物 `pixi` / `hvcC` 本来就自洽），而管线又拒绝把 ISO 源导出为 OPPO 兼容 HEIC，
   所以能同时走 `apple` / `oppo` 两个模式的只剩 OPPO 相机 LHDR 原片 `IMG20260802135928.heic`。
   它的增益图**对齐是好的**（像素阶段：相关系数 1.000、最大差 0.0113 stop、HDR 重建通过），但**内容几乎是空的**
   （capacity 0–0.239，四角增益 `0.238/0.000/0.000/0.000`，亮区重建 0.5255 → 0.5256），加上原片是翻拍屏幕，
   不适合做观感验收——所以相册层验收改用上面的 UHDR 样本。隔离判定的是「系统有没有增益映射」这种二值结果，不受此影响。
8. **[未验证]** 无尾部时相册 ProXDR 的**渲染结果**是否与带尾部完全一致——本轮只确认了徽标有无（识别层），没有做渲染像素对比。
   2026-12-12 的相册实看结论见 [v0.5.0-device-acceptance-20261212.md](../validation/v0.5.0-device-acceptance-20261212.md)。

### 4.4 Apple 标准与 OPPO 兼容产物的逐条目差异（[已实测]）

初版报告称「唯一差异是尾部 `QTI `」，这是只比对了 item 图 / iref / `auxC` URN 造成的误判。逐条目比对载荷后，
同一份 LHDR 源导出的两种产物有四处差异（主图 48 个 tiles 逐字节相同）：

| 差异 | Apple 标准 | OPPO 兼容 |
| --- | --- | --- |
| Exif 条目（item 10049） | 11045 字节 | 11071 字节（+26，OPPO UserComment 标记位） |
| 增益图 tiles 10050 / 10051 | 2979 / 1885 字节 | 2177 / 1390 字节 |
| 增益图 tiles 10052–10061（10 个） | 各 135 字节 | 各 187 字节 |
| 增益图 `hvcC` | 105 字节，单色（`chroma_format_idc 0`） | 111 字节，带 `colr` 属性，实际 3 通道 |
| 私有尾部 `QTI ` | 无 | 有 |

---

## 5. 附带发现

1. **[已实测] 整批 `am instrument` 会挂死**：28 个文件一次性跑时，设备端 `com.xdremux.hdrprobe` 进程存活但 CPU 时间 6 秒内零增长、25/30 线程睡眠、无样本文件句柄，且因为报告只在最后写出，整批无结果。改成逐文件跑之后 28 个文件全部成功、无一超时。
2. **[已实测] 设备休眠时 `adb install` 无限挂住**，唤醒后 47 秒完成；`tools/android/hdr_probe.py` 每次调用都会重编译并重装 APK，是「每次都要装一遍」的来源。`android_stage.py` 改为装一次 + `--skip-install` 复用。
3. **[已实测] Apple 模式产物在 LHDR 源上的结构不一致**：`tmap` 的 `pixi` 声明 3 通道，而增益图 `hvcC` 为单色（`chroma_format_idc 0`），仓库加固校验器判为不一致；macOS 27 仍识别并给出 1.18 余量，Android 不识别。UHDR 源的 Apple 产物不存在该现象。
   **补充**：这是有意为之——`iso_validate.rs` 注释写明「声明 RGB `pixi` 覆盖单色增益图是故意的，Google Photos 按声明通道数走」，
   准入校验（`validate_gain_map_graph`）也不查这条，只有报告用的 `validate_gain_map_structure` 会报。
   结合 §4.3 的实测（ColorOS 要真 3 通道），它属于产品决策而非单纯缺陷，已单独立单：
   [defects/20261213-lhdr-apple-gainmap-pixi-hvcc.md](defects/20261213-lhdr-apple-gainmap-pixi-hvcc.md)。
4. **[已实测] 首次开启 P0-1 像素阶段后暴露的新缺陷**：`IMG20260814202514.heic`（UHDR 横构图）在 Apple 与 OPPO 两种模式下
   增益图与主图错位（亮区重心水平偏移约 3.5% 画幅，最大差 0.71 stop），而主图解码、方向声明、增益参数均通过；
   同批另外 5 个样本全部通过。研究分支相对基线只新增了 `xdremux/rust/src/bin/hdr_lab.rs`，因此是 `dev/0.5.0` 既有行为。
   已立单：[defects/20261213-uhdr-landscape-gainmap-misalignment.md](defects/20261213-uhdr-landscape-gainmap-misalignment.md)。
   **后续定位（`1985e93f` 已修复并关闭）**：转换管线无几何错位；系 `tests/hdr_pixels.rs` 中 `colr` 盒偏移错 4 字节、`best_fit` 误选 `BT.709 limited` 与 `centre()` 只取红通道造成，修复后 OPPO 模式全项通过（均差 `0.0051 stop`），Apple 模式仅余已知单通道 `tmap` 强色区误差（归入研究 02）。
5. **[已实测] Google Motion Photo 输出文件名必须在扩展名前以 `MP` 结尾**（核心校验），编排器已按此命名。
6. **[已实测] 已带 Photographic Styles 3 的原片再套 Styles 3 配方会被核心拒绝**；Styles 3 纹理后处理需要 `xdremux/apple-texture-adapter` 的 release 构建。
7. **[已实测] Motion Photo JPEG 尾部带视频，严格的双层 JPEG 校验不再适用**（会误判失败），应以 Motion Photo 校验为准。
8. **[已实测] 尾部清单解析在 Motion Photo 文件上会被视频字节干扰**：Rust 侧 `parse_manifest` 取整段数据里最后一个 `[{`，
   尾部后面还跟着 `mpvd` 视频时，视频里的随机字节可能冒充清单起点，导致 `oppo_details` 读不到尾部。
   `tools/hdr-lab/oppo_tail.py` 改用 `jxrs` 页脚锚定规避；核心侧是否要同样加固待评估。

---

## 6. 耗时与后续

- **耗时（本机实测，常规回归模式 `r4-final`）**：

  | 阶段 | 耗时 |
  | --- | --- |
  | Rust 批处理（35 个任务） | 105 s |
  | macOS 探针（28 个文件） | 4 s |
  | Android 探针（20 个产物） | 27 s |
  | P0-1 像素（6 个样本） | 153 s |
  | **总墙钟（三阶段并行）** | **258 s（门槛 300 s）** |

  回归标记 0 条；Android 20 个文件 0 错误、9 个识别出增益映射。首轮（`r2`）约 8–9 分钟，压缩来自三处：
  ① Android 默认只推产物、不重复推已知源样本（28 → 20 个文件）；
  ② Android 阶段改为一次性批量 `adb push` + 逐文件 `mv`，每文件 adb 往返从 4 次降到 1 次，且探针已安装时自动复用
  （原先每次都重编译 + 重装）；③ macOS / Android / 像素三个探测阶段并行，墙钟取最长者。
- **待办**：
  1. 管线改动：允许 ISO 源导出 OPPO 兼容 HEIC（3 通道增益图 + Exif OPPO 标记位），让 google-heic 能在 OPPO / 一加上点亮 HDR（§4.3 第 5 条）；
  2. 补 OPPO 人像 / 动态照片原片与华为 XMAGE 原片；
  3. 两张缺陷单：[defects/](defects/) 下的 `pixi` / `hvcC`（需产品决策，验证 Google Photos 行为后再改）与 UHDR 横构图增益图错位（已定位为 `hdr_pixels.rs` 测试缺陷并在 `1985e93f` 修复关闭）；
  4. 评估核心侧 `parse_manifest` 是否要像 `oppo_tail.py` 一样用 `jxrs` 页脚锚定（§5 第 8 条）。
