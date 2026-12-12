# 研究 06：全平台硬件 HEVC 编码与 10-bit / 4:4:4 质量速度矩阵

> **建议分支**：`research/hw-hevc-matrix`
> **建议 Worktree**：`git worktree add ../wt-hw-hevc -b research/hw-hevc-matrix dev/0.5.0`
> **基线**：`dev/0.5.0 @ cf76e3b4`
> **特别注意（现有 WIP 迁移）**：`/Volumes/MacData/XDRemux/wt-harmony-native` 中已有未提交的鸿蒙 AVCodec 硬件编码探针 WIP（`hevc_probe.cpp`、`hevc_probe_core.h`、`HevcProbe.ets`、`probeability/`、`hevc_probe_core_test.cpp`）。接手本项的 Agent **应先把那批探针文件干净迁到 `research/hw-hevc-matrix`**，勿直接在 `dev/0.5.0` 或旧 `feat/harmony-native` 上继续堆叠。

---

## 1. 问题与目标

单张 50MP 照片在软件 x265 下切 512×512 分块编码仍是移动端（尤其麒麟/鸿蒙与中端安卓机）的最大耗时瓶颈；同时不同平台硬件编码器对 **4:2:0 / 4:4:4 / 单色 4:0:0 / 10-bit Main10 / 恒定质量 CQ / 512×512 瓦片** 的支持参差不齐。

**研究目标**：建立覆盖 **Apple VideoToolbox、HarmonyOS AVCodec、Android MediaCodec、跨平台 x265（NEON + Main10）** 的统一实测矩阵，回答三个工程决策问题：
1. **HarmonyOS AVCodec** 在 Pura X 真机上能否以接近 x265 CRF14 的画质编码 512×512 主图瓦片？实测提速多少倍？
2. **Android MediaCodec**（高通 / 联发科）硬件编码分块路径与软件 x265 NEON 相比，画质（PSNR / SSIM / 块边界接缝）与耗时差距多大？是否值得默认开启？
3. **x265 ARM64 NEON 汇编**在 Apple Silicon / iOS / Android 构建脚本中是否还有遗漏关闭（[ohos-hw-hevc-20261115.md](../ohos-hw-hevc-20261115.md#L30) 曾指出 `build_apple.sh` / `build_ios.sh` / `release.yml` 均设了 `ENABLE_ASSEMBLY=OFF`），以及 **10-bit Main10** 在各平台的静态链接与收益边界？

## 2. 已有基础与证据

- 鸿蒙硬件编码前置调研：[ohos-hw-hevc-20261115.md](../ohos-hw-hevc-20261115.md)（已确认 OHOS x265 开 NEON 主图提速 1.36–1.58×、增益图提速 2.34× 且逐字节一致；已识别 AVCodec 只适合接 4:2:0 主图和彩色增益图，4:4:4 / 单色 / 10-bit 留在 x265）。
- x265 Main10 可行性验证：[x265-main10-feasibility-20261025.md](../x265-main10-feasibility-20261025.md)（已验证 Windows multilib `x265_10bit` 静态链接可行）。
- Rust 编码后端抽象已就位：`xdremux/rust/src/hevc/`（`EncodeRequest` + `x265` + `VideoToolbox`）；Flutter Android 已有 `prepareTiles` → MediaCodec → `assembleTiles` 分离路径。

## 3. 分步研究计划

### Step 1：盘点并实测全平台 x265 NEON 汇编开关（快赢项）
1. 核查 `xdremux/rust/build_apple.sh`、`build_ios.sh`、`build_ios_sim.sh`、`build_ohos.sh` 与 `.github/workflows/release.yml` 中 ARM64 构建的 `ENABLE_ASSEMBLY` 与 CPU 扩展标志（牢记跨编译禁止无条件启用 dotprod/i8mm/SVE，见 `ohos-hw-hevc` §2.2）。
2. 在 Apple Silicon / iOS / Android 真机上跑 `x265_tile_bench.c` 对照开关 NEON 的耗时与输出哈希一致性。

### Step 2：HarmonyOS AVCodec 真机探针实测（迁移 `wt-harmony-native` WIP）
1. 将 `wt-harmony-native` 中未提交的 `hevc_probe.*` / `HevcProbe.ets` 迁入 `research/hw-hevc-matrix`。
2. 在 Pura X 真机上运行探针，实测并记录：
   - 512×512 瓦片能否稳定编码、单张 48 块主图总耗时（对比 x265 NEON）；
   - CQ / SQR 质量档位对应的实际码率、PSNR、SSIM，以及暗部/蓝天渐变是否有肉眼可见块边界或色带；
   - 导出的 VPS/SPS/PPS 与 slice 能否被 Rust ISOBMFF 拼装器无报错封装并通过 Apple「照片」/华为图库解码。

### Step 3：VideoToolbox vs Android MediaCodec vs x265 Main10 对比基线
1. 用同一批 3 张原片（12MP、50MP 夜景、高饱和 UHDR）在四端跑完整转换耗时、输出体积与 FFmpeg 重建像素 PSNR/MAE 对比。
2. 评估 10-bit 线性缩略图（Styles 2/3）与 10-bit 主图在各平台开启 `x265_10bit` 后的二进制体积增量与画质收益。

## 4. Go / No-Go 退出标准

- **Go（NEON 开关）**：ARM64 开启基础 NEON 后输出与纯 C 逐字节一致且提速 > 1.3× → 直接拆独立小 PR 合入主线。
- **Go（OHOS AVCodec 后端）**：Pura X 真机实测提速 ≥ 3×、PSNR 接近 x265 CRF14（无块接缝/色带）且封装后在 Apple / 华为图库双端正常解码 → 进入正式 Rust `hevc/ohos.rs` 开发排期。
- **No-Go**：若硬件编码器强制低画质/不支持 512 瓦片/色彩元数据错乱，则不接入主图硬件编码，专注优化 x265 NEON 与线程调度。

## 5. 分支与交付物

- 所有探针与基准代码仅留在 `research/hw-hevc-matrix` 分支。
- 交付 `docs/research/hw-hevc-matrix-YYYYMMDD.md`（全平台速度/画质/比特流兼容性对照表 + 明确建议）。
