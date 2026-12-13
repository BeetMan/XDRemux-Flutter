# 缺陷单：UHDR 横构图样本导出的增益图与主图错位（P0-1 像素阶段新发现）

- 状态：待定位
- 发现：跨系统 HDR 回归实验室（研究分支 `research/hdr-regression-lab`，2026-12-13），首次开启 `--pixels` 后暴露
- 基线：`dev/0.5.0 @ cf76e3b4`（研究分支只新增了 `xdremux/rust/src/bin/hdr_lab.rs`，转换代码未改动，
  因此这是基线行为，不是实验室引入的）
- 关联：研究 07 报告 `docs/research/hdr-regression-lab-20261213.md`

## 复现

样本：`/Volumes/MacData/XDRemux/test-media/sources/oppo-camera-heic/IMG20260814202514.heic`（UHDR，横构图）

```bash
XDREMUX_FFMPEG=/opt/homebrew/bin/ffmpeg \
XDREMUX_HDR_PIXEL_SAMPLES=/Volumes/MacData/XDRemux/test-media/sources/oppo-camera-heic/IMG20260814202514.heic \
XDREMUX_HDR_PIXEL_REPORT=/tmp/hdr-pixels.md \
XDREMUX_HDR_PIXEL_EXIF_VARIANTS=0 \
cargo test -p xdremux-core --test hdr_pixels -- --ignored --nocapture
```

同一批 6 个样本里，另外 5 个（3 张 OPPO 中的 2 张、iPhone 16e、iPhone 18 Pro、IMG_3715）全部通过，
只有这一个样本在 Apple 与 OPPO 两种模式下都失败。

## 现象

| 检查 | Apple 模式 | OPPO 模式 |
| --- | --- | --- |
| 主图解码 | 通过（逐像素相同） | 通过（逐像素相同） |
| 方向声明 | 通过 | 通过 |
| 增益参数 | 通过（capacity 0–2.30045） | 通过 |
| **增益映射对齐** | **未通过**：相关系数 0.994，平均差 0.0131 stop，99.9% 分位 0.2436，最大差 0.7127 stop；亮区中心 0.353/0.340 → 0.318/0.345 | **未通过**：相关系数 0.999/1.000/0.999，平均差 0.0931 stop，最大差 0.5657 stop；亮区中心 0.353/0.340 → 0.314/0.324 |
| **HDR 重建（2.30× / 4.00× / 8.00×）** | **未通过**：最大差 0.4190 stop | **未通过**：最大差 0.2965 stop，四角增益 0.280/0.232/0.565/0.379 → 0.164/0.090/0.478/0.273 |

主图、方向、增益参数都通过，说明**不是参数或方向问题，而是增益图内容/几何与主图对不上**：
亮区重心在水平方向偏移约 3.5% 画幅（0.353 → 0.318）。OPPO 模式四角增益值与源差异更大，
说明两种模式不只是「平移」，增益图的取值本身也被重新推导过。

## 与已知问题的关系

- 不是 §5.3（`pixi` 声明与 `hvcC` 通道不符）：该样本的 Apple 产物没有触发那条校验错误。
- 不是 ColorOS 识别问题：该样本的产物在 Android 上本来就不被识别（Apple 标准 ISO HEIC 的既有边界）。
- 系统层探针（macOS / Android）此前都没报异常——结构合法、尺寸方向一致，只有像素阶段能看出来。

## 待定位方向（尚未验证）

- [ ] 该 UHDR 源的私有尾部带 `crop.region` / `src.image` 等条目（见 `hdr-lab-out/r2/oppo-uhdr/` 的尾部清单），
      导出时是否按 crop 区域重采样了增益图而主图保持原样？
- [ ] UHDR 横构图（4:3 画幅、增益图 2048×1536）与竖构图样本的差异是否只在横构图路径上触发。
- [ ] OPPO 模式四角增益差异更大，是否说明 OPPO 模式走了另一条增益图推导路径（私有 `local.uhdr.gainmap.data`
      vs ISO `tmap`）？需要对比两条路径的输入。
- [ ] 源片自身的增益图与主图是否本来就存在偏移（即源片即错位）——需要用源片单独跑一次对齐检查来排除。

## 影响面

- 已确认：仅该样本；同一批另外 5 个样本通过。
- 未验证：其他 UHDR 横构图样本是否同样受影响（本机只有这一张 UHDR 横构图）。
- 严重度：增益图错位会让 HDR 重建在高光边缘出现错误提亮，肉眼可能表现为高光位置偏移；
  结构与系统层识别均正常，因此不会在现有回归里被发现——这正是开启 `--pixels` 的价值。
