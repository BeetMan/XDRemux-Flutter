# 照片详情（photo_details / oppo_details）

> 对应代码：`xdremux/rust/src/photo_details.rs`（EXIF、HDR 摘要）、`xdremux/rust/src/oppo_details.rs`（OPPO 私有尾部）、FFI `xdremux_inspect_photo_details`。
> Flutter 侧：`apps/flutter/lib/models/oppo_tail_details.dart`、`lib/main.dart` 的 `PhotoDetailsContent`。
> 探针：`oppo_details_probe`（逐个文件打印 `oppo` 对象，加 `--entries` 连条目清单一起打印）。

## 1. 报告结构

`xdremux_inspect_photo_details` 返回一个 JSON 对象。拍摄参数和 HDR 摘要是顶层的键（`model`、`fNumber`、`hdrKind`、`edrScale` 等）。文件带 OPPO 尾部时多一个 `oppo` 对象，没有尾部时没有这个键。

`oppo` 只报告布局核对过的字段。读不到或校验不过的字段直接省略，不填默认值；其余条目只列名字和大小。

| 键 | 内容 | 来源条目 |
|---|---|---|
| `entries` | 尾部清单，每项 `name`、`length`，按清单顺序 | 尾部 JSON 清单 |
| `device` | 相机印在水印里的机型名 | `watermark.device` |
| `watermark.kind` | `png`、`frame`、`unknown`、`none` | `watermark`、`watermark.master.params` |
| `watermark.width` / `height` | PNG 叠加层的尺寸（`png`） | `watermark` 的 IHDR |
| `watermark.style` | 样式名（`frame`） | `watermark.master.params` 的 4 到 67 字节 |
| `watermark.picture` / `margins` | 边框内画面的矩形和四边边框宽度（`frame`，且矩形通过校验时） | `watermark.master.params` 末尾块 |
| `filter` | 滤镜配方，见 §2.3 | `filter.info` |
| `galleryEdit` | 图库再编辑工程状态，见 §2.5；仅 `wtmk` JPEG 输出 | `edit.project.config`、`edit.project.save_option`、`edit.project.entity` |
| `portrait` | 人像景深数据，见 §2.4 | `rear.depth.config` 或 `front.depth.config` |
| `sourceImage` | 未处理原图的宽高 | `src.image` |

## 2. 各字段的依据

### 2.1 机型名

`watermark.device` 是一个版本 float、一个字节、然后是以 NUL 结尾的名字。**已实测**（2026-11-17，85 个本机文件）：长度 43、47、80 三种，版本 1.0、1.1、1.2，名字都从第 5 字节开始；机型有 Find X8 Ultra、Find X10、Find X6 Pro、Find X7 Ultra，另有一个文件写的是型号代码 `PJE110`。

### 2.2 水印

- `png`：`watermark` 条目以 PNG 签名开头。
- `frame`：有 `watermark.master.params`。画面矩形经 `container::watermark_frame_picture_rect` 读取，只认三种核对过的样式，布局和校验见 `formats/oppo-watermark.md` §4.3。其他样式只报样式名。
- `unknown`：有水印条目，但两种都不是。本机有 2 个这样的文件，只带 `watermark.device` 和 `watermark.params`。
- `none`：没有水印条目，或者只有 `watermark.device`（Find X10 关闭水印拍的原片）。

**已实测**（2026-11-17，100 个带尾部的本机文件）：`frame` 39 个，全部读到矩形（含 5 个 JPG）；`png` 13 个；`unknown` 2 个；`none` 46 个。

### 2.3 `filter`

字段顺序和各字段出现的版本来自相册 17.24.12 的解析类，见 `research/oppo-gallery-17.24.12-20261114.md` §1。

| 键 | 偏移 | 出现条件 |
|---|---|---|
| `version` | 0（float） | 总是 |
| `intensity` | 4 | 总是 |
| `sourceOrientation` | 8 | 总是 |
| `mirrored` | 12，等于 1 时为真 | 总是 |
| `softLight` | 16，非 0 时为真 | 总是 |
| `enabled` | 24，非 0 时为真 | 总是 |
| `lut` | 28，100 字节的字符串 | 非空时 |
| `colorTemperature` | 128（float） | 版本 ≥ 2.0 |
| `luxIndex`、`saturation` | 132、136（float） | 版本 ≥ 4.0 |
| `palette`、`tone`、`captureMode` | 140、152、156 | 版本 ≥ 5.0 |

