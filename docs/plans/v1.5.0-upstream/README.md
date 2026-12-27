# XDRemux 1.5 · 上游功能同步

2026-12-27 · [全平台发布计划](../v1.5.0-release.md) · [联合验收](../../validation/v1.5.0-batch10.md)

对照上游 [release/v1.5-prep 的 634f1066](https://github.com/21Z121Z1/XDRemux/tree/634f10667511645e434fc0eb3c9e1e3f370fa239) 与 [1.5 发布草稿](https://github.com/21Z121Z1/XDRemux/blob/634f10667511645e434fc0eb3c9e1e3f370fa239/docs/releases/v1.5.md)。该分支比上游 [main 的 7ede8c74 多 33 个提交](https://github.com/21Z121Z1/XDRemux/compare/7ede8c74...634f1066)。表中按本项目可用入口和实际成品列出进度。各任务书保留样本要求、实现范围与验收方法。

| 任务书 | 已实现或实测 | 下一项验收 |
| --- | --- | --- |
| [U1 · 实况包](U1-pvt.md) | [恢复、复用及交付前校验](../../validation/v1.5.0-u1-pvt.md) | 用原签名升级后重新选择同名实况，验证系统分享与导入 |
| [U2 · OPPO 实拍人像](U2-oppo-portrait.md) | [原始资源与焦点](../../validation/v1.5.0-u2-focus.md)、[水印与回写](../../validation/v1.5.0-batch3-a-writeback-watermark.md) | 横向与多人构图，iPhone 改焦、调光圈、保存重开 |
| [U3 · 纹理与人像](U3-portable.md) | [首次写入人物和皮肤占比、Mac 统计快照](../../validation/v1.5.0-batch9.md)、[桌面 Portable 标准档](../../validation/v1.5.0-b10-portable.md) | macOS 单张设置、完整高质量档和资源占用。估算人像单独实验 |
| [U4 · 逐帧摄影风格](U4-live-styles.md) | [非破坏性补轨与封面时间对齐](../../validation/v1.5.0-live-style-tracks.md)、[逐帧蒙版](../../validation/v1.5.0-portable-live-mattes.md) | iPhone 播放、改风格、换封面、保存重开与还原 |
| [U5 · DNG](U5-dng.md) | [Find X9 Ultra 只读识别](../../validation/v1.5.0-u5-dng.md) | 未编辑的横、竖 DNG，分别验证解码、配准和转换 |
| [U6 · 电影效果与视场角](U6-cinematic.md) | 独立的中心对焦实验，系统仍要求预处理 | 准备本机资源，在 1080p 素材上验证预处理和系统编辑。视场角另验模型和视频裁切 |
| [U7 · 工具与回归](U7-tooling.md) | [照片整理](../../validation/v1.5.0-u7a-categorize.md)、[解码回归](../../validation/v1.5.0-u7b-decode.md)、[CI 摘要](../../validation/v1.5.0-u7c-ci.md)、[静图](../../validation/v1.5.0-b10-hdr-look.md)与[实况 HDR Look](../../validation/v1.5.0-b11-live-hdr-look.md) | 通用转换的目录递归、并发数、续跑与逐项回执 |

## 第十一批

1. **实况 HDR Look** 已通过 [Mac 命令行和实拍回读](../../validation/v1.5.0-b11-live-hdr-look.md)。[macOS「照片」三版对照](../../validation/v1.5.0-b11-live-hdr-look.md#hlg-三版对照)中，纯 HLG 和两版 Dolby Vision 8.4 经相同编辑后视频像素一致，高光均下降。只调色保留原封面亮度，换封面后静图也变暗。iPhone 联合实测覆盖导入、播放、编辑和保存重开。
2. **Android 动态照片** 以[通用、OPPO、小米的 40 份成品](../../validation/v1.5.0-b10-motion-ui.md)为回归基线，补 vivo 与三星输出、华为与荣耀的回退说明。单列厂商相册播放和跨应用分享。
3. **SwiftUI** 优先在逐张设置中接入现有三个 Android 目标及 macOS 的 Portable 标准档。核对重启后单张覆盖设置、成品位置和重新转换授权。

## 交付范围

Rust 核心统一判断输入、目标和实际成品。三端分别验证单张设置、恢复、导出与分享。实拍资料和本地模型留在仓库外。真机记录列出设备、系统、导入方式、播放及编辑结果。

U1 属于正式版必交项。U2–U7 在冻结前按实测结果确认公开范围。主动渲染与公开的 Portable 实况转换按上游草稿暂缓，现有补轨和观测实验分别验收。
