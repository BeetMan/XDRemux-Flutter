# XDRemux 技术文档索引

面向贡献者与逆向研究者的技术文档体系。产品介绍见根目录 `README.md`。

## 阅读路径

**新人上手**：overview -> data-flow -> platform-backend
**排障定位**：platform-backend（先确定看哪份代码）-> 对应模块页
**格式逆向**：formats/ 全部 + `docs/standards/`（ISO 标准中译）
**改 FFI**：ffi-contract（必读契约；改完重新生成 `xdremux_core.h`）
**发版**：operations/releasing

## 架构（architecture/）

| 文档 | 内容 |
|---|---|
| [overview.md](architecture/overview.md) | 仓库布局、四层架构、服务清单、版本策略 |
| [data-flow.md](architecture/data-flow.md) | 转换与写回两条主数据流、平台后端矩阵 |
| [platform-backend.md](architecture/platform-backend.md) | 各平台实现路径、文件访问规则、打包踩坑 |
| [ffi-contract.md](architecture/ffi-contract.md) | Dart↔Rust FFI 契约、内存协议、导出清单 |

## 格式逆向（formats/）-- 本项目核心资产

| 文档 | 内容 |
|---|---|
| [oppo-proxdr.md](formats/oppo-proxdr.md) | ProXDR 文件解剖、尾部 manifest、LHDR/UHDR、尾部策略 |
| [oppo-watermark.md](formats/oppo-watermark.md) | 两类水印、画布几何、边框带检测校准、编码约定 |
| [apple-photographic-styles.md](formats/apple-photographic-styles.md) | 风格编辑图层结构、bplist、生成策略 |
| [iso-21496-1-gainmap.md](formats/iso-21496-1-gainmap.md) | 增益映射转换与编码约束 |
| [hevc-hevc-conventions.md](formats/hevc-hevc-conventions.md) | 范围/矩阵/传输函数实测约定、双解码器验证法、陷阱清单 |
| [live-photo-pvt.md](formats/live-photo-pvt.md) | Apple Live Photo `.pvt` 包结构、写入规则、照片 App 导入验证 |

## Rust 模块（modules/）

| 文档 | 内容 |
|---|---|
| [container-isobmff.md](modules/container-isobmff.md) | 容器解析/重建、rewrite_primary_grid 手术模板 |
| [hevc-x265.md](modules/hevc-x265.md) | 编码 API 面、调用纪律、四平台 x265 构建 |
| [styles-pipeline.md](modules/styles-pipeline.md) | 风格管线 scaffold->assemble、引用图语义 |
| [watermark-restore.md](modules/watermark-restore.md) | 水印恢复 API 与不变量 |
| [portrait-pipeline.md](modules/portrait-pipeline.md) | 人像深度转换、disparity 标定现状 |
| [photo-details.md](modules/photo-details.md) | 照片详情报告、OPPO 私有数据各字段的依据 |

## 应用（app/）

| 文档 | 内容 |
|---|---|
| [flutter-app.md](app/flutter-app.md) | 页面/服务/模型结构、术语规范、双语层 |
| [workflow-design.md](app/workflow-design.md) | 四步工作流状态机、donor 配对、检查点 |
| [motion-photo-ui-design.md](app/motion-photo-ui-design.md) | 动态照片四档策略、识别时机、3a/3b 设计记录 |
| [android-integration.md](app/android-integration.md) | SAF 原则、原生组件、构建锁死项、调试速查 |
| [apple-integration.md](app/apple-integration.md) | macOS dylib 打包、iOS 静态库、分发现状 |
| [`apps/apple/README.md`](../apps/apple/README.md) | 原生 SwiftUI 前端（0.1.2 预发布）：目录结构、iOS 模拟器、macOS CLI `xdremux` |

## 测试与运维