- 版本不在 1 到 100 之间，或者条目不足 128 字节时，整个 `filter` 不报告。
- 没有报告的字段：`softLightType`、`paletteAlgoUsed`、`portraitMaskUsed`，以及版本 5.1 的三个亮度值（文件里的位置和解析类算出来的位置不一致，见研究笔记）。
- **推断**：偏移 16 和 20 哪个是开关、哪个是类型，只有标签顺序作依据；本机原片里两者的值总是相同。
- **未验证**：`colorTemperature` 和 `luxIndex` 的单位。界面只显示数值，不加单位。
- **已实测**（2026-11-17）：53 个带 `filter.info` 的本机文件，版本 4.0 的 50 个，5.1 的 3 个（Find X10，`captureMode` 是 `common`）。
- **固件静态证据**（2026-12-17，ColorOS 17.0.2.300 / 相册 17.31.12）：版本 5.2 的字段布局未变，上面的读法继续适用；5.2 只改变调色盘人像遮罩的载体，改从尾部 `portrait_mask_jpeg_crypt` 条目读取。尚无 17.0.2.300 真机样张实测，见 `research/oppo-camera-pipeline-17.0.2.300-20261217.md`。该条目和其它未识别条目一样会出现在 `entries` 清单中，不报告内容。
- **Gallery 再编辑另存**（2026-12-17 真机）：再编辑后输出标准 Ultra HDR JPEG + `NUL+"wtmk"+u32` 私有尾。此 JPEG 的 `filter.info` **保留拍摄时基线**（如 `intensity=52`），不随 Gallery 滑块改写。`filter` 仍原样报告基线；当前值从 `galleryEdit.current` 读取，界面不得把基线当当前强度。见 §2.5 与 `validation/oppo-gallery-palette-reedit-20261217.md`。

### 2.4 `portrait`

- 后摄（有 `rear.depth`）：`camera` 为 `rear`，`fNumber` 取 `rear.depth.config` 偏移 292 的 `currentFNumber`。
- 前置（有 `front.depth`）：`camera` 为 `front`，`depthWidth`、`depthHeight`、`faceCount`、`mirrored`、`fNumber` 取自 `front.depth.config`，字段表见 `modules/portrait-pipeline.md` §3.2。
- **已实测**（2026-11-17）：本机 8 张后摄人像的光圈是 9.0、4.5、3.5；2 张前置人像都是 820×616、1 张人脸、镜像、光圈 4.5。

### 2.5 `galleryEdit`

仅当文件具有校验通过的 Gallery `NUL+"wtmk"+u32(manifest+9)` JPEG 尾时附在 `oppo`。Rust 在 `container.rs::gallery_wtmk_footer` 校验 JPEG 头、尾部 tag、长度和每条反向 offset 的范围；`oppo_details.rs::gallery_edit` 只输出核对过的字段，不输出许可证路径、缓存键或工程临时文件路径。

| `galleryEdit` 键 | 含义 |
|---|---|
| `footerTag` | 实测 `wtmk` |
| `effectName`、`effectVersion` | `edit.project.config` 的效果对象；实测 `FilterEffect`、`0.1` |
| `strength` | 当前纯数值强度，实测 `0.97`、二次编辑 `0.55`（0..1） |
| `paletteAlgoUsed`、`portraitMaskUsed`、`lutType` | 当前工程的算法标志/类型（前两项为布尔，最后为 JSON 整数） |
| `saveOption` | `qualityValue`、`sizeGradeValue`、`customLongSide`，实测 97/100/0；是重编码质量选项，不是调色强度 |
| `hasContentEdit` | `edit.project.entity` 布尔，实测 `false`；不单独用来判断是否编辑过 |
| `current` | 当前有效滤镜，字段形状同 `filter`。以 `filter` 基线为底，叠加工程中 `global_key_execute_command` 指向的风格、该风格数值键（0.97→`intensity` 97）、tone、saturation、色温、照度、captureMode、softlight、palette。`enabled=true` 表示已保存的 FilterEffect 有效；`version` 是基线协议版本，不是工程版本。 |
| `error` | `edit.project.config` 缺失、JSON 损坏、没有 FilterEffect 或参数缺失时给出，且**不填 `current`**，不把基线猜成当前。 |

