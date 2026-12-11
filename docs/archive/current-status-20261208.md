# 当前开发状态（2026-12-08）

> 历史文档，勿当现状。归档日期：2026-12-11；原始写作日期与适用范围见正文。
> 读者：接手项目的开发者 / agent。用途：给出可提交、可审计的现状快照，替代只存在于本机的交接记录。
> 更新时机：发版后、主线合并后、方向决策后。历史版本进 `docs/archive/`（上一版：[`archive/current-status-20261128.md`](../archive/current-status-20261128.md)）。
> 基准：`origin/main` = `b07d092`（PR #152 的合并提交，2026-12-07 14:36 +0800）。断言遵循 `docs/style-guide.md` §3：已实测 / 推断 / 未验证。

## 1. 版本与发布

| 项 | 状态 | 依据 |
|---|---|---|
| Flutter 跨平台版 | **v0.4.8（0.4.8+42）已发布**，GitHub Latest；标签提交 `01f0951` | `apps/flutter/pubspec.yaml`、`tools/installer/RELEASE_NOTES_v0.4.8.md`、标签 `v0.4.8` |
| 原生 Apple（SwiftUI） | **apple-v0.1.2 预发布**；版本 `0.1.2` / build `9`，标签提交同为 `01f0951` | `apps/apple/project.yml`、`tools/installer/RELEASE_NOTES_apple-v0.1.2.md`、标签 `apple-v0.1.2` |
| 鸿蒙原生（ArkUI） | **harmony-v0.5.5 已发布**；版本 `0.5.5` / code `50500`，标签提交 `acf1307` | `apps/harmony/AppScope/app.json5`、`apps/harmony/README.md`、标签 `harmony-v0.5.5` |
| 官网 | `https://xdremux.app/` 在线，页面版本仍为 v0.4.8 / apple-v0.1.2 / harmony-v0.5.5 | 2026-12-08 `curl -L` 返回 HTTP 200 |

发布核对（已实测，2026-12-08，macOS，`gh release view`）：

- `v0.4.8`：8 个资产（Windows Setup、macOS DMG、Android APK、iOS 未签名 IPA、HarmonyOS 未签名 HAP、Linux AppImage / tar.gz / sha256）。
- `apple-v0.1.2`：macOS DMG、iOS 未签名 IPA、`BUILD_RECORD.txt`、`SHA256SUMS.txt`；macOS DMG 已 Developer ID 签名并公证。
- `harmony-v0.5.5`：未签名 HAP 与 `SHA256SUMS.txt`。

CI 核对（已实测，2026-12-08，`gh run list --commit b07d092`）：HEAD 上触发的 5 个 workflow 全部成功：`CI`、`Conformance`、`Apple native`、`Apple VideoToolbox core`、`OHOS smoke (Rust core)`。其余 workflow 受路径过滤或发版触发限制，不能据此推断已在 HEAD 运行；CI 绿不等于真机验收。

## 2. 主线能力与发布后改动

`v0.4.8` 之后到 `b07d092` 共 30 个提交、11 个 first-parent 节点（已实测，`git log --first-parent 01f0951..b07d092`）。主要变化：

| 方向 | 主线状态 | 依据 |
|---|---|---|
| ISO 21496-1 元数据 | #146 让校验拒绝零 gamma、相等 headroom，并把裸元数据对齐到 61 / 141 字节；产品写出的 HEIF `tmap` item 仍为 62 / 142 字节（含 1 字节 HEIF 版本字段）。#152 把 UHDR 20 个浮点数全零这种「未设置」输入写成合法 gamma / headroom，而不是失败或写零 | `xdremux/rust/src/iso21496.rs`、PR #146、PR #152 |
| 静帧输出发布 | #147 把普通静帧也纳入事务式发布：先写同目录 partial，回读通过后再替换旧文件；失败时恢复旧输出。上一版「普通静帧先删旧输出」的问题已关闭 | PR #147、`docs/architecture/ffi-contract.md` |
| 照片详情 | #129 增加 OPPO 私有尾部数据检查与展示；#148 把私有信息展示带到 Apple / Harmony；#150 增加小米 MakerNote 折叠面板，并处理 EXIF 尺寸为 0 时改用 HEIC 主图尺寸 | PR #129、#148、#150 |
| OPPO 研究 | #149 入库 OPPO 相机拍照流程逆向与证据：应用 → OCS/camera2 → camx/CHI → APS、私有键、HDR 路径、尾部打包与样张对齐 | `docs/research/oppo-camera-pipeline-20261130.md`、`docs/research/oppo-camera-pipeline-evidence-20261130.md` |
| Linux CI | #151 的 Linux 构建改从 Google storage 获取 Flutter，避免镜像源导致的 CI 失败 | `.github/workflows/linux.yml` |

