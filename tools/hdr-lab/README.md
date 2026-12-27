# 跨平台 HDR 回归实验室

同一批原片分别经过 Apple 标准 HEIC、OPPO 兼容 HEIC、ISO HDR JPEG 和实况导出。报告把核心回读、系统解码和 FFmpeg 像素对照分开，便于定位格式兼容或画面偏差。

## 运行

在仓库根目录准备 Flutter 构建所用的 Rust 工具链和桌面版 x265，安装 FFmpeg。使用 `XDREMUX_FFMPEG` 可以指定其他路径。摄影风格 3 需要相应的纹理适配器，可用 `XDREMUX_TEXTURE_ADAPTER` 指定可执行文件。

```sh
cp tools/hdr-lab/manifest.example.json tools/hdr-lab/manifest.json
```

清单使用 UTF-8 编码，修改 `mediaRoot` 和 `outputRoot`。Windows 路径可以写成 `C:/media`。样片路径相对 `mediaRoot`，输出根目录请放在仓库外。使用独立的运行目录，每次新测设置不同的 `--run-id`，省略时按本地时间命名。

```sh
# macOS 上进行转换、系统探测和像素对照
python3 tools/hdr-lab/run_lab.py --run-id desktop --no-android

# 只测实况，跳过两端系统探针
python3 tools/hdr-lab/run_lab.py --only live-3715 live-0004 --no-android --no-macos

# OPPO 原片另测 Exif 方向 2 至 8
python3 tools/hdr-lab/run_lab.py --no-android --only oppo-lhdr --pixel-exif-variants

# 连接一台已授权的 Android 设备，同时运行系统探针
python3 tools/hdr-lab/run_lab.py --run-id devices --mode full

# 保留上次的转换产物，只验证结构报告和 Android 解码
python3 tools/hdr-lab/run_lab.py --run-id desktop --reuse --no-macos --no-pixels
```

Android 阶段会唤醒设备，检查并按需安装测试 APK，将样片推送至 `/data/local/tmp/xdremux-hdr-stage`。需配置 Android SDK 与 ADB。默认只推成品，`--mode full` 也推送原片。使用 `--android-skip-install` 可限制为已装的探针。探测按完整路径记录，同名文件各自分目录。没有设备时加 `--no-android`，没有 macOS 时加 `--no-macos`。

`--reuse` 要求保存的任务与本轮输入路径和配方一致，适用于原片及成品未变、仅重做系统探测的场景。重新导出或替换文件后请使用新的运行目录。可叠加 `--reuse-android` 复用同批 Android 结果。选择 `--mode full` 或 `--android-include-sources` 后，缺少原片记录、原片探测或解码失败都会导致该次运行失败。原片无需被 Android 识别为 HDR。探针与像素阶段默认并行，`--sequential` 改为依次运行。

## 结果

`<outputRoot>/<run-id>/report.md` 汇总每个配方的显示尺寸、方向、结构与系统识别结果。对应目录内有批处理任务 `jobs.json`、结构回读 `rust-results.json`、Android 探测结果 `android-report.json` 与 `android-report.md`、像素报告 `hdr-pixels.md`。本机清单、原片和输出不提交到仓库。

- 源图和成品按容器属性关联顺序解析旋转、镜像，无容器变换时才用 Exif。JPEG 已经按方向烘焙时比较显示尺寸。
- 负例只在样片存在、转换拒绝且未生成产物时通过。配置 `expectError` 后还会核对拒绝原因。
- HEIC 记录增益映射的结构与编码声明。LHDR 的 Apple 模式可能声明三通道 `pixi` 并编码为单色，单独展示引用关系是否有效。双层 JPEG 校验静帧，Google 动态照片额外校验视频及 HEIC 的 OPPO 兼容标记，实况包检查目录结构和配对标识。
- macOS 使用 ImageIO 与 Core Image，检查 HDR 内容余量大于 1。Android 对 OPPO 兼容 HEIC、双层 JPEG 和 Google 动态照片要求系统报告增益图，记录 Apple 标准 HEIC 的实际表现。HEIC 的兼容性要求取决于配方参数。默认 `outputMode` 为 `oppo`，`oppoCompatibility` 为 `on`。选择 `apple` 或关闭 OPPO 兼容后仅要求成功解码。
- FFmpeg 对同一批可转换 HEIC 原片独立生成 Apple、OPPO 两种静帧并重建 HDR。以原片中的 HEVC 图像项判断格式。混合清单中的 Ultra HDR JPEG 原片仍参与转换和系统探测。此阶段不评价 JPEG 质量或实况视频。加 `--no-pixels` 跳过。
- 任何选中阶段执行失败、发现异常或像素超限时进程返回非零。报告分列各阶段结论。当前实测与已知偏差见 [1.5 HDR 基线](../../docs/validation/v1.5.0-hdr-lab-20261222.md)。

实验室调用 [Rust 示例](../../xdremux/rust/examples/hdr_lab.rs)，不参与常规客户端打包。`oppo_tail.py` 的 `list`、`extract` 和 `inject` 可用于检查、提取或构造 OPPO 尾部变体，常规 OPPO 兼容输出由主线转换管线直接生成。

跨版本对照见 [U7b 解码基线](../../docs/validation/v1.5.0-u7b-decode.md)。配套回归按 JPEG 95、75 两档比较双层解码与重建结果，并核对 HEIC 主图码流、实况视频和封面时间。

## 实况 HDR Look 亮度对照

在 macOS 26 或更高版本上用 Xcode 26+ 编译。输入同一实况照片的两份 HLG MOV 或两张 HDR HEIC。将参考成品放在前面。

```bash
swiftc -O tools/hdr-lab/compare_live_hdr.swift -o /tmp/compare_live_hdr
/tmp/compare_live_hdr reference.mov candidate.mov > movie.json
/tmp/compare_live_hdr reference.heic candidate.heic > still.json
```

视频按显示时间配对，帧数或时间戳不一致时停止并返回 1。每帧在可见区采样 256×192 个点，静图展开 HDR 后按相同网格采样。两者都按存储方向计算扩展线性 Display P3 的相对亮度，1 表示 SDR 参考白。JSON 中 `frames` 给出两份成品逐帧的均值、P99 和平均绝对差。用 HDR Look 回执中的 `video.still_anchor_frame` 查封面及相邻帧。[实拍对照](../../docs/validation/v1.5.0-b11-live-hdr-look.md)
