# XDRemux Flutter 1.5.0

在同一批照片里，你可以让一张沿用 OPPO 兼容 HEIC，给另一张加上摄影风格 3，再把一组 iPhone 实况单独转成 Google 动态照片 JPEG。先点「转换这张」，之后批量处理其余待处理照片，已完成的那张会保留。

## 照片库和预览

- 手机底部的「＋」可继续添加照片。Android 支持从相册选择或从文件导入。点开照片查看单张设置和上次成品，进入全屏后可连续翻页。
- 在 Android 上从其他应用分享照片到 XDRemux 时，空文件或缺少读取权限的文件会提示重新选择，同批其他照片仍可导入。
- ColorOS 17 风格的开关、下拉菜单、悬浮操作栏和确认框用于实际转换流程。宽屏可同时查看侧栏、照片列表与详情。
- 在支持的设备上预览 HDR 原片和转换结果。按住可对比 SDR 底图，松手后恢复 HDR，缩放位置保持不变。

## 按照片设置

- 点队列卡片展开详情，查看源文件、HDR 信息、输出目标和预计生成的文件。关闭详情后返回原卡片。
- 单独调整输出格式、JPEG 质量、摄影风格、人像和实况处理方式。恢复默认后，这张照片继续跟随全局设置。
- 队列记住每张照片的设置和上次成品。修改设置准备重做时，可以区分旧成品与下一次输出。正在执行的一轮沿用确认时的参数。

## HDR 与实况照片

- **OPPO 兼容 HEIC** 支持从符合条件的 ISO HDR HEIC 转出，保留主图压缩数据，调整增益映射及图库识别所需的标记。
- **Apple 标准 HEIC** 支持在符合条件的照片上添加摄影风格或人像数据。为已有风格的实况升级到摄影风格 3 时，同步处理配对 MOV 的风格轨。
- **ISO HDR JPEG** 从带有效 HDR 增益映射的 HEIC 导出双层 JPEG。主图质量可调，默认 95。普通 SDR 照片和仅有恒等增益映射的照片会在转换前提示原因。
- 导入 Apple 实况的静帧与 MOV 后，可保留配对、只处理静帧，或导出单文件 Google 动态照片。分享 Google JPEG 时只发送包含视频的 `_MP.jpg`。
- 从局域网接收多组同名照片时，按收件批次分开保存。转换前检查拆分视频、配对文件和 `.pvt` 目录的重名冲突。

## 动态照片与桌面摄影风格

- 内嵌动态照片可选择 Android 通用、OPPO、小米、vivo、三星、华为或荣耀。详情显示实际格式、保留的主视频和省略的附加资源。完整的 vivo 动态 JPEG 可原样保留，三星使用通用格式。
- 华为原生 OpenHarmony 动态 HEIC 可以原样保留。其他华为输出和荣耀需确认使用 Android 通用格式。确认只对本轮有效。
- 选「JPEG」后，带可用增益图的 HEIC 会导出双层 HDR JPEG 动态照片，普通 HEIC 导出 SDR JPEG。转换前可查看两种格式的数量和逐张质量。主视频不转码。
- macOS、Windows 和 Linux 的静图摄影风格 3 支持选择 Portable 模型目录和档位。使用前验证五个标准档模型和 ONNX Runtime，模型缺失时可保留原设置与上次成品。

## 安装与升级

支持 Windows x64、Apple Silicon Mac、Linux x64 预览版、Android ARM64、iOS 和 HarmonyOS。iOS 与 HarmonyOS 附件需要自行签名。覆盖安装时请使用原客户端和原签名，保留源照片及配对视频。

同一设备也可选择 [SwiftUI 原生版](https://github.com/BeetMan/XDRemux-Flutter/blob/main/tools/installer/RELEASE_NOTES_apple-v1.5.0.md) 或 [ArkUI 原生版](https://github.com/BeetMan/XDRemux-Flutter/blob/main/apps/harmony/RELEASE_NOTES_v1.5.0.md)。各客户端独立保存队列与设置。详见[安装说明](https://github.com/BeetMan/XDRemux-Flutter/blob/main/docs/operations/installing.md)。

## 已知限制

- JPEG 主图采用有损编码。需要保留 HEIC 原始资源、厂商编辑数据或 Apple 编辑能力时，请保留原片。
- 部分 OPPO 相册二次编辑的人像缺少可用的原始资源。应用会提示无法转换。
- 旧版 HEIC 的 4:4:4 增益映射依赖系统解码。系统无法读取时仍可查看 SDR 主图。
- HDR 提亮、动态播放与编辑效果取决于系统图库和接收方式。鸿蒙 Flutter 版通过文件分享导出，多文件结果会合成 ZIP。