| 文档 | 内容 |
|---|---|
| [testing/conformance-suite.md](testing/conformance-suite.md) | 对拍套件、golden corpus、加用例流程 |
| [testing/styles-hdr-device-checklist.md](testing/styles-hdr-device-checklist.md) | Styles HDR 缩略图真机 A/B 测试清单（样本矩阵、自动预检、Photos 步骤、判定口径） |
| [operations/building.md](operations/building.md) | 跨平台构建（含 Linux 本地开发）、变体说明（含鸿蒙 hap） |
| [operations/releasing.md](operations/releasing.md) | 发版清单、资产命名、鸿蒙本地发布、历史踩坑 |
| [operations/ci.md](operations/ci.md) | 九个 workflow 剖析（触发规则、runner 矩阵、修改纪律） |
| [operations/installing.md](operations/installing.md) | 各平台侧载与 macOS 授权步骤 |
| [operations/current-status.md](operations/current-status.md) | **当前开发状态快照**：发布版本、主线能力、开放 PR 与维护重点；超过约两周即重写，历史快照按日期归档为 `archive/current-status-YYYYMMDD.md`（上一版 [20261211](archive/current-status-20261211.md)） |
| [screenshots/apple-native-0.1.0/README.md](screenshots/apple-native-0.1.0/README.md) | 原生 Apple 0.1.0 的 macOS、iPad / iPhone 真机与 Duo 模拟器截图证据 |
| [testing/local-transfer-p30.md](testing/local-transfer-p30.md) 等 `testing/local-transfer-*.md` | 局域网互传各阶段真机记录（P1–P32，20 余篇）：Windows / Android / OHOS 与官方 LocalSend 互通、发现顺序、收件箱对账、崩溃与运行时边界 |

## 写作与证据规范

| 文档 | 内容 |
|---|---|
| [style-guide.md](style-guide.md) | 术语表、文档类型与模板、证据三类标记（已实测/推断/未验证）、排版与双语规则、提交前清单 |

## 研究记录（research/）

