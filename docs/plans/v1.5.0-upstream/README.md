# XDRemux 1.5 · 上游功能同步

2026-12-28 · [全平台发布计划](../v1.5.0-release.md) · [联合验收](../../validation/v1.5.0-batch10.md)

对照上游 [release/v1.5-prep 的 634f1066](https://github.com/21Z121Z1/XDRemux/tree/634f10667511645e434fc0eb3c9e1e3f370fa239) 与 [1.5 发布草稿](https://github.com/21Z121Z1/XDRemux/blob/634f10667511645e434fc0eb3c9e1e3f370fa239/docs/releases/v1.5.md)。该分支比上游 [main 的 7ede8c74 多 33 个提交](https://github.com/21Z121Z1/XDRemux/compare/7ede8c74...634f1066)。表中按本项目可用入口和实际成品列出进度。各任务书保留样本要求、实现范围与验收方法。

| 任务书 | 已实现或实测 | 下一项验收 |
| --- | --- | --- |
| [U1 · 实况包](U1-pvt.md) | [恢复、复用及交付前校验](../../validation/v1.5.0-u1-pvt.md) | 用原签名升级后重新选择同名实况，验证系统分享与导入 |
| [U2 · OPPO 实拍人像](U2-oppo-portrait.md) | [原始资源与焦点](../../validation/v1.5.0-u2-focus.md)、[水印与回写](../../validation/v1.5.0-batch3-a-writeback-watermark.md) | 横向与多人构图，iPhone 改焦、调光圈、保存重开 |
| [U3 · 纹理与人像](U3-portable.md) | [首次写入人物和皮肤占比、Mac 统计快照](../../validation/v1.5.0-batch9.md)、[桌面 Portable 标准档](../../validation/v1.5.0-b10-portable.md)、[Mac 单张模型设置](../../validation/v1.5.0-b11-swiftui.md) | 完整高质量档和资源占用。估算人像单独实验 |
| [U4 · 逐帧摄影风格](U4-live-styles.md) | [非破坏性补轨与封面时间对齐](../../validation/v1.5.0-live-style-tracks.md)、[逐帧蒙版](../../validation/v1.5.0-portable-live-mattes.md) | iPhone 播放、改风格、换封面、保存重开与还原 |
| [U5 · DNG](U5-dng.md) | [Find X9 Ultra 只读识别](../../validation/v1.5.0-u5-dng.md) | 未编辑的横、竖 DNG，分别验证解码、配准和转换 |
| [U6 · 电影效果与视场角](U6-cinematic.md) | 独立的中心对焦实验，系统仍要求预处理 | 准备本机资源，在 1080p 素材上验证预处理和系统编辑。视场角另验模型和视频裁切 |
| [U7 · 工具与回归](U7-tooling.md) | [照片整理](../../validation/v1.5.0-u7a-categorize.md)、[解码回归](../../validation/v1.5.0-u7b-decode.md)、[CI 摘要](../../validation/v1.5.0-u7c-ci.md)、[静图](../../validation/v1.5.0-b10-hdr-look.md)与[实况 HDR Look](../../validation/v1.5.0-b11-live-hdr-look.md) | 通用转换的目录递归、并发数、续跑与逐项回执 |

## 第十一批

1. **实况 HDR Look** 已通过 [Mac 命令行和实拍回读](../../validation/v1.5.0-b11-live-hdr-look.md)。导出保留摄影风格和 MOV 伴随轨。命令行提示用户保留未编辑的成品，[Mac「照片」换封面或调色保存](../../validation/v1.5.0-b11-live-hdr-look.md#摄影风格与实况编辑)后可能变暗。iPhone 联合实测覆盖导入、播放、编辑和保存重开。
2. **Android 动态照片** [Flutter 与 Mac 命令行](../../validation/v1.5.0-b11-android-motion.md)支持 vivo 原片和组合照片、三星通用布局及华为原生 HEIC 保留。华为、荣耀使用通用格式前需用户确认。第十批 40 份成品与基线逐字节一致。Android 16 模拟器已核对跨应用分享，下一项是华为原生实拍和厂商相册播放。
3. **SwiftUI** [逐张选择相册和 Mac 模型](../../validation/v1.5.0-b11-swiftui.md)覆盖第十一批 B 的七个目标。iOS 模拟器已回读「照片」保存件和分享至「文件」的副本。Mac 已核对 Portable 标准档的首次写入、升级、重做及混合队列恢复。

## 交付范围

Rust 核心统一判断输入、目标和实际成品。三端分别验证单张设置、恢复、导出与分享。实拍资料和本地模型留在仓库外。真机记录列出设备、系统、导入方式、播放及编辑结果。

U1 属于正式版必交项。U2–U7 在冻结前按实测结果确认公开范围。主动渲染与公开的 Portable 实况转换按上游草稿暂缓，现有补轨和观测实验分别验收。