截至本快照，GitHub 上没有 open PR 或 open issue（已实测，2026-12-08，`gh pr list` / `gh issue list`）。

## 3. 分支地图

> 基准 `origin/main` = `b07d092`。远端共 5 个分支（含 `main`，已实测，`git ls-remote --heads origin`）。「ahead / behind」相对该基准。

| 分支 | ahead / behind | 最后提交 | 状态 |
|---|---:|---|---|
| `main` | - | 2026-12-07 | 当前主线，HEAD CI 触发的 5 个 workflow 全绿 |
| `research/iphone-next` | +35 / -574 | 2026-10-29 | 柔肤 / person data / semantic instance mask 研究线。容器损坏已修复，输出可被 ImageIO 解码；下一步是 iPhone Photos 实机验证，未进入主线 |
| `research/oppo-gallery-17.24` | +2 / -230 | 2026-11-18 | Find X8 Ultra 与 ColorOS 17.24 的文档验证记录；待决定并入主线文档还是归档 |
| `feat/m9-moment` | +1 / -602 | 2026-10-25 | Xiaomi 17 Ultra Leica Moment M9、QNN / Chromatix 逆向工具链的大型 spike；维持暂缓接入 |
| `feat/oppo-filter-ecosystem` | +1 / -602 | 2026-10-25 | `.MS-LUT`、ColorOS `filter.info`、Master / SoftLight / M3 参考管线的大型 spike；维持暂缓接入 |

本地 linked worktree 不代表远端状态；特别是已合并并删除远端分支的 `feat/harmony-native`、`feat/apple-videotoolbox-default` 不应再作为分支基线引用。

## 4. 已知问题与维护重点

1. **Apple 分发与真机验收仍未闭环（未验证）**。SwiftUI GitHub 预发布包和当前 TestFlight 构建都包含 VideoToolbox 与 x265；TestFlight 0.1.2 build 9 已上传，但仓库没有 App Store Connect 处理完成、安装后运行、两种编码器真机表现、Share Extension 与相册写入验收的记录。`XDRemuxTransferCore.framework` 仍缺 dSYM；带 x265 的构建与 App Store / TestFlight 分发条款是否相容未决。见 `docs/plans/apple-drop-x265.md` 与 `docs/plans/apple-native.md`。
2. **FFI 边界与 LHDR scale = 1 已在 `p1/hardening` 修复（待合并）**。所有导出统一空指针检查前置 + panic 守卫，release 改为 `panic = "unwind"`，clippy `not_unsafe_ptr_arg_deref` 清零；`build_iso_metadata(1.0)` 按 UHDR 路径先例写 base+1 占位 headroom（增益映射本身保持零 boost），含回归测试。
3. **Styles / HDR 缩略图真机 A/B 仍未完整（未验证）**。macOS「照片」已有编辑、保存、重开样本记录；iPhone 上逐帧风格实况编辑、HDR 缩略图与 VideoToolbox 4:2:0 增益映射画质影响仍需按 `docs/testing/styles-hdr-device-checklist.md` 验收。
4. **Motion Photo 边界样本未闭环（未验证）**。只写三星 SEF、没有 Google XMP 的动态照片仍不识别；拆分 MP4 带厂商尾字节在 Apple Photos / AVFoundation 中的行为未验证。OPPO 17.24 拆分 MP4 裁尾已发布，不覆盖三星样本。
5. **鸿蒙硬件 HEVC 编码仍是研究方向（未验证）**。已有 x265 NEON 与系统 API 调研；AVCodec / ImagePacker 是否能在真机上替代主要编码耗时，需要真机探针数据，不能根据桌面 x265 结果外推。
6. **大型研究 spike 尚未拆分**。`feat/m9-moment` 与 `feat/oppo-filter-ecosystem` 都落后主线 602 个提交，不能直接 rebase 进产品；先拆出文档、工具与可测试的小步改动。
7. **文档治理仍需持续执行**。`docs/` 现在默认跟踪；新增研究、截图与状态快照必须出现在 `git status` 并同步索引。过期快照进 `docs/archive/`，不要把 archive 当现状引用。

## 5. 下一步优先级