| 文档 | 内容 |
|---|---|
| [research/README.md](research/README.md) | research 目录说明：研究/反向工程记录的边界与文档类型 |
| [ColorOS 17 风格控件与 Flutter 落地路线](research/coloros17-flutter-ui-20261226.md) | 固件尺寸、六端原型与 1.5 界面重设计的分阶段依据 |
| [local-transfer-poc.md](research/local-transfer-poc.md) | 内置传输 P0：固定 LocalSend Rust 核心、Windows/Android 双向保真及平台边界 |
| [harmonyos-support.md](research/harmonyos-support.md) | 鸿蒙支持研究全记录（已落地为正式平台） |
| [motion-photo-parser-differential.md](research/motion-photo-parser-differential.md) | Motion Photo 解析器 Swift/Python/Rust 三方差分（12/12） |
| [motion-photo-liblivephoto-diff-20261115.md](research/motion-photo-liblivephoto-diff-20261115.md) | Motion Photo 解析器对拍 xdremux-core vs LibLivePhoto（真机 21/21 一致；三星只写 SEF 的动态照片未识别；导出视频带厂商尾字节），工具 `tests/motion-diff` |
| [styles-upstream-logic-comparison.md](research/styles-upstream-logic-comparison.md) | key1 布局 + constrained solver 研究（研究闭环定案） |
| [styles-upstream-20261024-gap.md](research/styles-upstream-20261024-gap.md) | 上游 Styles 分支 vs 我方差距（2026-10-25，含差距矩阵与 P0 建议） |
| [x265-main10-feasibility-20261025.md](research/x265-main10-feasibility-20261025.md) | x265 Main10（10-bit）可行性：multilib 构建/链接配方、单帧 Rext 坑、接入风险 |
| [gainmap-decode-feasibility-20261025.md](research/gainmap-decode-feasibility-20261025.md) | tmap 增益图解码可行性：item 布局实测、rust_h265 仅支持 4:2:0、三条可行路径 |
| [ohos-hw-hevc-20261115.md](research/ohos-hw-hevc-20261115.md) | 鸿蒙硬件 HEVC 编码可行性：x265 NEON 实测（输出逐字节相同，快 1.4–2.3 倍）、AVCodec 能力对照、真机阶段 0 计划 |
| [cast-to-key1-study.md](research/cast-to-key1-study.md) | cast→key1 映射研究（结论：不存在文件级映射） |
| [reverse-key1-eval-20260825.md](research/reverse-key1-eval-20260825.md) | ReverseKey1 Core ML 批量评估（34 样本） |
| [native-fidelity-gap.md](research/native-fidelity-gap.md) | 合成输出 vs iPhone 原生差距分析（含联合编辑终局实验） |
| [upstream-issue-macos27-private-api.md](research/upstream-issue-macos27-private-api.md) | macOS 27 私有 API issue 草稿（已关闭：上游自修） |
| [oppo-gallery-17.10.5.md](research/oppo-gallery-17.10.5.md) | ColorOS 相册 17.10.5 静态阅读：HDR / 编辑 / 人像机制、OPPO 尾部布局实测、Find X8 Ultra 前置人像与大水印 |
| [oppo-gallery-17.24.12-20261114.md](research/oppo-gallery-17.24.12-20261114.md) | ColorOS 相册 17.24.12 增量核对（2026-11-14）：`filter.info` 字节布局、大师水印画框四角读法与 `dp2Pixel`、gain map 合成对照 ISO 21496-1、OLive XMP 属性；附探测脚本 `oppo_gallery_tail_probe.py` |
| [oppo-camera-pipeline-20261130.md](research/oppo-camera-pipeline-20261130.md) | OPPO 相机拍照流程逆向（2026-11-30，PKJ110 / ColorOS 17.0.1.201）：应用→OCS/camera2→camx/CHI→APS 的分层链路、613 个 `com.oplus.*` 私有键、TurboHDR/LocalHDR/JpegR 三条 HDR 路径、BasicTone 3D LUT、私有尾部打包与真机样张对齐 |
| [oppo-camera-pipeline-evidence-20261130.md](research/oppo-camera-pipeline-evidence-20261130.md) | 上篇的证据与复现：payload/EROFS 提取步骤、39 条尾部 entry↔Java 字段↔OCS 键映射、关键符号与配置清单；附工具 `tools/research/oppo_payload_extract.py` |
| [styles-key1-color-grid-20261030.md](research/styles-key1-color-grid-20261030.md) | Standard key 1 拟合在 Photos 画色格的复现与判定（结论：key 1 回 identity，PR #38） |
| [huawei-xmage-format.md](research/huawei-xmage-format.md) | 华为相机 HDR（XMAGE）表示法与能否纳入转换管线、鸿蒙图库输出需求 |
| [oppo-proxdr-families.md](research/oppo-proxdr-families.md) | Find N3 / Find X8 Ultra ProXDR 采样分析（2026-09） |
| [iphone-18-pro-notes.md](research/iphone-18-pro-notes.md) | iPhone 18 Pro（iOS 27）新拍摄模式：样张 EXIF / MakerNote / 容器结构 |
| [upstream-20261030.md](research/upstream-20261030.md) | 上游 PR #83–#90 进展与差距矩阵（2026-10-30，11-04 追加复查）：Standard key1 identity 定案、GPLv3 改授权、研究仓迁移、显式 BT.2020 PQ/HLG 导出；含 P0/P1/P2 规划 |
| [upstream-20261115.md](research/upstream-20261115.md) | 上游未合并 PR #91–#97 与周边仓（2026-11-15）：Apple → 安卓动态照片导出、双层 HDR JPEG、MakerNote 风格标志、LibLivePhoto、libheif ISO tmap 与 GB/T 48347；含 P1/P2 规划与待决策项 |
| [upstream-20261212.md](research/upstream-20261212.md) | 上游 v1.5 发布准备与 #121 portable inference 复查（2026-12-12）：Draft Release 状态、#120/#121 范围分叉、当前 CI、GPL/release 工程、`cdsc`/`auxl` 与 portable inference 跟进建议 |

## 路线图

- [XDRemux 1.5 · 全平台开发与发布计划](plans/v1.5.0-release.md)
- [1.5 · 上游同步进度与 U1–U7 任务书](plans/v1.5.0-upstream/README.md)
- [1.5 · 第九批静态摄影风格与 Android 动态照片](validation/v1.5.0-batch9.md)
- [1.5 · 第十批跨平台联合验收](validation/v1.5.0-batch10.md)
- [1.5 · ArkUI 与共享核心集成、三端版本验证](validation/v1.5.0-integration.md)
- [1.5 · Flutter 照片库与单张详情布局](plans/v1.5.0-flutter-layout.md)
- [1.5 · Flutter 界面重设计 P0 验证](validation/v1.5.0-f-coloros17.md)

0.5.0 合并 HDR 无损重封装、静态和实况导出、摄影风格三部分工作。原 0.4.9 的 P0 纳入本轮，保留原计划文件名用于追溯验收记录。

