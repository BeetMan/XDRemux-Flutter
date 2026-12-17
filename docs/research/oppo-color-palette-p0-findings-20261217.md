# OPPO 调色盘 P0 第一轮真机样本整理（PKJ110 / 17.0.2.300）

> 日期：2026-12-17 晚。设备：PKJ110（OPPO Find X8 Ultra），ColorOS `17.0.2.300(CN01)`，相机 `7.006.430`，图库 `17.31.12`；无线 ADB，经用户授权操作。
> 原始证据：`/Volumes/MacData/XDRemux/research-artifacts/palette-p0-20261217/`（`originals/`、`reports/`、`manifest.tsv`、`sample-summary.tsv/json`、`README.md`）。原片可能含个人场景；只读保存在研究工作目录，不进仓库/不二次分发。
> 本文只整理第一轮已有真机样本，不是完整格式规范或像素算法结论。

## 0. 本轮结果速览

- **11 张最终成片**纳入结构化表：9 张确认调色盘实际生效（Palette 正样本），2 张普通基线；另有 **3 份快速中间态副本**仅作延迟落盘证据，不计最终样本。
- 9 张 Palette 正样本全部为 `filter.info` **228 B、version 5.1**，`isPalette=1`、`paletteAlgoUsed=1`、`portraitMaskUsed=0`、`filterTone/filterSaturation/filterIntensity` 实际值入档；**均无 `portrait_mask_jpeg` / `portrait_mask_jpeg_crypt`**。
- 当前有效调色包括：`qing_tou.bin` 风格 + 中性、`qing_tou.bin` + 影调100、`qing_tou.bin` + 影调100 + 饱和度100（强度100/52），以及一个 **`filterType=""`、`filterEnable=0`、影调100、Palette 实际生效**的无第二段风格样本。
- 普通无 Palette 拍照（A1）两次均为真 HEIC，无 `filter.info`、无 `src.image`，但仍带私有 UHDR 的 `hdr.transform.data` + `local.uhdr.gainmap.data/info`。
- **全程暂无 version 5.2、暂无 encrypted portrait mask**。5.2/crypt 仍只由新版图库静态读取规则支持，真机触发条件未验证。
- 真机操作验证：ADB 可自动拖调色盘二维十字、拖风格强度条、点重置、点快门并截屏读值。柔光选择器目前没成功改档，未生成柔光样本。

## 1. 样本总表（最终成片）

机器表：`research-artifacts/palette-p0-20261217/sample-summary.tsv`，逐项原始解析见 `reports/<id>.json`。`—` 表示对应条不存在或字段无值；JPEG Live Photo 最终版不含 HEIC 的 `src.image` 尾条，所以该行留空。

| ID | 界面/性质 | 实际格式 | 字节数 | `filter.info` version | tone | filterSaturation | intensity | filterType | filterEnable | paletteAlgoUsed | maskUsed |
|---|---|---|---:|---:|---:|---:|---:|---|---:|---:|---:|
| A2-pilot | 已调整 Palette：清透；tone00/sat00/int100/柔光无；桌面遮挡附近试拍 | HEIC | 2,916,112 | 5.1 | 0 | 1.0 | 100 | qing_tou.bin | 1 | 1 | 0 |
| A2-liveon-final | 同一 Palette；正常室内光；Live Photo 开 | JPEG Ultra HDR + Live Photo | 11,082,006 | 5.1 | 0 | 1.0 | 100 | qing_tou.bin | 1 | 1 | 0 |
| A2-liveoff-final | 同上，Live Photo 关后重拍 | HEIC | 2,322,090 | 5.1 | 0 | 1.0 | 100 | qing_tou.bin | 1 | 1 | 0 |
| A2-2110-latest | 同上，重启相机后正常光重拍 | HEIC | 2,310,583 | 5.1 | 0 | 1.0 | 100 | qing_tou.bin | 1 | 1 | 0 |
| A1-baseline | 普通照片、无调色盘/滤镜 | HEIC | 723,614 | — | — | — | — | — | — | — | — |
| A1-repeat | 用户确认就是 A1 基线再拍 | HEIC | 717,769 | — | — | — | — | — | — | — | — |
| B1-tone100 | 标准·原生质感；tone100/sat00/int默认/柔光无；纯基础阶段 | HEIC | 2,370,201 | 5.1 | 100 | 1.0 | 100 | `""`（空） | 0 | 1 | 0 |
| B2 | 清透；tone100/sat-01/int100/柔光无；手动 | HEIC | 2,416,811 | 5.1 | 100 | 0.99000001 | 100 | qing_tou.bin | 1 | 1 | 0 |
| B3 | 清透；tone100/sat100/int100/柔光无；ADB拖十字 | HEIC | 2,409,508 | 5.1 | 100 | 2.0 | 100 | qing_tou.bin | 1 | 1 | 0 |
| B4 | 清透；tone100/sat100/int52/柔光无；ADB拖强度条 | HEIC | 2,381,635 | 5.1 | 100 | 2.0 | 52 | qing_tou.bin | 1 | 1 | 0 |
| B5 | 自动点重置后：清透；tone00/sat00/int100/柔光无 | HEIC | 2,352,359 | 5.1 | 0 | 1.0 | 100 | qing_tou.bin | 1 | 1 | 0 |

