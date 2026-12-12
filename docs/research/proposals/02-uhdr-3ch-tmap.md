# 研究 02：OPPO UHDR 强色区三通道 `tmap` 精度与跨系统兼容边界

> **建议分支**：`research/uhdr-3ch-tmap`
> **建议 Worktree**：`git worktree add ../wt-uhdr-3ch-tmap -b research/uhdr-3ch-tmap dev/0.5.0`
> **基线**：`dev/0.5.0 @ cf76e3b4`
> **性质**：HDR 核心算法与跨平台兼容性实证研究（短中期，高确定性）

---

## 1. 问题与目标

P0-1 像素级验收（[v0.4.9-hdr-pixels-20261212.md](../../validation/v0.4.9-hdr-pixels-20261212.md)）已定位一个明确数值差距：
- OPPO LHDR → Apple / OPPO：增益映射 99.9% 分位偏差 ≤ 0.0009 stop，最大 ≤ 0.0122 stop（几乎无损）。
- **OPPO UHDR → Apple**：增益映射 99.9% 分位偏差 `0.0722 stop`，**强色区最大偏差 `0.6225 stop`**（HDR 重建最大 `0.3271 stop`）。
- **OPPO UHDR → OPPO**：最大偏差 `0.4478 stop`。

**研究目标**：
1. 摸清 **ISO 21496-1 三通道增益映射（`is_multichannel = 1`，142B `tmap`）** 在 iOS、macOS、Android 14–17、ColorOS 17、HarmonyOS 7 上的真实解析与点亮兼容性。
2. 决定「Apple 模式对 UHDR 源是否默认启用三通道 `tmap`」，并在不支持三通道的平台上探索感知误差更小的单通道压缩/投影算法。

## 2. 已有基础与证据

- 相关核心代码：[iso21496.rs](../../../xdremux/rust/src/iso21496.rs)（已支持 1 通道 62B 与 3 通道 142B `tmap` 序列化）、[isobmff_write.rs](../../../xdremux/rust/src/isobmff_write.rs)、[jpeg_export_heif.rs](../../../xdremux/rust/src/jpeg_export_heif.rs)。
- 已有验证工具：P0-1 FFmpeg 4 档余量（0.24× / 2× / 4× / 8×）逐像素校验脚本与 P0-3 Android 硬件探针 [tools/android/hdr_probe.py](../../../tools/android/hdr_probe.py)。
- 历史观察（[ohos-hw-hevc-20261115.md](../ohos-hw-hevc-20261115.md)）：Android 部分路径的增益图解码偏好单色 `i400`，鸿蒙全模式目前统一走 4:2:0 增益图；VideoToolbox 会把 4:4:4 编码降为 4:2:0。

## 3. 分步研究计划

### Step 1：构造对照样本集（纯研究分支生成，不改默认行为）
1. 挑选 4–6 张高饱和霓虹、夕阳、彩色灯牌 OPPO UHDR 原片（覆盖强红/强蓝高光）。
2. 在研究分支中为每张原片生成 4 组候选成品（HEIC 与双层 HDR JPEG 各测）：
   - `A`：当前基线（单通道 `tmap` + 单色增益图）；
   - `B`：三通道 `tmap` + `4:2:0` YUV 彩色增益图；
   - `C`：三通道 `tmap` + `4:4:4` YUV 彩色增益图（x265 `main444-8`）；
   - `D`：单通道 `tmap` 但采用优化后的单通道投影权重（如 BT.2020/P3 亮度加权 vs 通道几何均值）。

### Step 2：像素级数学误差评测（复用 P0-1 方法）
- 用 FFmpeg 在 0.24× / 2× / 4× / 8× 四个显示余量下对比 `A/B/C/D` 与原片的 99.9% 分位与最大 stop 偏差，确认 `B/C` 是否能把 `0.62 stop` 压回 `< 0.05 stop`，以及 `4:2:0` 相对 `4:4:4` 在强色边缘的损失大小。

### Step 3：跨系统真机兼容性矩阵实测
- 将 `A/B/C` 同步导入以下真实环境并记录「是否点亮 HDR、颜色是否偏色、编辑后是否保 HDR」：
  - macOS 27「照片」+ 预览 + CoreImage；
  - iPhone（iOS 18 / 27）「照片」+ 叠加 Styles 2/3 编辑回读；
  - OPPO Find X8 Ultra（Android 17 / ColorOS 17）：系统相册 + `hdr_probe.py` 硬件解码回读；
  - HarmonyOS 7（Pura X）：华为系统图库。

## 4. Go / No-Go 退出标准

- **Go（切三通道）**：若目标平台（如 Apple 模式对应的 iOS/macOS）对 `B`（三通道 + 4:2:0）或 `C`（三通道 + 4:4:4）100% 正常点亮且支持 Styles 2/3 编辑，且最大偏差降到 `< 0.1 stop`，则提 PR 为对应模式启用三通道 `tmap`。
- **Go（优化单通道）**：若三通道在某目标相册（如 Android / ColorOS / HarmonyOS）存在不点亮或偏色，则保留单通道兼容路径，并将实测更优的 `D` 投影算法合入主线。

## 5. 分支与交付物

- 所有实验开关仅写在 `research/uhdr-3ch-tmap` 分支。
- 交付 `docs/research/uhdr-3ch-tmap-YYYYMMDD.md`（像素误差表 + 跨端真机兼容矩阵 + 明确推荐配置，未测设备标 `[未验证]`）。
