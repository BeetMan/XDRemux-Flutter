# XDRemux

[English](README.en.md) | 简体中文

XDRemux 是一款跨平台照片格式转换与管理工具，可将 OPPO、一加、realme 拍摄的 ProXDR 照片转换为 ISO/TS 21496-1 标准 HDR HEIC，也支持将受支持的 Android / OpenHarmony 动态照片转换为 Apple Live Photo 配对，以及符合条件的人像、Apple 摄影风格与 OPPO ↔ Apple 往返编辑工作流。

应用由共享的 **Rust 图像处理核心**驱动，提供 Flutter 跨平台版（Windows、macOS、Linux、Android、iOS、HarmonyOS），并同仓维护共用同一核心的 **HarmonyOS ArkUI 原生版**与 **Apple SwiftUI 原生版（iOS / iPadOS / macOS）**。能否转换取决于照片的实际容器结构与内嵌资源，不能仅按设备型号判断。

[官网 xdremux.app](https://xdremux.app) · [下载最新版本](https://github.com/BeetMan/XDRemux-Flutter/releases/latest) · [问题反馈](https://github.com/BeetMan/XDRemux-Flutter/issues) · [技术文档](docs/README.md) · [鸿蒙原生版](apps/harmony/README.md) · [苹果原生版](apps/apple/README.md)

> [!IMPORTANT]
> 当前已发布版本：Flutter 跨平台版 **[v0.4.8（0.4.8+42）](https://github.com/BeetMan/XDRemux-Flutter/releases/tag/v0.4.8)**（[更新记录](tools/installer/RELEASE_NOTES_v0.4.8.md)）、鸿蒙 ArkUI 原生版 **[0.5.5](https://github.com/BeetMan/XDRemux-Flutter/releases/tag/harmony-v0.5.5)**、苹果 SwiftUI 原生版 **[0.1.2（预发布）](https://github.com/BeetMan/XDRemux-Flutter/releases/tag/apple-v0.1.2)**（[发布说明](tools/installer/RELEASE_NOTES_apple-v0.1.2.md)）。
> Apple 摄影风格、人像及 Live Photo 等编辑能力包含实验性实现，实际效果取决于原始照片结构、系统版本与目标设备。请务必保留原图，先用少量照片验证自己的工作流。

**1.5 开发版** 已接入 ColorOS 17 风格的 Flutter 照片库、逐张转换和鸿蒙原生三页导航。参见[开发进度与验收](docs/operations/current-status.md)。

## 支持的任务

| 任务 | 说明或产物 |
| --- | --- |
| 转换 ProXDR 静图 | 将受支持的 OPPO / 一加 / realme LHDR 与 UHDR 照片转换为符合 ISO/TS 21496-1 规范 `tmap` 的 HDR HEIC，可选「OPPO 兼容」或「Apple 标准」输出。 |
| 识别华为原生 HDR | 已验证的 Mate 70 系列原生 HDR 照片默认提示「无需转换」保留原文件，按需再附加摄影风格、人像或动态照片处理。 |
| 转换动态照片 | 识别受支持的 Android / OPPO / 华为 OpenHarmony 动态照片，输出仅静帧、静帧 + 视频拆分，或带配对标识与封面时刻的 Apple Live Photo 配对（HEIC + MOV / `.pvt`）。 |
| 添加 Apple 摄影风格 | 在 Apple 标准输出下写入摄影风格（Styles 2）或摄影风格 3（质感 + 颗粒），并支持为已转换的 ISO HDR HEIC 追加风格或将 Styles 2 升级到 Styles 3。 |
| 转换人像深度 | 从真实存在且可读取的 OPPO 后摄 / 前摄深度数据或已验证的华为 Mate 70 人像数据生成 Apple 人像结构，不在普通照片上伪造景深。 |
| OPPO ↔ Apple 往返编辑 | 生成 Apple 编辑副本，在 iPhone 上调整摄影风格或人像后配对原图回传，按需恢复原机水印、OPPO 元数据与私有尾部。 |
| 批量处理与整理 | 转换队列支持批量导入、事务式发布、检查点恢复、分类输出、照片详情检查，以及基于 LocalSend 核心的内置局域网互传。 |

跨平台核心在 macOS / iOS 上支持 Rust 核心内置的 VideoToolbox 硬件编码（异常时自动回退软件编码），Android 支持 MediaCodec 分块路径，Windows / Linux 使用静态链接的 x265。选择编辑功能前，建议先查阅[设备兼容矩阵](docs/validation/device-compat-matrix.md)与[平台行为矩阵](docs/validation/platform-behavior-matrix.md)。

## 下载与安装

请从官方 GitHub Releases 页面下载对应平台的安装包；完整侧载、签名与 macOS 授权步骤见[安装说明](docs/operations/installing.md)：

| 平台 / 版本 | 安装包 | 安装方式与边界 |
| --- | --- | --- |
| Windows x64 · Flutter | [0.4.8 Setup.exe](https://github.com/BeetMan/XDRemux-Flutter/releases/download/v0.4.8/XDRemux-Windows-0.4.8-Setup.exe) | 运行安装器，无需另装 ffmpeg；当前不提供 Windows ARM64 包。 |
| macOS · Apple Silicon · Flutter | [0.4.8 DMG](https://github.com/BeetMan/XDRemux-Flutter/releases/download/v0.4.8/XDRemux-macOS-0.4.8.dmg) | 将 `XDRemux Flutter.app` 拖入 Applications（可与原生版 `XDRemux.app` 并存）；当前不支持 Intel Mac 转换。 |
| Linux x64 · Flutter（预览） | [0.4.8 AppImage](https://github.com/BeetMan/XDRemux-Flutter/releases/download/v0.4.8/XDRemux-Linux-0.4.8-x64.AppImage) · [tar.gz](https://github.com/BeetMan/XDRemux-Flutter/releases/download/v0.4.8/XDRemux-Linux-0.4.8-x64.tar.gz) | AppImage 赋予执行权限运行；tar.gz 解压后运行 `./run.sh` 或 `./install.sh`。需 GTK3 与 glibc ≥ 2.35（Ubuntu 22.04+）。 |
| Android ARM64 · Flutter | [0.4.8 APK](https://github.com/BeetMan/XDRemux-Flutter/releases/download/v0.4.8/XDRemux-Android-0.4.8.apk) | Android API 24+，同签名可覆盖升级；不支持 32 位或 x86_64 设备。 |
| iOS · Flutter | [0.4.8 未签名 IPA](https://github.com/BeetMan/XDRemux-Flutter/releases/download/v0.4.8/XDRemux-iOS-0.4.8-unsigned.ipa) | iOS 15+，桌面显示名 `XDRemux Flutter`（保留 `io.github.beetman.xdremux`），需自行签名侧载；Duo 特性需对应新系统。 |
| HarmonyOS · Flutter | [0.4.8 未签名 HAP](https://github.com/BeetMan/XDRemux-Flutter/releases/download/v0.4.8/XDRemux-HarmonyOS-0.4.8-unsigned.hap) | Profile / AOT、`debug:true`，桌面显示名 `XDRemux Flutter`，需开发自签；注意下方导出限制。 |
| HarmonyOS · ArkUI 原生版 | [0.5.5 未签名 HAP](https://github.com/BeetMan/XDRemux-Flutter/releases/download/harmony-v0.5.5/XDRemux-HarmonyOS-Native-0.5.5-unsigned.hap) | Debug / `debug:true`，Rust 核心为 Release 优化，要求 HarmonyOS 7 / API 26+，需开发自签。 |
| macOS · Apple Silicon · SwiftUI 原生版（预发布） | [0.1.2 DMG](https://github.com/BeetMan/XDRemux-Flutter/releases/download/apple-v0.1.2/XDRemux-Apple-macOS-0.1.2.dmg) | macOS 14+，已用 Developer ID（`W94G5B6VGC`）签名并完成 Apple 公证装订，拖入「应用程序」即可打开。 |
| iOS / iPadOS · SwiftUI 原生版（预发布） | [0.1.2 未签名 IPA](https://github.com/BeetMan/XDRemux-Flutter/releases/download/apple-v0.1.2/XDRemux-Apple-iOS-0.1.2-unsigned.ipa) | iOS 17+，可通过 [TestFlight](https://testflight.apple.com/join/hPrW1UWn) 公测或自行签名侧载；分享面板入口依赖签名保留 App Group。 |

- **macOS 授权说明**：Apple SwiftUI 原生版 DMG（`XDRemux.app`）已完成签名与 Apple 公证；Flutter macOS 包（`XDRemux Flutter.app`）未公证。将 Flutter 版拖入「应用程序」并确认来源可信后，可双击 DMG 底部的「打开隐私与安全性」快捷入口点击「仍要打开」，或在终端执行：

```bash
sudo xattr -rd com.apple.quarantine "/Applications/XDRemux Flutter.app"
```

该命令仅移除该应用的下载隔离标记；照片与文件访问权限仍需按系统提示授权。

- **侧载与包名共存**：iOS 与 HarmonyOS 附件均为未签名包，不可直接按应用商店应用安装。HarmonyOS 两个 HAP 仅用于开发自签，证书与 Profile 需匹配包名与目标设备。Flutter 版与原生版包名互相独立（鸿蒙 `.arkui`、苹果 `.swiftui`），可同机共存但签名配置不可混用。
- **Linux 预览边界**：Linux x64 包已纳入统一发布与构建检查，但仍按预览状态提供，不代表所有发行版与桌面集成已完成完整验收。

## 输出模式与工作流

### 两种输出模式

两种输出模式面向不同的照片管理生态，**不是画质高低的选择**：

| 输出模式 | 适用场景 |
| --- | --- |
| **OPPO 兼容** | 继续在 OPPO / 一加 / realme 图库中管理照片，按设置保留相机元数据、私有尾部数据与继续编辑所需信息。 |
| **Apple 标准** | 面向 Apple「照片」与标准 ISO HDR 工作流，不追加 OPPO 私有尾部，可按照片条件写入摄影风格或人像编辑数据。 |

ProXDR 转换支持 LHDR / UHDR 容器，统一写出符合 ISO/TS 21496-1 的规范 `62/142` 字节 `tmap`。目标图库是否触发 HDR 显示或支持再次编辑，仍取决于接收端系统与应用版本。

### 从导入到导出

Flutter 版以转换队列为主入口，提供队列检查点恢复、分类输出、完成通知与中英文界面：

1. **添加照片**：通过系统选择器导入 HEIC、HEIF 或 JPEG；支持平台也可通过系统分享或桌面拖放添加。
2. **查看详情**：查看格式、尺寸、EXIF、HDR 类型、拍摄模式、OPPO 私有信息与识别到的动态照片详情。
3. **选择方式**：按目标生态选择输出模式，按需开启摄影风格、人像或动态照片处理。
4. **执行转换**：实时查看队列进度，失败项支持单独重试或修改配置后重新转换。
5. **导出或互传**：桌面端写入输出目录；Android / iOS 可保存至相册或分享原文件；也可直接通过内置局域网互传发送到其他设备。

### 界面预览

| Windows | macOS | Linux（预览） |
| --- | --- | --- |
| ![Windows 主界面](screenshots/windows.png) | ![macOS 主界面](screenshots/macos.png) | ![Linux 主界面](screenshots/linux.png) |

| Android | iOS |
| --- | --- |
| ![Android 主界面](screenshots/android.jpg) | ![iOS 主界面](screenshots/ios.jpg) |

<details>
<summary>iPhone Duo 适配截图（展开查看）</summary>

iPhone Duo（`iPhone19,4`，iOS 27.1）在屏幕侧边保留 84pt 宽的系统竖栏区（`UITraitCollection.verticalBarEdge == trailing`）。应用将工具操作放入竖栏，主内容仍按 382pt 排版，并随列表长度与折叠状态调整主操作位置；展开后队列切换为多列网格（竖屏 2 列、横屏 3 列），横屏竖栏换边时自动跟随避让。

| 合上 · 空队列 | 合上 · 队列 ≥ 4 |
| --- | --- |
| ![合上竖屏](screenshots/duo-folded.png) | ![合上竖屏，主操作浮动](screenshots/duo-folded-queue.png) |

| 展开 · 竖屏（669×951） | 展开 · 横屏（951×669） |
| --- | --- |
| ![展开竖屏](screenshots/duo-unfolded-portrait.png) | ![展开横屏](screenshots/duo-unfolded-landscape.png) |

</details>

## Apple 编辑功能

当前所有产品转换统一走共享 Rust 引擎，不再提供旧版 Swift 转换后端切换。

### 摄影风格（Photographic Styles）

选择「Apple 标准」输出后，可为受支持的照片写入摄影风格编辑结构，使其在受支持的 Apple「照片」版本与设备上继续调整：

- **摄影风格（Styles 2）**：写入完整的风格编辑结构，而不只是静态滤镜渲染。
- **摄影风格 3（质感 + 颗粒）**：在基础风格上附加质感、胶片颗粒与光晕编辑数据；开启时自动包含基础风格。
- **增量追加与普通照片支持**：已转换的 ISO HDR HEIC 可直接追加 Styles 2 / 3，已有 Styles 2 的照片可升级到 Styles 3，均保留原有 HDR 增益映射；普通 HEIC / HEIF / JPEG 也可通过重编码构建完整风格容器。

已知边界：

- OPPO ProXDR 走 HDR 转换路径，已验证的华为原生 HDR 走专用保留路径；其他普通照片的风格重建路径输出 SDR + 风格，不保证保留原有 HDR 增益映射。
- 普通照片的语义分区蒙版仍包含占位实现，柔肤效果尚未完整实现，不等同于 Apple 原生主体分割能力。
- 部分非 Standard 风格的调节参数尚未支持，结果不承诺与 Apple 原生拍摄逐像素等价。

### 人像深度转换

人像转换只使用原图中真实存在且可读取的深度信息，不会对普通照片合成景深。

- **OPPO 人像**：支持带 `rear.depth` 的后摄人像原图与带受支持 `front.depth` / 标定信息的前摄人像原图（HEIC / JPEG），包含 ColorOS 17.24 横屏布局、前摄镜像与大师水印边框还原。后摄优先提取 `src.image` 清晰底图结合深度标定生成 Apple 人像结构；在 Apple「照片」中**通常需手动开启人像效果**。缺少可用 `src.image` 时回退主图，缺少受支持深度数据时跳过人像转换。
- **华为人像**：支持已验证的 **Mate 70 人像 HEIC → Apple 人像**路径（视差、对焦区域、人像光效与主体蒙版），并支持叠加摄影风格数据。该能力基于现有 Mate 70 原始样片验证，不代表所有华为机型与模式均已适配。实现边界见[人像管线](docs/modules/portrait-pipeline.md)。

## 动态照片与 Live Photo

XDRemux 可识别受支持的 OPPO / Android Motion Photo（Android V1 / legacy MicroVideo、HEIF `mpvd`、OPPO LPEX）与已验证的华为 OpenHarmony 追加视频动态照片，读取视频规格、时长与音轨信息，并按需选择输出模式：

- **Android 动态照片**　将静帧和主视频保存为一个文件。选「沿用原格式」保留静帧码流。选「JPEG」时，带可用增益图的 HEIC 会转成双层 HDR JPEG，普通 HEIC 会转成 SDR JPEG。转换前可查看每张的格式和质量。[目标相册与示例](docs/validation/v1.5.0-b11-android-motion.md)
- **仅静帧**：仅提取并处理静态照片画面。
- **静帧 + 视频**：拆分静态图与视频文件（含 ColorOS 17.24 MP4 厂商尾字节裁剪），不附加 Apple 配对标识。
- **Live Photo 配对**：采用事务式发布与回滚，生成带配对标识与封面时刻的同名 HEIC + MOV 文件对（或 `.pvt` 目录包），供 Apple「照片」导入。

**Live Photo 配对由 HEIC + MOV 两份资源组成，不是单张 HEIC。** 各平台保存与传输行为如下：

| 平台 | 当前保存与传输方式 |
| --- | --- |
| iOS · Flutter / SwiftUI 原生 | 通过 PhotoKit 将静帧与配对视频写入同一个 Live Photo 相册资产（需相册添加权限）。 |
| Android · Flutter | 保存 HEIF + MOV 两个独立文件或成对分享原文件；不承诺 Android 图库按本机实况播放。 |
| Windows / macOS · Flutter & macOS 原生 | 输出目录保留配对文件，一起导入 macOS「照片」；文件存在不代表任意接收软件均识别配对。 |
| HarmonyOS · Flutter | 当前统一相册保存入口（含普通静图）与双文件分享尚未接入；成对导出建议使用鸿蒙原生版。 |
| HarmonyOS · ArkUI 原生 | 可从队列导出配对 HEIC + MOV 文档；与 iOS PhotoKit 写入机制不同。 |

向 iPhone 传输时请勿只发静帧，也勿经过会压缩、重编码或剥离元数据的通道。在 iPhone「文件」App 中直接多选保存不保证自动合成实况；已验证的可靠途径是通过 macOS「照片」导入配对后再 AirDrop 到 iPhone。

## 华为 HDR 与往返工作流

### 华为原生 HDR

已验证的 Mate 70 系列原生 HDR 照片已自带标准增益映射，默认提示「无需转换」以保留原图；仅在需要附加 Apple 摄影风格、转换人像或处理动态照片时启用对应功能。XMAGE `xtstyle` 目前仅用于只读诊断，尚未实现向 Apple 摄影风格的语义映射。详见[华为支持计划](docs/plans/huawei-to-apple-plan.md)。

### 一帧影像，动用两台手机（OPPO ↔ Apple 往返）

希望用 OPPO 拍摄、在 iPhone 上编辑，再把成品带回 OPPO 图库时，可使用独立的往返工作流：

1. 保留 OPPO 原始照片，生成 Apple 编辑副本。
2. 将副本传至 iPhone，在 Apple「照片」中调整摄影风格或人像效果。
3. 将编辑后的照片回传 XDRemux，与原始照片配对。
4. 按需恢复原机水印、OPPO 元数据与私有尾部，选择「OPPO 兼容」或「Apple 标准」导出。

![一帧影像，动用两台手机](https://github.com/user-attachments/assets/bc4cda3d-16b7-4776-a848-c6e1081429c6)

原图是恢复元数据的唯一依据，请勿在往返完成前删除原图。OPPO 图库对兼容文件再次编辑保存后，HDR 增益映射仍可能丢失。

## 多端平台与原生应用

所有前端共用同一个 `xdremux/rust/` 转换核心与 `crates/xdremux-transfer/` 局域网互传核心（基于 LocalSend），导入、预览、相册写入与后台调度按平台分别集成：

- **Flutter 跨平台版（`apps/flutter/`，v0.4.8）**：
  - **Windows**：支持原生拖放；系统缩略图走 WIC，另有 Rust 主图预览与编解码诊断（系统预览失败不等于 Rust 转换失败）。
  - **macOS**：Rust 核心 + VideoToolbox 硬件编码 + ImageIO 预览；当前发布包仅支持 Apple Silicon。
  - **Linux（预览）**：GTK 拖放、命令行导入、XDG Desktop Portal 文件选择与静态链接 x265；系统托盘与完成通知暂未接入。
  - **Android**：系统选择器、分享接收、保存相册与前台服务后台转换（仍受系统省电策略影响）。
  - **iOS**：相册 / 文件 / 分享扩展导入、VideoToolbox 硬件编码与 PhotoKit 保存 Live Photo；提供未签名 IPA 自行侧载。
  - **HarmonyOS（Flutter）**：通过独立鸿蒙 Flutter SDK 接入选择器与单文件分享；统一相册保存与双文件分享尚未接入。
- **鸿蒙 ArkUI 原生版（[`apps/harmony/`](apps/harmony/README.md)，0.5.5）**：面向 HarmonyOS 7 / API 26+，以「图库、队列、互传、设置」组织原生界面，支持长按对比 SDR 与配对文档导出。独立包名 `io.github.beetman.xdremux.arkui`，可与 Flutter 版共存。
- **苹果 SwiftUI 原生版（[`apps/apple/`](apps/apple/README.md)，0.1.2 预发布）**：单一多平台 SwiftUI 工程同时产出 iOS / iPadOS 17+ 与 macOS 14+ 应用（及 macOS CLI `xdremux`），支持全屏查看器、按压对比 SDR、转换后自动存入照片、Flutter 检查点互读（macOS）与局域网互传。独立 Bundle ID `io.github.beetman.xdremux.swiftui`，macOS DMG 已公证，iOS 提供 TestFlight 与未签名 IPA。

> [!NOTE]
> 各前端独立发版并维护各自版本号（`harmony-v0.5.5`、`apple-v0.1.2` 不代表跨平台主线版本号）。共享核心不等于一端的真机验收自动覆盖其他端。

## 使用前须知与边界

- **保留原图**：请尽量导入未经社交软件压缩或图库转存的原始文件，压缩重编码会丢失私有尾部、深度与动态视频。
- **格式与结构边界**：文件选择器接受 HEIC / HEIF / JPEG，不代表所有该扩展名的文件都支持全部转换能力。
- **HEVC 解码限制**：纯 Rust 解码路径暂不支持 4:2:2 / 4:4:4，部分 iPhone HEIC 截图可能转换失败，进展见[解码平台覆盖计划](docs/plans/sdr-decode-platform-coverage.md)。
- **按样片增量验证**：已有样片通过验证不构成对整个品牌、全系机型或未来系统版本的全面背书。

提交 Issue 时，请尽量附上运行平台、设备型号、系统与应用版本、转换选项、错误信息，以及可复现问题的原始样片（分享前注意检查位置等隐私信息）。

## 代码与文档

常规 Flutter 构建固定 **Flutter 3.50.3 / Dart 3.14.3**（见 `apps/flutter/.fvmrc`）；鸿蒙 Flutter 使用独立适配 SDK。Linux 本地开发与打包依赖 clang、cmake、ninja、pkg-config、GTK3、libayatana-appindicator、libnotify 及静态链接 x265 4.2（glibc 2.35 基线，打包工具见 [tools/linux/README.md](tools/linux/README.md)）。

### 文档索引

| 文档 | 用途 |
| --- | --- |
| [技术文档索引](docs/README.md) | 架构、数据流、FFI 契约、格式逆向与 Rust 模块说明。 |
| [当前开发状态](docs/operations/current-status.md) | 主线发布核对、近期合并改动、分支地图与维护重点。 |
| [安装与侧载说明](docs/operations/installing.md) | 各平台安装包授权、开发自签与侧载步骤。 |
| [构建指南](docs/operations/building.md) | Rust、x265、Flutter、Linux 本地开发与鸿蒙构建流程。 |
| [发版指南](docs/operations/releasing.md) | 打包流程、签名边界与发布前检查清单。 |
| [一致性测试](docs/testing/conformance-suite.md) | 结构校验、golden corpus 与样片回归测试。 |
| [设备兼容矩阵](docs/validation/device-compat-matrix.md) | 已验证机型样片、平台证据与已知问题。 |
| [鸿蒙原生工程说明](apps/harmony/README.md) | ArkUI 原生版构建、签名、安装与更新记录。 |
| [苹果原生工程说明](apps/apple/README.md) | SwiftUI 工程、XCFramework 构建、CLI 与发布打包。 |

### 仓库结构

| 路径 | 用途 |
| --- | --- |
| `xdremux/rust/` | 共享 Rust 图像处理核心、容器解析、风格 / 人像 / 动态照片与 C FFI |
| `crates/` | 共享 Rust 支持 crate（含基于 LocalSend 的局域网互传核心） |
| `apps/flutter/` | Flutter 跨平台应用与六端平台集成 |
| `apps/apple/` | Apple SwiftUI 原生应用（iOS / iPadOS / macOS）、`XDRemuxKit` 与 macOS CLI |
| `apps/harmony/` | HarmonyOS ArkUI 原生应用 |
| `tests/conformance/` | 一致性与容器结构回归测试 |
| `docs/` | 技术文档、格式研究、路线图与验证记录 |
| `tools/` | 多平台构建、签名、安装器与发布脚本 |

## 致谢与许可证

本项目基于上游 [21Z121Z1/XDRemux](https://github.com/21Z121Z1/XDRemux) 的格式研究与原版实现开展跨平台移植与多端产品化，感谢上游作者以及所有提供真机样片、验证和反馈的贡献者。

本项目源代码按 **[GPL-3.0-only](LICENSE)** 授权。历史版本说明、源自上游的代码归属、第三方组件许可（包括 GPL-2.0-or-later 的 x265 与 Apache-2.0 的 LocalSend core）以及分发要求见 [LICENSING.md](LICENSING.md)。涉及 Apple 私有框架的研究路径仅用于 macOS / iOS 侧载与验证，不用于 App Store 分发。

## Star History

<a href="https://www.star-history.com/?repos=beetman%2Fxdremux-flutter&type=date&legend=top-left">
 <picture>
   <source media="(prefers-color-scheme: dark)" srcset="https://api.star-history.com/chart?repos=beetman/xdremux-flutter&type=date&theme=dark&legend=top-left" />
   <source media="(prefers-color-scheme: light)" srcset="https://api.star-history.com/chart?repos=beetman/xdremux-flutter&type=date&legend=top-left" />
   <img alt="Star History Chart" src="https://api.star-history.com/chart?repos=beetman/xdremux-flutter&type=date&legend=top-left" />
 </picture>
</a>
