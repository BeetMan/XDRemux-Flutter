# XDRemux HarmonyOS 原生版 1.5.0

在队列中为不同照片分别选择 OPPO 兼容 HEIC、Apple 标准 HEIC 或 ISO HDR JPEG。可以只转换选中的一张，也可以按各自的设置依次处理待转换照片。

## 从转换到系统图库

- 打开应用进入「转换」，左右滑动可切换「应用图库」和「互传」。宽屏用左右分栏查看队列和当前照片。全屏左右滑动只切换照片，按住可对比 SDR。
- 按筛选结果批量转换，暂停后可继续。重新转换失败时仍可导出上次成品，修改输出目录也会保留原成品的位置。
- 在详情或列表菜单选择「保存至图库」，可为合适的照片与视频准备系统动态照片。检查封面、时长与音轨后，用系统按钮确认保存。

## 队列与导出

- 每张照片分别保存输出选项、实况配对和上次成功的结果。取消当前转换后，后续照片继续等待，可以单独重试取消的项目。
- 支持将含有效增益映射的 HEIC 转为双层 ISO HDR JPEG，主图质量可在 50–100 之间调整，默认 95。
- 同时导入同名 HEIC 与 MOV，或打开 `.pvt.zip`，可选择保留 Apple 实况、转换为 Google 动态照片或只处理静帧。通过局域网接收的配对也可以在队列中选择输出方式。
- 对支持的内嵌动态照片，可拆分静帧和视频，也可生成配对的 HEIC 与 MOV 文档。向 Mac 传输时可以选择 `.pvt.zip`，解压后把整个 `.pvt` 包导入「照片」。

## 安装与升级

原生版使用 `XDRemux-HarmonyOS-Native-1.5.0-unsigned.hap`。适用于 ARM64 设备，要求 HarmonyOS 7（API 26）及以上。使用与设备和包名 `io.github.beetman.xdremux.arkui` 匹配的开发证书及 Profile 签名后安装。

从 0.5.5 升级请沿用原签名。此包可与 [鸿蒙 Flutter 版](https://github.com/BeetMan/XDRemux-Flutter/blob/main/tools/installer/RELEASE_NOTES_v1.5.0.md) 共存。Apple 设备可选 [SwiftUI 版](https://github.com/BeetMan/XDRemux-Flutter/blob/main/tools/installer/RELEASE_NOTES_apple-v1.5.0.md)。

## 已知限制

仅含 ISO 增益映射的 HEIC 在部分机型的系统图库中会出现损坏的静帧。此类照片可导出配对文件或改用 JPEG。切到后台后，当前转换结束时队列暂停，返回前台后请手动继续。Apple 实况通过配对文件或压缩包交付。华为图库的原生动态播放与 HDR 显示取决于机型和系统版本。
