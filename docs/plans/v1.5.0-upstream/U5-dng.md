# U5 · OPPO Find X9 Ultra DNG 摄影风格

[1.5 同步计划](README.md) · 已完成[只读识别](../../validation/v1.5.0-u5-dng.md)。完整转换待原始横、竖 DNG 验收。

**输出定义**　保留 DNG 原件，以内嵌全尺寸 Display P3 JPEG 为主图，结合 RAW 与相机配置进行受限校正，输出一张含 ISO HDR、摄影风格和纹理风格的 HEIC。详情页明确写出预览图来源以及重新编码的事实。输出文件与原件并存。

参照上游 [#122](https://github.com/21Z121Z1/XDRemux/pull/122)、[#123](https://github.com/21Z121Z1/XDRemux/pull/123) 和[合并后的 DNG 说明](https://github.com/21Z121Z1/XDRemux/blob/7ede8c74/docs/apple-features.md#dng-摄影风格)。上游对照命令为 `xdremux convert photo.dng --apple styles -o new.heic`。Portable 在此处负责纹理推理，完整转换仍使用 macOS 27+、Apple 适配器、Metal、Vision 和 LibRaw 的 `dcraw_emu`。

## U5a · 容器解析与只读识别

在 Rust 独立实现 DNG 识别与资源定位，返回决定能否转换的具体依据。按实际 IFD 和 SubIFD 引用定位原始平面、预览和增益映射。限定 Find X9 Ultra 已知的 DNG 1.4 结构，检查 16 位 BGGR、双光源配置、全尺寸 P3 JPEG、Exif 方向 1 或 6、宽高各半的 ISO 增益映射、主图色彩空间和一组参数。码值通道数单独判断，RGB 使用共享参数时保留三个通道。

合成最小解析样本，逐项移除或改变预览、相机配置、位深、方向、增益尺寸和引用，覆盖普通 TIFF、其他机型 DNG 和截断输入。规划和执行给出一致的原因，原件与目标目录保持不变。先在开发工具输出识别报告，供真图接入时查差异。

## U5b · 实拍对照与 Native 成品

本机 `test-media` 与 `samples` 暂缺 DNG 原件。需要 Find X9 Ultra 未经相册导出的相机 DNG，优先横向和竖向各一张，覆盖人物与高光。若有同次拍摄的直出 JPEG 或 HEIC，一并保留供画面比较。先看解析报告再判断样本是否符合该布局。

1. 注册 RAW 与 JPEG 的裁切、缩放、方向和色彩空间。参照[上游配准与拟合](https://github.com/21Z121Z1/XDRemux/tree/7ede8c74/crates/xdremux-engine/src/dng_styles)，分别保留零校正和上游 15% 受限校正的对照。依据不足时拒绝输出。
2. 从解码后的线性缩略图拟合曲线，生成单张空间 Main10 Delta，复用 `linear_thumbnail.rs`、`styles_fit.rs`、`styles_native.rs` 及 HEIF 写出。按实际元数据确认本项目的风格级别映射，避免直接把上游 V1 当成本项目的界面编号。
3. 通过现有 Native 路径生成纹理。比较添加纹理前后的主图、增益和基础风格载荷。以 ImageIO、原生纹理回读、反向渲染和「照片」实测核对人物、方向、肤色、高光与编辑范围。

## U5c · Portable 与入口

用同一份正向预览和线性引导图接 U3，核对脸框、人物数、蒙版和旋转后的坐标。先做 macOS CLI 与 SwiftUI、Flutter macOS 单张导入。资源与后端检查通过后开放 Apple 标准 HEIC 目标。Finder 拖入、选择文件和队列恢复应一致。若只支持单张，批量规划须逐项说明限制，其他照片照常处理。

交付解析及成品分开的测试、上游与候选的横竖图对比、转换耗时和依赖安装说明。`docs/validation/v1.5.0-u5-dng.md` 分别标注解析、Native、Portable 与 iPhone 编辑结果。真实原件到位前只能确认解析及负例。
