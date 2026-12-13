# 跨系统 HDR 回归实验室（research/hdr-regression-lab）

把「批量转换 → 结构回读 → macOS CoreImage 探针 → Android ADB 探针 →（可选）P0-1 像素校验」
串成一条命令，产出可读的 Markdown 兼容矩阵。

## 组成

| 文件 | 作用 |
| --- | --- |
| `manifest.example.json` | 黄金样本清单模板（8 类输入、配方、实况对）。复制成 `manifest.json` 后按本机路径改。 |
| `run_lab.py` | 编排器：生成任务、调用 Rust 驱动、并行跑 macOS / Android / 像素三个探测阶段、合并报告并标红回归。 |
| `macos_probe.swift` | macOS 系统层探针：ImageIO 类型/尺寸/方向、HDR 与 ISO 增益映射辅助数据、Core Image `expandToHDR` 余量与线性渲染峰值。 |
| `xdremux/rust/src/bin/hdr_lab.rs` | Rust 批处理驱动：`convert` / `motion` / `pair` / `inspect` 四类任务，产物统一做结构回读。 |
| `android_stage.py` | Android 阶段驱动：探针已装则复用、批量推送后逐文件 `mv`、逐文件 `am instrument`（带超时），复用 `tools/android/hdr_probe.py` 的构建、解析与渲染。 |
| `oppo_tail.py` | OPPO 兼容标记（`QTI ` 尾部）的 `list` / `extract` / `inject`：可中和清单条目、选择注入位置（`before-mpvd` / `eof`）。变体实验专用。 |

`manifest.json` 与所有产物都不入 Git（`.gitignore` 已忽略 `manifest.json`；产物写在 `outputRoot`）。

## 准备

```sh
cd /Volumes/MacData/XDRemux/wt-hdr-lab
cp tools/hdr-lab/manifest.example.json tools/hdr-lab/manifest.json   # 按本机改路径
ln -sfn /Volumes/MacData/XDRemux/XDRemux-Flutter/xdremux/rust/vendor/x265 xdremux/rust/vendor/x265
cargo build -p xdremux-core --bin hdr_lab
(cd xdremux/apple-texture-adapter && swift build -c release)          # 只有 Styles 3 配方需要
```

`vendor/x265` 在仓库里被忽略，需要从主检出链接或重新克隆；Android 探针需要 `ANDROID_HOME`
（默认 `~/Library/Android/sdk`）与已连接的设备。

## 运行

```sh
python3 tools/hdr-lab/run_lab.py                       # 常规回归：Android 只推产物，像素阶段默认开启
python3 tools/hdr-lab/run_lab.py --mode full           # 连源样本一起推上设备（更慢）
python3 tools/hdr-lab/run_lab.py --only oppo-uhdr      # 只跑某几个样本 / 实况对
python3 tools/hdr-lab/run_lab.py --no-android          # 没有设备时
python3 tools/hdr-lab/run_lab.py --no-pixels           # 跳过 P0-1 像素阶段
python3 tools/hdr-lab/run_lab.py --sequential          # 三个探测阶段串行（默认并行）
python3 tools/hdr-lab/run_lab.py --reuse --no-macos --no-pixels   # 只重跑 Android 阶段
```

报告默认写到 `<outputRoot>/<run-id>/report.md`，原始数据同目录：
`jobs.json`、`rust-results.json`、`android-report.json`、`android-report.md`、`hdr-pixels.md`。
报告末尾的「耗时」小节给出各阶段与总墙钟（门槛 300 秒）。

## 判定口径

- **转换**：配方失败即标红；`expectFailure` 的损坏样本若转换成功，判为 fail-closed 违例。
- **方向**：按阅读器规则取「容器 `imir`/`irot` 优先，否则 Exif」，与源样本的有效变换不一致即标红。
- **尺寸**：按有效变换换算成显示尺寸后与源样本比较。
- **回读**：双层 HDR JPEG 与 Google Motion Photo 各自走核心的校验函数，失败即标红。
- **macOS**：`expandToHDR` 后 `contentHeadroom ≤ 1` 视为系统未识别为 HDR。
- **Android**：只对预期会被识别的配方（OPPO 兼容 HEIC、双层 JPEG）要求 `ImageDecoder` 报告增益映射；
  Apple 标准 ISO HEIC 在 ColorOS 上不点亮属于已知平台边界，只记录不标红。

## 已知边界

- Google Motion Photo 的输出文件名必须在扩展名前以 `MP` 结尾（核心校验），编排器已按此命名。
- 共享管线拒绝把 ISO 源导出为 OPPO 兼容 HEIC，因此「带 OPPO 兼容标记的 Motion Photo HEIC」
  无法由本实验室产出，需要用 `oppo_tail.py` 手工构造容器后再上机。
- 设备休眠时 `adb install` 会挂住，编排器在 Android 阶段前会先发 `KEYCODE_WAKEUP`。
- 批量推送要求样本文件名唯一；不同目录下的同名产物会自动退回逐个直推。