在 macOS 27 及以上的 Apple Silicon 上运行工作区测试前，先构建原生纹理助手。

```sh
swift build --package-path xdremux/apple-texture-adapter -c release
cargo test --workspace --locked
```

- [0.5.0 任务 A · 双层 HDR JPEG 导出](plans/v0.5.0-a-hdr-jpeg.md)
- [0.5.0 任务 B · Apple 实况照片转 Google Motion Photo](plans/v0.5.0-b-motion-photo.md)
- [0.5.0 任务 C + D · 摄影风格的 HDR 预览与编辑状态](plans/v0.5.0-cd-photographic-styles.md)
- [0.5.x 任务 E · Apple 纹理风格原生推理与写入](plans/v0.5.x-e-texture-styles.md)
- [0.5.0 P0 · HDR 无损重封装与元数据引用](plans/v0.4.9-hdr-remux.md)（验收中）
- [`docs/plans/apple-native.md`](plans/apple-native.md)：原生 Apple（SwiftUI）前端计划与 P0–P3 执行记录（进行中）
- [`docs/plans/harmony-native.md`](plans/harmony-native.md)：鸿蒙 ArkUI 原生版开发阶段与验证记录（0.5.5 已发布，工程在 `apps/harmony/`）
- [`docs/plans/apple-drop-x265.md`](plans/apple-drop-x265.md)：原生 Apple 版去掉 x265、改用 VideoToolbox 的开发计划（2026-11-12 计划稿，11-17 更新；本地默认使用 VideoToolbox，发布包仍含 x265）
- [`docs/plans/apple-intel-mac.md`](plans/apple-intel-mac.md)：原生 Apple macOS Intel（x86_64）experimental 支持计划与真机验收清单（交叉编译 spike 已通过，未真机验收）
- [内置局域网文件传输开发计划](plans/local-transfer-plan.md)：LocalSend 互操作、独立 Rust 服务、Flutter 收发及照片资源分组（2026-10-17，P0 Windows/Android 验证通过，P1 待开发）。
- [`docs/plans/v0.4-roadmap.md`](plans/v0.4-roadmap.md)：当前版本路线图（Phase 1 质量闭环 ✅ → Phase 2 ReverseKey1 评估关闭 → Phase 3 动态照片 ✅ → Phase 4 性能与分发）
- [`docs/plans/huawei-to-apple-plan.md`](plans/huawei-to-apple-plan.md)：Mate 70 原生 HDR 识别、XMAGE 风格、人像与 Live Photo 研究计划（普通 HDR 无需转换）
- [`docs/plans/sample-collection-202608.md`](plans/sample-collection-202608.md)：样本采集计划（A~E 组状态见 v0.4-roadmap 与设备兼容矩阵）

## 历史文档

- [`docs/standards/README.md`](standards/README.md)：ISO 21496-1 / 23008-12 中译目录说明（formats/ 页面的标准依据，仍在引用）
- [`docs/validation/README.md`](validation/README.md)：平台行为矩阵 + 设备兼容矩阵目录说明（**在维护**，排障时对照）
- `docs/archive/`：历史阶段计划、交接备忘、已完成清单与一次性验证报告。仅作考古参考，内容可能与现状不符

## 维护纪律

完整规则见 [style-guide.md](style-guide.md)（术语表、文档模板、证据三类标记）。要点：

1. 发版检查单含"相关 docs/ 页面是否更新"；发版/合并后更新 [operations/current-status.md](operations/current-status.md)
2. 代码注释引用文档页（如 `// see docs/formats/oppo-watermark.md §band-detection`）
3. `docs/` 默认跟踪，只有 `docs/plans/current-handoff.md` 这类会话级交接稿留在 .gitignore；新文档正常 `git add`，提交前用 `git status` 确认它出现在列表里（2026-11-24 之前 `docs/` 整体被忽略，靠 `git add -f` 入库，期间曾丢过文档）
4. 中文为主，box 名/字段名保留英文；术语按 style-guide §1.2 锁定写法
5. 技术断言必须标「已实测 / 推断 / 未验证」并给可复现证据；**CI 绿 ≠ 真机验收**
6. 引用上游（21Z121Z1/XDRemux）必须写 `branch @ commit` 与是否已并入 `upstream/main`，不能把未合并分支说成"上游已支持"

