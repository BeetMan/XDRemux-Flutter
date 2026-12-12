# 研究 07：跨系统真机 HDR 回归实验室（自动化探针与兼容矩阵）

> **建议分支**：`research/hdr-regression-lab`
> **建议 Worktree**：`git worktree add ../wt-hdr-lab -b research/hdr-regression-lab dev/0.5.0`
> **基线**：`dev/0.5.0 @ cf76e3b4`
> **顺带排查项**：V1 真机验证中发现的 **ColorOS 17 相册上 Google Motion Photo HEIC 能播动图但未点亮 HDR（而 JPG 可点亮）**

---

## 1. 问题与目标

本项目的最大隐性风险来自**四大系统（iOS / macOS、Android / ColorOS、HarmonyOS）的 OTA 静默变更**——例如此前已遇到过的：
- iOS 27 Beta `HardwareModel` 字符串变化导致 `CMITextureStyleTuningLookup` 回退；
- ColorOS 17.24 调整了人像/私有尾部容器解析；
- V1 真机实测发现 Apple 实况转 Google Motion Photo 时，**JPG 点亮 HDR，HEIC 播动图但未点亮 HDR**。

目前我们已零散建好 P0-1（FFmpeg 4 档余量像素校验）、P0-3（Android 硬件解码探针 [tools/android/hdr_probe.py](../../../tools/android/hdr_probe.py)）以及 macOS 原生校验能力，但尚未串成一套**可重复、一键出报告的回归实验室**。

**研究目标**：
1. 把现有像素校验 + Android 硬件探针 + macOS ImageIO/CoreImage 探针（及后续 HarmonyOS `hdc` 探针）整合为统一回归 runner，每次发版或系统大更后 5 分钟生成结构化兼容性报告。
2. 顺带借助该实验室的自动化对比能力，根因定位 **ColorOS 17 相册中 Google Motion Photo HEIC 不点亮 HDR** 的容器/路由条件。

## 2. 已有基础与证据

- P0-1 像素级验证方法与基线：[v0.4.9-hdr-pixels-20261212.md](../../validation/v0.4.9-hdr-pixels-20261212.md)（40 组对比，覆盖 Exif 2–8 方向与 0.24×/2×/4×/8× 余量）。
- P0-3 Android 硬件探针：[tools/android/hdr_probe.py](../../../tools/android/hdr_probe.py)（已在 Find X8 Ultra Android 17 上实测通过，`da4cc014`）。
- 样本池约定：`/Volumes/MacData/XDRemux/test-media/`（不入 Git，通过环境变量或配置文件指向）。

## 3. 分步研究计划

### Step 1：整理固定“黄金样本集清单”（Manifest）
- 定义一份本地清单配置（`manifest.example.json` 入库，实际路径指向本地 `test-media/`），覆盖 8 类关键输入：
  1. OPPO LHDR（含 Exif 旋转/镜像变体）
  2. OPPO UHDR（高饱和强色区）
  3. OPPO 人像 + 动态照片
  4. 华为 XMAGE HDR / 人像
  5. iPhone 16e 原片（Tag 49 MakerNote，`IMG_0015.HEIC`）
  6. iPhone Styles 2 实况（`IMG_3715.HEIC + .mov`）
  7. iPhone 18 Pro GM Styles 3 原片（`IMG_0004.HEIC`）
  8. 异常/损坏样本（检验 fail-closed 准入）

### Step 2：打通三端统一探针 Runner（Python + 轻量原生探针）
1. **数学与容器层（无设备即可跑，可入 CI）**：
   - 批量调用 `xdremux_core` 产出 `OPPO HEIC`、`Apple HEIC`、`Apple HEIC + Styles 3`、`HDR JPEG (Q95 / Q75)`、`Google HEIC / JPEG Motion Photo`、`Apple .pvt`；
   - 跑结构回读 + P0-1 FFmpeg 4 档余量逐像素比对，自动标红超阈值回归（如 > 0.02 stop 或尺寸/方向偏移）。
2. **macOS 系统层（本机一键跑）**：
   - 轻量 Swift CLI 探针调用 `CGImageSource` / `CIImage`（`expandToHDR`）检查每份产物的系统识别状态、解码尺寸、方向、GainMap 存在性与 EDR 峰值，并比对原片方向是否一致。
3. **Android 设备层（接 ADB 一键跑）**：
   - 复用 [tools/android/hdr_probe.py](../../../tools/android/hdr_probe.py) 批量推送并回读硬件 `Gainmap` 存在性、比例与方向，汇总成同一份 Markdown 矩阵报告。
4. **HarmonyOS 设备层（预留插槽）**：
   - 预留 `hdc` 推送与 `ImageSource` 探针接口，待有稳定鸿蒙真机连接时接入。

### Step 3：专项排查 — ColorOS 17 Google Motion Photo HEIC 不点亮 HDR
- 构造 4 组 `IMG_3715` Google HEIC 变体推送到 Find X8 Ultra 并用 `hdr_probe.py` + 相册目视对比：
  - ① 当前 `google-heic` 输出（纯 ISO `tmap` + 追加视频）；
  - ② 加上 OPPO 兼容标记（`oppo_compat`）的 `google-heic`；
  - ③ 静态 Apple 标准 ISO HEIC（无视频，确认对照基线：之前已观察到 OPPO 兼容 HEIC 点亮、纯 Apple 标准 HEIC 在 OPPO 相册不点亮）；
  - ④ 对比系统 `ImageDecoder`（`hdr_probe.py`）与 OPPO 相册行为差异，判定是「相册要求 OPPO 兼容标记」还是「追加 MP4 破坏了相册 HEIC HDR 识别」。

## 4. Go / No-Go 退出标准

- **Go（回归实验室）**：一条命令即可跑完「批量转换 → 像素校验 → macOS CoreImage 探针 → Android ADB 探针」并生成可读 Markdown 报告，总耗时 < 5 分钟。
- **Go（ColorOS 排查）**：明确给出 Google Motion Photo HEIC 在 OPPO 相册点亮 HDR 的最小充分条件（或在确认属 ColorOS 限制时记录为已知平台边界）。

## 5. 分支与交付物

- 所有脚本、Swift/Python 探针与示例清单提交到 `research/hdr-regression-lab` 分支；真机样本与生成的报告产物不入 Git。
- 交付研究报告 `docs/research/hdr-regression-lab-YYYYMMDD.md`（附首轮全矩阵实测报告与 ColorOS Motion Photo HEIC 排查结论）。