补充共同字段：

- 9 张 Palette 正样本均 `srcOrientation=90`、`srcMirror=0`、`softLightEnable=0`、`softLightType=0`、`captureMode="common"`、`portraitMaskUsed=0`。
- 色温/曝光统计（色温、luxIndex）：A2 pilot 4572/512.75；A2 normal-light 系列 4595 或 4555，luxIndex≈395–396；B1标准 4555/394.705；清透各张主要落在 4572/≈394.8–395.4；均为文件读到值，不当独立场景计量。
- 所有最终样本的 avgLuma@216、brightLuma@220、darkLuma@224 均读到 0.0；旧 Find X10 5.1 样本该三处有值，本轮没有复现非零。原因未知（可能本机型字段写0、算法配置不同或偏移语义需重审），不把0当真实亮度。
- 所有 Palette 正样本 `filter.info` 都是 228 B；基线成片 `filter.info` 不存在。

## 2. 尾部结构对照（已实测）

### 2.1 HEIC Palette 正样本（8张）

均为真 HEIC `ftypheic` 容器；`jxrs` 私有尾含 6 条：

1. `filter.info` 228 B，头为 version f32≈5.1。
2. `hdr.transform.data` 4,300 B，头 `33 33 b3 3f`（≈1.4 f32）。
3. `local.uhdr.gainmap.data`，JPEG SOI `FF D8 FF E0...`，大小按场景约 227–242 KB。
4. `local.uhdr.gainmap.info` 80 B（20 个 f32，头为二进制 1.0）。
5. `private.emptyspace` 4 B，重算后的长度值。
6. `src.image`，JPEG SOI，约 1.586–1.619 MB。

8张具体大小：

| ID | gainmap.data | src.image |
|---|---:|---:|
| A2-pilot | 116,587 | 1,964,143 |
| A2-liveoff-final | 227,662 | 1,586,107 |
| A2-2110-latest | 228,311 | 1,592,545 |
| B1 | 242,899 | 1,601,021 |
| B2 | 241,360 | 1,608,179 |
| B3 | 240,934 | 1,619,554 |
| B4 | 233,615 | 1,600,781 |
| B5 | 230,455 | 1,614,312 |

无任何 `portrait_mask_jpeg`、`portrait_mask_jpeg_crypt` 或 `filter.info 5.2`；在全部正样本上，`portraitMaskUsed=0` 与无 mask 条目一致。

### 2.2 普通基线 HEIC（A1×2）

- 仍是私有 UHDR：`hdr.transform.data` 4,300 B、`local.uhdr.gainmap.data` 232,017 / 230,270 B、`local.uhdr.gainmap.info` 80 B、`private.emptyspace` 4 B。
- **无 `filter.info`、无 `src.image`、无 mask**。所以“普通无调色盘”不等于无私有 HDR 尾，而是无 Palette 配方部分。
- 用户确认第二张是 A1 再拍；不把 21:19 那张称作有效 Palette 或 B0 中性对照。

### 2.3 Live Photo 开的最终版：JPEG，不是 HEIC

- `liveon-final_…jpg`，11,082,006 B，标准 Ultra HDR JPEG（`hdrgm` XMP/MPF/Display P3/Exif），`jxrs` 最终尾 7 条：`filter.info`、`hdr.transform.data`、`capture.mode`、`fb.param`、`live.subVideo`、`live.subVideoSize`、`private.emptyspace`。
- `filter.info` 与 A2 系列语义一致：v5.1、qing_tou、tone0/sat1.0/int100、isPalette1/algo1/mask0；但**没有 HEIC 的那对 `local.uhdr.gainmap.*` 与 `src.image`**。
- 实测结论：Live Photo 开可产出带 Palette 私有尾的 JPEG Ultra HDR 最终成片；关闭后最终回到 HEIC。不能把上一行写成“HEIC 的字段在所有 JPEG 都缺所以 Palette 没生效”。

