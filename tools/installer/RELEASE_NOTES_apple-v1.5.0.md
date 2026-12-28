# XDRemux SwiftUI 1.5.0

在 iPhone、iPad 或 Mac 上打开一张照片的详情，单独选择输出格式、JPEG 质量和实况处理方式。可以先转换这一张，再继续处理队列里其他照片。

## 主要变化

- 每张照片分别保存转换选项。详情中可查看当前设置和成品，恢复队列后可继续处理尚未完成的照片。
- 符合条件的 HDR HEIC 可导出双层 ISO HDR JPEG，也能转换为适合 OPPO 图库的兼容 HEIC。
- Apple 实况可以保留配对，或转换为 Google 动态照片 HEIC / JPEG。选择 Google JPEG 后，静帧和视频保存在同一个文件中。
- 打开内嵌视频的动态照片，在「处理方式」选「Android 动态照片」。可逐张指定 Android 通用、OPPO、小米、vivo、三星、华为或荣耀相册。选 JPEG 后，带可用增益图的 HEIC 导出双层 HDR JPEG，普通 HEIC 导出 SDR JPEG。主视频不转码。转换前可逐张核对格式、质量、相册回退和同名文件覆盖。
- Mac 在「Apple 标准 HEIC」下打开「摄影风格 3」，可逐张选择 Portable 推理、模型目录和档位。点击「验证模型」检查本地资源。已有摄影风格 3 的静帧也可重做纹理。
- 已有摄影风格的实况升级到摄影风格 3 时，补齐配对 MOV 的风格轨，并保留画面、声音与配对标识。
- 从分享扩展接收照片后，在主应用里选择转换方式。导出前请确认选中的是所需的静帧、实况配对或单文件动态照片。

## Mac 命令行

`xdremux convert --target` 新增 vivo、三星、华为和荣耀。用 `xdremux plan --json` 查看[实际布局、封面时间和省略的资源](https://github.com/BeetMan/XDRemux-Flutter/blob/main/docs/validation/v1.5.0-b11-android-motion.md)。华为无法原样保留或选择荣耀时，使用 `--allow-fallback` 确认导出 Android 通用格式。HEIC 转 JPEG 需 `--allow-lossy`，`motion.jpegGainMap` 表示 JPEG 是否带增益图。

`xdremux hdr-look` 支持带相机风格数据的[静图](https://github.com/BeetMan/XDRemux-Flutter/blob/main/docs/validation/v1.5.0-b10-hdr-look.md)和[实况照片](https://github.com/BeetMan/XDRemux-Flutter/blob/main/docs/validation/v1.5.0-b11-live-hdr-look.md)。实况可导出 HEIC 与 10 位 HLG MOV，也可用 `--motion-format pvt` 生成实况包。只需静图时使用 `--still-only`。实况渲染和静图逆色调映射需要 Apple Silicon、macOS 27 或更高版本和纹理适配器。

## 安装与升级

- **Apple Silicon Mac，macOS 14 及以上**。打开 `XDRemux-Apple-macOS-1.5.0.dmg`，将 `XDRemux.app` 拖到「应用程序」。
- **iPhone 和 iPad，iOS / iPadOS 17 及以上**。`XDRemux-Apple-iOS-1.5.0-unsigned.ipa` 需自行签名。使用 [TestFlight](https://testflight.apple.com/join/hPrW1UWn) 时，以邀请页显示的可用构建为准。

原生版沿用 `io.github.beetman.xdremux.swiftui`，可与 [Flutter 版](https://github.com/BeetMan/XDRemux-Flutter/blob/main/tools/installer/RELEASE_NOTES_v1.5.0.md) 共存。鸿蒙设备请参阅 [ArkUI 版](https://github.com/BeetMan/XDRemux-Flutter/blob/main/apps/harmony/RELEASE_NOTES_v1.5.0.md)。

## 已知限制

Portable 用于静帧。模型和 ONNX Runtime 需自行准备，运行库只使用可信来源。不同厂商的相册对动态照片的播放和分享支持有所不同。

请保留一份未经编辑的 HDR Look 实况成品。在 Mac「照片」中更换封面后，新封面可能偏暗。实况带有摄影风格时，换封面或调色后保存，HDR 视频回放也可能变暗。

ISO HDR JPEG 需要有效的 HDR 增益映射，主图会重新编码。需要在「照片」中继续调整摄影风格或人像时，请选择 Apple 标准 HEIC 并保留原片。实况的编辑与播放还取决于设备、系统和导入方式。
