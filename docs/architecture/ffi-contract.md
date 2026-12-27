# Dart ↔ Rust FFI 契约

> 对应代码：`apps/flutter/lib/ffi/xdremux_ffi.dart`（Dart 绑定）、`xdremux/rust/src/lib.rs`（C ABI 导出）、
> `xdremux/rust/include/xdremux_core.h`（cbindgen 生成的 C 头文件，原生 Apple 应用经 `XDRemuxCoreC` 模块导入；
> 改导出后用 `tools/apple/check_header.sh` 校验）。

## 1. 库加载

| 平台 | 方式 |
|---|---|
| Android | `DynamicLibrary.open('libxdremux_core.so')`（jniLibs 打包） |
| iOS | `DynamicLibrary.process()`（静态链接进主二进制） |
| Windows | 安装目录/开发目录搜索 DLL |
| macOS | 多级回退：dylib 裸名（rpath）-> 可执行文件旁 -> `../Frameworks` -> `../../Frameworks` |
| Linux | 多级回退：`XDREMUX_LINUX_RUST_LIB` -> `<exeDir>/lib` -> bundle `lib/` -> 可执行文件旁 -> cargo `target/{release,debug}`（见 `platform-backend.md` §1） |
| 原生 Apple（SwiftUI） | 静态链接 `XDRemuxCore.xcframework`（`xdremux/rust/build_apple.sh`），Swift 直接引用符号，无需 `-u` 保留 |
| 鸿蒙 | `DynamicLibrary.open('libxdremux_core.so')`（`ohos/entry/libs/arm64-v8a/` 打包） |

绑定在 `XdRemuxFFI` 中以 `lookupFunction` 静态缓存。**添加新导出函数时两侧命名必须同步**：Rust 侧 `xdremux_<snake_case>`，Dart 侧 `_<camelCase>`。

## 2. 调用模式

### 2.1 重负载调用必须走 Isolate

转换、写回、分类等长耗时调用一律 `Isolate.run(() => XdRemuxFFI.xxx(...))`（见 `xdremux_service.dart`）。FFI 是同步阻塞调用，直接在主 isolate 会卡 UI。

### 2.2 字符串返回协议（JSON 报告）

返回 `*mut c_char` 的函数（`xdremux_version`、`xdremux_diagnose_portrait`、`xdremux_writeback_returned_photo` 等）：

- Rust 侧 `CString::into_raw()` 交出所有权，内容是 JSON 序列化的报告对象
- Dart 侧用完后**必须**调 `xdremux_free_string(ptr)`，否则泄漏
- 报告字段约定：`success`（bool）、`errorMessage`（可空 string）+ 各功能字段（如写回的 `outputValid`、`rasterWatermarkRestored`、`restoredOppoEntries[]`）
- Dart 侧的契约：`report['success'] != true || report['outputValid'] == false` 即抛 `StateError`

### 2.3 结构体返回协议（不透明指针）

`ConversionResult`、`ClassificationResult`、`ThumbnailResult`、`PreparedTilesResult` 等：Rust 返回 `#[repr(C)]` 结构体（含 Rust 分配的内部缓冲指针），Dart 仅作为不透明句柄传递，**用完必须调对应的 `xdremux_free_*` 函数**。禁止在 Dart 侧解引用内部指针。

### 2.4 路径参数

所有路径用 `*const c_char`（UTF-8）。Rust 侧 null 检查 + UTF-8 校验，失败返回错误 JSON 而非 panic。**Rust 侧永不 panic 越过 FFI 边界**——所有入口都包在闭包里转 `Result`。

### 2.5 进度协议

- `xdremux_progress_begin() -> u32`：申请进度句柄
- `xdremux_progress_report(handle, current, total)`：Rust 内部上报
- `xdremux_read_progress_for(handle, buf: *mut u32)`：Dart 轮询（buf 4 个 u32）
- `xdremux_progress_cancel(handle)`：任意线程请求取消；worker 在下一块瓦片检查点停止，返回失败报告
  `error_message = "conversion cancelled"`，句柄仍由调用方 `xdremux_progress_end` 释放，残留输出由调用方删除。
  取消在 worker 认领句柄之前发出也有效（UI 先申请句柄再派发 worker）。