### 2.4 快速中间态 ≠ 最终成片（已实测的时序坑）

三次拍摄后立即拉取到同名文件，后来发现被替换：

| 历史快照（仅本地研究副本） | 立即读到 | 后来设备最终版 |
|---|---|---|
| Live Photo开 20:55:39 | JPEG UltraHDR 2,333,853 B，仅4 B `private.emptyspace`占位，无 filter.info | JPEG LivePhoto 11,082,006 B，有完整 Palette filter.info + live.subVideo |
| Live Photo关 20:56:48 | 文件名.heic，实际JPEG 2,337,211 B，仅占位 | 真HEIC 2,322,090 B，6条完整尾 |
| B1 21:15:11 | 文件名.heic，实际JPEG 2,392,163 B，仅占位 | 真HEIC 2,370,201 B |
| B4 21:31:37 | 文件名.heic，实际JPEG，mode770，持续约2分钟 | 约21:33:43变mode660、真HEIC 2,381,635 B |

**结论**：快门回执/缩略图/首次出现的.jpg或.heic都不可靠；必须等设备最终态（真 HEIC magic、权限/大小稳定、尾含预期项）再分析。中间态 JPEG 不含 Palette `filter.info` 不能用于否定最终 Palette 落盘。延迟从数秒到两分钟以上不等，原因未测。

## 3. 参数语义：哪些已实测、哪些只是工作假设

### 3.1 界面值 → `filter.info`

| 参数 | 界面实测 | 文件实测 | 判断 |
|---|---|---|---|
| 影调 | 00 → 0；100 → 100（B1/B2/B3/B4） | `filterTone` 0 或100 | **已实测**直接记录整数；只到边界0与100，未测中间线性 |
| 饱和度 | -01 → 0.99；00 → 1.0；100 → 2.0 | `filterSaturation` 对应 | **已实测**三点；`1+UI/100` 是符合这三点的**工作假设**，不可说全局已证实 |
| 风格强度 | 52 → 52；100 → 100 | `filterIntensity` 逐值相等 | **已实测**两个点；0/中间曲线待补 |
| 柔光 | 仅测“无” | `softLightEnable=0,softLightType=0` | 非零档位未测，ADB自动拖动未成功 |
| 风格 | 清透·原生质感 | `filterType="qing_tou.bin"` | **已实测**映射；其他风格未拍 |
| 无专属风格 | 标准·原生质感 | `filterType=""`（空字符串） | **已实测** B1；并非字符串 `"default"` |
| 重置 | 点左下重置 | B5 tone0,sat1.0,int100，仍 qing_tou | **已实测**恢复三个数值默认；是否保留风格受当前状态影响，本次保留清透 |

### 3.2 何时才落 Palette 元数据（已测边界）

| 情形 | 样本 | Palette 私有元数据 | `filterEnable` / `filterType` |
|---|---|---|---|
| 普通无调色盘/滤镜 | A1×2 | 没有 `filter.info`，4条UHDR尾 | 无 |
| 已选清透，参数全中性，强度100 | A2正常光×3、B5重置 | **有**，isPalette1/algo1 | 1 / `qing_tou.bin` |
| 标准风格，tone100，无其他变化 | B1 | **有**，isPalette1/algo1 | 0 / `""` |
| 清透，tone100，sat -1/100，强度100/52 | B2/B3/B4 | **有**，isPalette1/algo1 | 1 / `qing_tou.bin` |

- 固件不是“进入调色盘界面就必写”：已调整过 Palette 不等于每次都有效；普通基线无。
- 清透即便三数值全中性也写 Palette 元数据；标准全中性那张最终按普通基线/无 Palette 元数据保存（用户明确归为 A1）。→ **是否有有效风格，不是只看 tone 是否非0。**
- B1 的 `filterEnable=0` 与空 filterType、但 `isPalette=1 && paletteAlgoUsed=1` 并存：它提示无第二段具名风格/LUT，仍可执行 Palette 基础调色；字段的精确命名还需更多样本验证。
- B1（标准tone100，空type/filterEnable0）与B2（清透tone100，qing_tou/filterEnable1）对照：同样tone100，可分别研究纯基础阶段与叠加 qing_tou 风格的效果；目前只有元数据，还没有像素差值结论。

