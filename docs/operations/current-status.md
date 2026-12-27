# XDRemux 1.5 开发状态

2026-12-28 · [发版计划](../plans/v1.5.0-release.md) · [上游同步](../plans/v1.5.0-upstream/README.md) · [联合验证](../validation/v1.5.0-integration.md)

**1.5.0 正在开发。** 第九、十批和鸿蒙原生改版使用同一套转换核心。安装公开版请使用表中对应的发行页。不同客户端独立保存设置、队列和成品记录。

| 客户端 | 当前公开版 | 开发版构建号 | 1.5.0 更新说明 |
| --- | --- | ---: | --- |
| Flutter，含鸿蒙 Flutter 版 | [0.4.8](https://github.com/BeetMan/XDRemux-Flutter/releases/tag/v0.4.8) · 42 | 43 | [逐张转换、ColorOS 17 布局与 HDR 预览](../../tools/installer/RELEASE_NOTES_v1.5.0.md) |
| SwiftUI 主应用和分享扩展 | [0.1.2 预发布](https://github.com/BeetMan/XDRemux-Flutter/releases/tag/apple-v0.1.2) · 9 | 16 | [逐张设置、实况与 Mac 命令行](../../tools/installer/RELEASE_NOTES_apple-v1.5.0.md) |
| HarmonyOS ArkUI | [0.5.5](https://github.com/BeetMan/XDRemux-Flutter/releases/tag/harmony-v0.5.5) · 50500 | 1050000 | [三页导航、筛选转换与系统动态照片](../../apps/harmony/RELEASE_NOTES_v1.5.0.md) |

## 已集成

- **共享核心**　[第九批](../validation/v1.5.0-batch9.md)修复首次写入摄影风格时的人物和皮肤占比、原生纹理统计并发读取。实拍人像、实况补轨和损坏的 PVT 成品校验沿用已有回归样本。
- **Flutter**　[第十批](../validation/v1.5.0-batch10.md)接入 Android 通用、OPPO、小米相册目标和桌面 Portable 标准档。手机可从相册添加、逐张转换、预览原片与成品。宽屏共用设置和队列，支持侧栏、照片列表与详情分栏。[ColorOS 17 真机记录](../validation/v1.5.0-f-coloros17.md)标注了对应测试包和验证平台。
- **Apple**　SwiftUI 支持[逐张选择七个 Android 相册目标](../validation/v1.5.0-b11-swiftui.md)，Mac 还可选择本地 Portable 模型与档位。Mac 命令行的 HDR Look 支持[静图](../validation/v1.5.0-b10-hdr-look.md)和[实况照片](../validation/v1.5.0-b11-live-hdr-look.md)。可输出 HEIC 与 HLG MOV 或 PVT 实况包。实况渲染与静图逆色调映射需 Apple Silicon、macOS 27 或更高版本和适配器。
- **鸿蒙原生**　转换、应用图库和互传可左右切换。单张详情、筛选批量转换、重新导出及图库保存共用最新成品状态。[原生版使用说明](../../apps/harmony/README.md)

## 下一批与发版条件

[第十一批](../plans/v1.5.0-release.md#5-后续开发与冻结)的实况 HDR Look 和 [Android 动态照片相册目标](../validation/v1.5.0-b11-android-motion.md)已合入主线。Flutter 与 Mac 命令行已核对 96 份实拍导出及 Android 16 模拟器的保存与分享。SwiftUI 已在 iOS 模拟器和 Mac 验证混合队列、逐张设置与重启恢复，下一步核对真机分享后的相册识别与播放。DNG 目前只读识别，估算人像与电影效果仍在实验阶段。

[旧队列恢复](../validation/v1.5.0-upgrade.md)已分别覆盖三个客户端。正式发布前仍需同身份、同签名覆盖安装，验证原成品、系统相册、分享、iPhone 保存重开、Windows 原生安装与高刷新率设备表现。各渠道在[发版预检](releasing.md)前核对实际已用构建号。

[2026-12-11 状态快照](../archive/current-status-20261211.md)