- `xdremux_progress_end(handle)`：释放

### 2.6 管线与规划（JSON 配置）

`xdremux_convert_pipeline(input, output, config_json, handle) -> char*` 在内核里完成
"转换 → 校验（ISO 增益图 + 按选项追加摄影风格 / 人像结构检查）→ 摄影风格 3 后处理（texture_styles + 语义 matte，
再校验）"，返回 JSON：`success`、`stage`（`config` / `convert` / `verify` / `styles3` / `done`）、`cancelled`、
`errorMessage`、`mode`、`family`、`edrScale`、`gainMapMax`、`outputValid`、`verified`、`styles3Applied`、`grainSeed`。
失败时残留输出由调用方删除；`handle` 与 §2.5 相同，取消时 `cancelled = true`。

配置里的 `hevcEncoder`（可选）指定这一次转换用哪个 HEVC 编码器，取值来自
`xdremux_codec_capabilities` 的 `hevcEncoders`；不写、或写了本二进制没有的名字，都用 `defaultHevcEncoder`。
没有配置参数的入口（实况、写回、旧的 `xdremux_convert*`）用进程级的 `xdremux_set_hevc_encoder(name)`。

`xdremux_plan_output(input, config_json) -> char*` 只读：`classification`（modeKey / folderName / status / hdrKind /
family）、`convertible` 与 `convertError`、`huawei`（isHdr / hasXtstyle / portraitReady，非华为为 null）、`isMotionPhoto`、
`policy`（华为准入：普通华为 HDR 跳过，摄影风格 / 人像可转换 / 动态照片放行）、`output`（fileName、
captureModeFolder、outputModeFolder；Dart 按拍摄模式分目录、Swift 按输出模式分目录，两者都给）。

`config_json` 的键与 Dart / Swift `ConversionConfig` 一致：`outputMode`、`oppoCompatibility`、`oppoCameraTail`、
`applePhotographicStyles`、`applePhotographicStyles3`、`applePortrait`、`fileNameSuffix`、
`categorizeOutputByMode`（旧配置中的 `strictTmap` 键会被兼容忽略）；缺省键取共享默认值，枚举名到 `ConvertConfig` 字节的映射在 `pipeline.rs`（与两端
`rustValue` 表一致，Apple 输出强制 compat=0 / tail=0，摄影风格 3 蕴含摄影风格）。颗粒种子用 Dart `_grainSeedFor`
的哈希。两个返回值都用 `xdremux_free_string` 释放。

## 3. 主要导出清单