- 当前强度换算：`strength × 100` 后保留两位；`0.97 → 97.0`，`0.55 → 55.0`。UI 按整数显示。此换算只用于已观察到的 Gallery FilterEffect 系数与相机 `filterIntensity` 0..100 的显示统一。
- `filter.info` 逐字节基线与 `edit.project.config` 当前层同时在报告中保留；两者冲突是预期（拍摄52，图库当前97/55）。
- Gallery 真实输出已由 Rust `oppo_details::inspect` 核对：第一份 `filter.intensity=52`、`galleryEdit.current.intensity=97.0`、`strength=0.97`；第二份基线仍52、当前55.0、`strength=0.55`。
- 本轮仅只读展示。没有写回/生成/伪造 `wtmk` 或 Gallery 工程；`strip_oppo_tail` 对 JPEG 不删 Gallery 尾，有单测保证。

## 3. 界面

Flutter 详情页在「HDR & 动态范围」之后多一个「OPPO 私有数据」分组，文件没有尾部时不出现。「复制全部信息」也带上这一组。

| 行 | 内容 |
|---|---|
| 水印机型 | `device` |
| 水印 | 烘焙边框、PNG 叠加层加尺寸、类型未识别、无 |
| 水印样式 | `watermark.style` |
| 边框内画面 | 画面宽高和四边边框宽度 |
| 滤镜 | LUT 名、强度、柔光、调色盘；普通文件取 `filter`，`galleryEdit.current` 存在时取当前值；`enabled` 为假时显示「未启用」 |
| 拍摄基线 | 仅 Gallery `wtmk` 成功读出当前层时，用同一配方格式显示 `filter` 的拍摄时值（如强度52），与当前滤镜分行 |
| 图库当前滤镜 | `wtmk` 工程损坏/不支持时显示当前滤镜未知，不把基线行冒充当前；基线仍单独显示 |
| 拍摄时的光线 | 色温和照度指数 |
| 相机记录的模式 | `captureMode` |
| 原图方向 | `sourceOrientation`，镜像时注明 |
| 滤镜数据版本 | `version` |
| 人像景深 | 前置或后摄、景深平面尺寸、虚化光圈、人脸数、镜像 |
| 未处理原图 | `src.image` 的宽高 |
| 尾部条目 | 条目数和总大小 |
| 条目清单 | 每个条目的名字和大小，可选中复制 |

界面没有显示 `saturation` 和 `tone`；它们保存在报告 JSON 中。

Flutter `oppo_tail_details.dart`、Apple `VendorPrivateInfo.swift`、Harmony `VendorPrivateInfo.ts` 都已消费同一 `oppo` JSON 对象并采用相同优先级。三端均对损坏的 `galleryEdit` 有回归测试。

## 4. 验证

- **已实测**（2026-11-17）：`oppo_details_probe` 跑了本机 203 个 HEIC / JPG，100 个带尾部，没有报错。
- **已实测（2026-12-17 T1）**：Rust `cargo test --lib` 479 passed / 4 ignored（全量库单测；其中 `oppo_details::tests` 11 条，`container::tests` 15 条）；Flutter `test/oppo_tail_details_test.dart` 10 passed；Apple `swift test --filter PhotoDetailsTextTests` 7 passed；Harmony `node tests/vendor_private_info_test.mjs`通过。两份真实 Gallery JPEG 已通过临时 Rust probe 核对报告。
- **未验证**：没有在真机或模拟器上打开过详情页，界面只通过组件测试渲染过。
- 详情页在 320 宽、2 倍字号下有一处横向溢出 11 像素（`main.dart:7025` 的底部按钮行），加这个分组之前就有，这次没有改。
