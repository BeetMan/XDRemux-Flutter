# 研究 01：开源跨平台 Styles 3 纹理推理（脱离 macOS 27 私有框架）

> **建议分支**：`research/portable-styles3-texture`
> **建议 Worktree**：`git worktree add ../wt-portable-styles3 -b research/portable-styles3-texture dev/0.5.0`
> **基线**：`dev/0.5.0 @ cf76e3b4`
> **上游对照**：`21Z121Z1/XDRemux` PR #121（`5f438d2a`，`xdremux-infer` + `ort` ONNX Runtime，详见 [upstream-20261212.md](../upstream-20261212.md)）
> **性质**：长周期算法 / 模型研究（禁止未验收直接把 ONNX Runtime 或模型权重合入主线）

---

## 1. 问题与目标

当前本仓库的 Styles 3（任务 E）仅在 **macOS 27 + Apple Silicon** 上通过私有框架助手 [xdremux/apple-texture-adapter/](../../../xdremux/apple-texture-adapter/) 生成真实 768px 人物部位遮罩与非线 Display P3 统计量；在 **Windows、Linux、Android、HarmonyOS、iOS** 上均退回 Standard 占位（12 张黑图 + 固定默认参数），导致柔肤与人像颗粒调节幅度明显不足。

**研究目标**：评估并验证一条**全平台开源可控**的 Styles 3 纹理推理方案，使非 macOS 27 平台输出的人像纹理效果（柔肤 / 光晕 / 胶片）在 iPhone「照片」中接近 macOS 原生助手基线。

## 2. 已有基础与证据

- 原生基线已工程验收并校准（`a816e048`）：输入为非线性 Display P3（4096px 分析）、紧致 ROI 统计、弧度制参数、768px 语义遮罩；在 GM `IMG_0004.HEIC` 上满档胶片对照全图 MAE `0.359/255`、高频颗粒 RMS `-0.25%`。
- 上游复查结论（[upstream-20261212.md](../upstream-20261212.md)）：上游 PR #121 引入了 `xdremux-infer` + `ort = 2.0.0-rc.15`（+13,777 行），但合入时 Linux/Windows CI 与性能门禁未全绿、模型权重不随包分发、且尚未完成物理 Apple Photos 交互验收。**不应直接整包搬运代码，必须先做对照 spike。**
- 本仓库现有写入侧：[texture_styles.rs](../../../xdremux/rust/src/texture_styles.rs)、[semantic_mattes.rs](../../../xdremux/rust/src/semantic_mattes.rs)、[apple_texture.rs](../../../xdremux/rust/src/apple_texture.rs)。

## 3. 分步研究计划

### Step 1：上游 #121 对照 Spike（独立验证，不改本仓生产代码）
1. 在临时隔离环境编译上游 `5f438d2a`（或最新 `upstream/main`）的 `xdremux-infer` CLI，记录其使用的模型列表、输入分辨率、许可证类型（Apache/MIT/非商用）与安装包体积。
2. 选取 4 类固定样本（单人正面、多人、逆光/夜景人像、无人风景，含 GM `IMG_0004.HEIC`），对比三份输出：
   - ① macOS 27 原生助手输出（金标准）；
   - ② 本仓库现有 Standard 降级输出；
   - ③ 上游 portable inference 输出。
3. 比较 12 个部位遮罩 IoU/覆盖度、`TextureStyle` plist 关键统计量差异，以及导入 macOS / iPhone「照片」拉满柔肤、光晕、胶片后的视觉差异。

### Step 2：端侧部署可行性评估（移动 + 桌面）
1. 对比候选推理后端：
   - **桌面（Win / Linux / Intel Mac）**：ONNX Runtime（CPU / DirectML / CoreML EP）作为可选外部插件或按需下载包；
   - **iOS**：Vision `VNGeneratePersonSegmentationRequest` / `VNGenerateForegroundInstanceMaskRequest` 或 CoreML 轻量分割模型；
   - **Android / HarmonyOS**：NNAPI / MindSpore Lite / ONNX Runtime Mobile（关注 APK/HAP 体积增幅与内存峰值，避免 50MP OOM）。
2. 明确「按需下载模型包」架构：核心二进制体积保持精简，首次开启跨平台高质量 Styles 3 时由用户触发下载并校验 SHA256。

### Step 3：最小原型（仅留在研究分支）
- 在 `research/portable-styles3-texture` 分支实现一个独立子 crate 或 CLI 探针，通过与 `xdremux-texture-adapter` **相同的 JSON + 遮罩文件协议**对接 `apple_texture.rs`，验证无侵入替换可行性。

## 4. Go / No-Go 退出标准

- **Go**：① 模型权重许可证允许分发或合法按需下载；② 单张 12–50MP 人像在消费级 CPU/手机端耗时 < 3s、内存增量 < 300MB；③ 在 iPhone「照片」中柔肤/胶片可调范围与视觉观感明显优于 Standard 且无明显溢色/边缘锯齿。
- **No-Go / 暂缓**：若许可证受限、端侧耗时 > 10s 或人像部位边缘伪影在「照片」中不可接受，记录数据到 `docs/research/portable-styles3-YYYYMMDD.md` 并等待上游迭代。

## 5. 分支与交付物

- 代码仅提交到 `research/portable-styles3-texture`（独立 worktree）。
- 交付研究报告 `docs/research/portable-styles3-YYYYMMDD.md`（附对比表、模型许可证审计、内存/耗时实测与真机验收结论，未测项标 `[未验证]`）。