| 函数 | 用途 |
|---|---|
| `xdremux_version` | 版本串（与 Cargo 一致） |
| `xdremux_classify` / `xdremux_inspect` | 输入分类 / 结构检查 |
| `xdremux_inspect_photo_details` | 照片详情 JSON（机型、光圈、快门、ISO 等拍摄参数与 HDR headroom；带 OPPO 尾部的文件多一个 `oppo` 对象，见 `modules/photo-details.md`） |
| `xdremux_codec_capabilities` | 编码路径能力报告（是否链接 10-bit x265 等；`hevcEncoders` / `defaultHevcEncoder` 列出本二进制编入的 HEVC 编码器） |
| `xdremux_set_hevc_encoder` | 进程级选择 HEVC 编码器（NULL 或空串恢复默认；本二进制没有该编码器时返回 false） |
| `xdremux_huawei_inspect` | Huawei HDR / 人像 HEIC 只读识别与“无需转换”诊断（含 `xtstyle` 及 `huaweiPortrait` 的 `edof`、`auxC`、`auxl`、`RfDataB` 尺寸/字节形态；不做语义转换） |
| `xdremux_convert` / `xdremux_convert_with_progress` | ProXDR -> ISO 转换（含 Ultra HDR JPEG 输入） |
| `xdremux_writeback_returned_photo` | 回传照片写回（全平台统一） |
| `xdremux_diagnose_portrait` | 人像深度诊断 |
| `xdremux_remux_huawei_portrait` / `xdremux_verify_huawei_portrait_output` | 华为原生人像 HEIC → Apple 兼容人像 HEIC / 输出校验 |
| `xdremux_attach_styles` / `xdremux_attach_style_layers` | 给非 OPPO 照片补风格项；`flags` 位 0 = 2023 styles、位 1 = 纹理/颗粒、位 2 = 12 个语义 matte（华为人像 remux 后调用，免二次编码） |
| `xdremux_style_experiment` | 研究用：替换 styleMetadata 载荷（打过补丁的 bplist） |
| `xdremux_motion_photo_inspect` / `xdremux_motion_photo_split` / `xdremux_motion_photo_extract_still` | 动态照片识别 / 拆分 / 仅提取静帧范围到独立路径 |
| `xdremux_make_live_photo` | 由动态照片源 + 已转换静帧合成 Live Photo，写出 `<out_dir>/<源 stem>.heic` + `.mov` |
| `xdremux_publish_live_photo_pair` | 把已合成的 HEIC+MOV 复制到指定的最终路径；`replace` = 1 替换已有文件，= 0 时目标已存在就失败，并在回滚完整且未改动目标时于报告里带 `targetExists: true`（回滚不完整时为 `false`）。Flutter 平铺输出与原生 Apple 前端发布时调用 |
| `xdremux_live_photo_pair_valid` | Live Photo HEIC+MOV 配对校验 |
| `xdremux_make_live_photo_bundle` / `xdremux_live_photo_bundle_valid` | 把已配对的 HEIC+MOV 打成 `.pvt` 包 / 校验 `.pvt` 包（见 `docs/formats/live-photo-pvt.md`） |
| `xdremux_prepare_tiles` / `xdremux_assemble_tiles` | 分块转换（长图/大图内存控制） |
| `xdremux_verify_output` / `xdremux_verify_styles_output` / `xdremux_verify_styles3_output` / `xdremux_verify_portrait_output` | 输出合法性自检（可解码 + 结构检查）。`xdremux_verify_output` 与标准 ISO HDR HEIC 的准入是同一检查，iPhone 原片同样通过；它只说明文件可读作输出。`xdremux_verify_styles3_output` 另要求 Styles 2 项、`texture_styles` 项和语义 matte 齐全，队列据此判断“请求的结果是否已在文件里”：只带 Styles 2 的文件对 Styles 3 请求仍未完成 |
| `xdremux_inject_texture_styles` / `xdremux_inject_semantic_mattes` | 分层写入基础纹理和语义蒙版 |
| `xdremux_apply_styles3` / `xdremux_attach_style_layers` | 完整 Styles 3 请求在支持的 Mac 上使用原生纹理推理，其他平台使用 Standard。原生推理失败时保留已有输出 |
| `xdremux_progress_cancel` | 取消运行中的转换（见 §2.5） |
| `xdremux_extract_thumbnail` / `xdremux_render_thumbnail` | 取 EXIF / 内嵌 JPEG 缩略图 / 渲染预览 |
| `xdremux_preview_gain_map` | 传入 HEIF 路径和系统解码后主图的显示宽高，仅解码并转正增益图。`PreviewGainMap` 含原尺寸 RGBA8 增益像素、三通道线性倍率、解码指数、偏移和显示范围。`alternate_primaries` 为 0 时沿用主图色域，否则取自 `tmap` 的 H.273 基色编号，交给 [Android Gainmap](https://developer.android.com/reference/android/graphics/Gainmap#setAlternativeImagePrimaries(android.graphics.ColorSpace))。复制后调用 `xdremux_free_thumbnail(result.rgba)` 释放。无法匹配主图时 `rgba.success` 为 false。 |
| `xdremux_convert_pipeline` / `xdremux_plan_output` | 一次调用的转换管线与只读输出规划（见 §2.6），三端共用的策略 |
| `xdremux_free_string` / `xdremux_free_result` / `xdremux_free_classification_result` / `xdremux_free_prepared` / `xdremux_free_thumbnail` | 释放对应返回值（规则见 §2） |

写出 Live Photo 的三个函数（`make_live_photo`、`publish_live_photo_pair`、`make_live_photo_bundle`）的共同规则，实现在 `xdremux/rust/src/live_photo_publish.rs`：

- 写之前先在内存里用配对谓词 `existing_pair_is_valid` 检查这一对；不通过就直接返回错误，目标位置什么也不动。
- 先写到同目录下定长的隐藏新文件（目录）`.xdremux-publish-<run>-<n>.partial`，刷盘后 rename 到最终位置。`<run>` 是每次运行的随机值，不会撞上别的运行（包括被杀掉的运行）留下的名字。替换时，原有文件先改名为 `.xdremux-publish-<run>-<n>.old`；只替换同类条目（文件替换文件，`.pvt` 目录替换目录），不替换目录或符号链接。
- 在支持原子不覆盖改名的文件系统上，所有改名（放到位、移开旧文件、回滚时放回旧文件）都不会覆盖已存在的条目；不支持该原语的挂载（如 macOS FAT / exFAT / WebDAV 等）回退为先查后改名，仅在单进程内按目标目录排队互斥，不保证跨进程原子性。对于会在改名后变更文件身份的网络文件系统，仅在按内容 SHA-256 校验和确认仍是本次写出的文件或目录时才更新身份记录。
- 放到位后逐块回读，内容必须与写入的完全相同（`.pvt` 另查结构和 `metadata.plist`）。回读可能命中系统缓存，能发现写错、截断和写后被改，查不出存储介质本身的损坏。
- 通过后才删掉改名留存的旧文件，并返回 `success: true`。任一步失败都会删掉本次写出的文件、把旧文件改回原名，`errorMessage` 写明原因和回滚结果（`rolled back: …` 或 `rollback incomplete: …`）。
- 输入文件始终只读。进程在放到位与提交之间被杀时会留下隐藏条目：一小时以上的 `.partial` 由下一次往同一目录发布时清掉；`.old` 可能是旧输出的唯一副本，保留不删。

当报告含 `huaweiPortrait` 时，嵌套对象只描述观察到的 ISOBMFF 资源：
`edofItemId` / `edofDimensions` / `edofTileItemIds`、`edofAuxiliaryTypes`（`auxC`）、
`edofAuxlTargets`，以及 `RfDataB` 的 `cdsc` 目标、字节数、观察到的 header/平面
偏移、尺寸、sample 字节数和完整性。`safeToTransform` 固定为 `false`，
`recommendedAction` 为 `inspect-only`；这些字段不代表深度单位、通道语义或 Apple
人像兼容性，Flutter 只提供只读诊断入口，不启动转换。

动态照片报告的 `sourceKind` 还包括 `huaweiOpenHarmonyMotionPhoto`。该类型的
`huaweiMetadata` 只读返回 `coverTimeMs`、`startTimeMs`、`videoId` 和
`deferredVideoEnhanceFlag`；它不等同于 Apple Live Photo 元数据，也不自动触发重编码。

## 4. 变更纪律

1. 改 FFI 签名 = 同时改 Dart 绑定、`xdremux_core.h`（cbindgen 重新生成，`tools/apple/check_header.sh` 校验，`apple-ci.yml` 会拦）、Swift 封装（`apps/apple/Packages/XDRemuxKit`）+ 更新本页表格与函数总数
2. 新增返回堆内存的导出 = 必须配套 free 函数
3. Dart 侧错误处理只依赖 JSON 报告字段，不做异常字符串匹配
4. conformance 测试（`tests/conformance`）覆盖 Rust 侧逻辑；FFI 边界用 `apps/flutter/test/ffi_smoke_test.dart` 冒烟