1. **闭环 Apple 0.1.2**：确认 TestFlight build 9 在 App Store Connect 的处理结果；至少在一台 iPhone 上验收安装、相册导入 / 保存、Share Extension、HDR 预览、VideoToolbox 与 x265 两条路径；补 `XDRemuxTransferCore.framework` dSYM；决定 TestFlight / App Store 是否继续带 x265。
2. **合并 `p1/hardening` 并观察 CI**：该分支含 FFI 加固、panic 策略、rustfmt 全量格式化与 LHDR 修复；合并后注意 fmt 门禁对其他在途分支的 rebase 影响。
3. **跑 Styles / HDR 真机清单**：覆盖 `docs/testing/styles-hdr-device-checklist.md` 的 S1 / S2 / S3 / S7，记录设备、系统、样本哈希与结论。
4. **给 `research/iphone-next` 做第一次合法容器实机验证**：把 `skin_test` 输出导入 iPhone Photos，确认 Texture Style / 柔肤入口是否出现，再决定遮罩方向、`irot` 与整人分割模型。
5. **整理研究分支**：`research/oppo-gallery-17.24` 的 2 个文档提交决定入库或归档；`feat/m9-moment` / `feat/oppo-filter-ecosystem` 只拆小而可验证的部分，不整体接入。
6. **补 Motion Photo 边界样本**：寻找只写三星 SEF 的真机样本，并在 Apple Photos / AVFoundation 验证带厂商尾字节的拆分 MP4。
7. **鸿蒙硬件编码探针真机化**：在 HarmonyOS 7 设备上比较 x265、AVCodec、ImagePacker 的耗时、码流尺寸、PSNR、profile 与 IDR 行为，再决定是否实现系统编码后端。

暂缓 / 观察（不排期）：

- Apple 实况 → 安卓动态照片：继续观察上游与相册实机矩阵，不进入当前产品优先级。
- `feat/m9-moment`、`feat/oppo-filter-ecosystem`：保持研究 spike，不作为 v0.4.x 补丁目标。
- Windows ARM64、Intel Mac 转换：当前发布明确不提供。

## 6. 常用验证命令

```bash
# Rust 单元/集成测试（需可用的 C 工具链与 x265）
cargo test -p xdremux-core --lib
# 全仓（CI 同款）
cargo test --workspace
# 内核走 VideoToolbox 后端（仅 Apple 平台；CI 见 apple-vt-core.yml）
XDREMUX_HEVC_BACKEND=videotoolbox cargo test -p xdremux-core
# 传输 crate（Rust 固定 1.97.1；CI 见 transfer-ci.yml）
cargo +1.97.1 test --manifest-path crates/xdremux-transfer/Cargo.toml --locked
cargo +1.97.1 test --manifest-path crates/xdremux-transfer-ffi/Cargo.toml --locked
# Flutter（镜像源 + 锁文件）
export PUB_HOSTED_URL=https://pub.flutter-io.cn
cd apps/flutter && flutter pub get --enforce-lockfile && flutter analyze --no-fatal-infos && flutter test
# 鸿蒙原生宿主回归（CI 见 harmony-native-ci.yml；需 Node 24、Python 3、g++）
for t in apps/harmony/tests/*.mjs; do node --experimental-strip-types "$t" || break; done
python3 -m unittest apps.harmony.tests.hap_verifier_test
# 原生 Apple：在 Mac 上跑与 apple-ci.yml 相同的整套检查（需 Xcode、cbindgen、xcodegen）
tools/apple/verify_local.sh
# FFI 头文件是否与导出一致
tools/apple/check_header.sh
# 对拍
cargo run -p xdremux-conformance -- --help
# 发版预检：只构建，publish 任务受 tag 保护（见 docs/operations/releasing.md）
gh workflow run release.yml -R BeetMan/XDRemux-Flutter --ref main -f platforms=all
```

## 7. 相关文档

- 写作与证据规范：`docs/style-guide.md`
- 仓库布局与数据流：`docs/architecture/overview.md`、`docs/architecture/data-flow.md`；FFI 契约与输出发布规则：`docs/architecture/ffi-contract.md`
- 平台行为矩阵：`docs/validation/platform-behavior-matrix.md`
- 发版流程：`docs/operations/releasing.md`；CI：`docs/operations/ci.md`
- 原生 Apple 前端：`apps/apple/README.md`、`docs/plans/apple-native.md`、`docs/plans/apple-drop-x265.md`
- 鸿蒙原生前端：`apps/harmony/README.md`、`apps/harmony/BUILDING.md`、`docs/plans/harmony-native.md`
- Styles 管线：`docs/modules/styles-pipeline.md`；HEVC 编码：`docs/modules/hevc-x265.md`
- OPPO 尾部与水印：`docs/formats/oppo-watermark.md`、`docs/research/oppo-gallery-17.24.12-20261114.md`
- 上游动向与规划：`docs/research/upstream-20261115.md`
- 历史快照：`docs/archive/current-status-20261128.md`、`docs/archive/current-status-20261124.md`

## 8. 不适用条件

- 本文是时间点快照：分支领先数、CI 状态、版本号会变化，超过约两周即应重写而不是续改。
- 本文不替代真机验收记录：平台行为以 `docs/validation/` 与 release 记录为准。
- 本文不包含本机绝对路径、账号、令牌或私有样本路径。