## 4. 可用于 P1 的干净/近似对照组

| 对照 | 控制住的量 | 有意变化 | 注意 |
|---|---|---|---|
| A1 vs A2-2110-latest | 同正常室内光、普通1x；A1无Palette | Palette开启当前清透状态，tone0/sat0/int100/无柔光 | 两者不同时拍摄，构图/明暗略变；A2多 filter.info+src.image，输出size更大；不能把全部像素差归因算法 |
| A2-2110-latest vs B5 | 均清透/中性/tone0/sat1.0/int100、temp4555、lux≈395 | 重拍与重置后重拍 | 很好的重复性对照，字段完全一致；证明样本不是偶然 |
| A2-2110-latest vs B2 | 同清透/int100/无柔光/色温4572 vs4555近似 | tone0→100；sat UI00→-01(1.0→0.99) | 近似tone主效应；需要把微小饱和度写进回归/模型 |
| B2 vs B3 | 同清透/tone100/int100/无柔光/色温4572 | sat UI -01→+100（0.99→2.0） | **干净饱和度强正向对照** |
| B3 vs B4 | 同清透/tone100/sat100/无柔光/色温4572/lux≈394.79 | style intensity100→52 | **干净风格强度对照**，适合分析 Meishe 阶段混合 |
| B1 vs B2 | tone100、intensity100、同正常光 | 标准空风格/filterEnable0 vs 清透qing_tou/filterEnable1 | 用来隔离第二段风格是否参与；其他 status场景统计略差 |

像素级比较尚未开始；以上是元数据匹配后可立项的对照，不声称已观察出调色效果大小。

## 5. 仍未覆盖（不要填入“已支持”）

- `filter.info version 5.2`、`portraitMaskUsed=1`、明文/加密人像遮罩：**没有一张真机样本**。下一轮需 Portrait/有真人主体，检查开关/模式；当前仅静态图库消费者规则。
- 其他风格：只测到 `qing_tou.bin` 与空类型；`hu_po.bin`、Night、Style/Vibe 等未测。
- 柔光非零：未知实际字段值/强度档位；整组无正样本。
- 影调负值、饱和度负满量程、强度0、中间tone/sat关系、多次参数变化是否累加：未测。
- 前置/后置变化、横竖旋转、镜像：目前全为后置默认方向90不镜像。
- HDR开/关或无HDR场景差异：这批都有私有UHDR尾；Live Photo开最终是JPEG UltraHDR，不能替代 HDR 场景对照。
- 像素模型：未开始；本文件只给元数据/结构规律。

## 6. 下一轮优先（按投入产出）

1. **先整理/分析已有样本，不急着继续盲拍**：P1 可先用现有 A1/A2/B1-B5 做尾部与字段表、提取 `filter.info` schema/验证器；有足够字段变化点。
2. 若要补真机单点，优先 **真人 Portrait/人像保护**，这是唯一可能进入 v5.2/crypt 的高价值未知；没有对象前不空等。
3. 柔光可手点一次“弱/中”并截图告诉我们实际文字；若可自动控制再补，不阻塞。
4. 非必须的扩展样本：清透下把十字拖到**左侧负饱和度**；强度拖到最左/0；其他风格界面名+一张。每个先截屏读实际值，不追求精确目标。
5. P4算法可先以 B3/B4 风格强度对照 + A2/B2 tone对照做预研，但需在G2产品决定后投入；不要用UI色板ARGB代替原生公式。

## 7. 证据完整性

- `sample-summary.tsv` 11行最终样本，字段由脚本只读解析每个原文件生成；`sample-summary.json` 保留每个 manifest 与完整解析。
- `originals/<file>.sha256` 保存设备/本地一致哈希；原文件不修改。
- `manifest.tsv` 13行 = 11最终 + 2历史quick副本；更新时字段以实际文件/界面截图为准。
- `README.md` 保存每批操作、纠正记录（默认误称、B0误命名、中间态误判）与自动操作坐标；错误的旧解释保留可见，避免后续再引用。
- 工具：`tools/inspect_palette.py`（只读尾/manifest/filter.info/顶层box摘要）。相机操作只使用 `adb shell input tap/swipe/motionevent/keyevent`、截图与拉取，无修改系统文件或照片。
