# 研究 05：单目深度估计补齐 Apple 人像数据（任意照片可调景深）

> **建议分支**：`research/monocular-depth-portrait`
> **建议 Worktree**：`git worktree add ../wt-monocular-depth -b research/monocular-depth-portrait dev/0.5.0`
> **基线**：`dev/0.5.0 @ cf76e3b4`
> **上游对照**：`21Z121Z1/XDRemux` Open PR #102（Depth Pro 2 CoreML adapter，见 [upstream-20261212.md](../upstream-20261212.md)）
> **性质**：长周期算法 / 端侧模型研究（与研究 01 可共享「按需下载模型 + 外部推理协议」架构）

---

## 1. 问题与目标

当前本仓库的「Apple 人像数据」功能（[portrait.rs](../../../xdremux/rust/src/portrait.rs)、[portrait_depth.rs](../../../xdremux/rust/src/portrait_depth.rs)）仅能转换**原片本身携带深度图与人像分割图**的 OPPO / 华为人像照片。对于普通拍照模式、相机直出或无深度图的老照片，Apple「照片」无法提供事后虚化（光圈调节）与焦点切换。

**研究目标**：评估用开源单目深度估计模型（如 Apple Depth Pro / Depth Pro 2、Depth Anything V2）+ 人像主体分割，为任意普通 HDR/SDR 照片合成符合 Apple 规范的 `disparity` 辅助图与人像遮罩，使其在 Apple「照片」中获得自然、无明显边缘破绽的景深与对焦点编辑体验。

## 2. 已有基础与证据

- 容器写入侧已成熟：本仓库已完整打通 Apple `urn:com:apple:photo:2018:aux:portraiteffectsmatte`、`urn:com:apple:photo:2018:aux:depth`（`disparity`）、`XMP` `DepthData` 元数据（焦距、视差范围、人像渲染版本）与真机回读校验（[portrait.rs](../../../xdremux/rust/src/portrait.rs)）。
- 上游动向：上游已有开放 PR #102 探索 Depth Pro 2 的 CoreML 适配器，可重点关注其深度值 → Apple `disparity`（`1/depth`）标定、焦平面估算与元数据拟合方案。

## 3. 分步研究计划

### Step 1：上游 PR #102 与开源模型盘点
1. 审阅上游 PR #102 的设计文档、模型许可证（Apple Depth Pro 权重协议是否允许商业/开源再分发，或仅允许用户自行下载）、输入分辨率与输出标定方法。
2. 对比 3 个候选模型在「人物发丝边缘平滑度、背景深度单调性、推理耗时、显存/内存占用」上的表现：
   - **Apple Depth Pro / Depth Pro 2**（Metric depth，直接输出焦距与绝对深度，最贴近 Apple 视差物理定义，但模型体积较大）；
   - **Depth Anything V2 Small / Base**（轻量，适合移动端/CPU，但输出相对深度，需要线性标定到合法 disparity 范围）；
   - **iOS/macOS 原生辅助**：Vision 人物遮罩（`VNGeneratePersonSegmentationRequest`）用于精修前景发丝边界。

### Step 2：Depth → Apple `disparity` 映射与焦点元数据标定
1. 用 5 张真实样本（半身人像、双人前后景、戴眼镜/宠物、逆光发丝、静物特写），把模型输出的深度图映射为 8-bit/16-bit 单色 HEVC `disparity` 项，复用现有 `portrait.rs` 写入管线。
2. 重点测试关键元数据对 Apple「照片」虚化渲染的影响：`fNumber`、`focalLength`、聚焦区域（自动取主体中心深度或显著性峰值）、`depthDataVersion` 与 `portraitEffectsMatte` 是否必须配对提供。

### Step 3：Apple「照片」真机盲测验收
- 在 macOS 27 与 iPhone 真机「照片」中打开生成结果，逐项验证：
  - 是否自动出现「人像」编辑标签；
  - 拖动光圈（f/1.4 – f/16）时前景人物边缘（发丝、眼镜、肩部）是否自然过渡、无明显光晕断层；
  - 点击前后景不同位置切换焦点时，虚实切换是否符合真实物理景深顺序；
  - 叠加 HDR 增益映射与 Styles 2/3 时，三套可编辑图是否共存且保存不丢失。

## 4. Go / No-Go 退出标准

- **Go**：① 推理耗时（macOS Apple Silicon < 2s，可选 ONNX/CoreML 按需下载模型包）；② 5 组样本在 iPhone「照片」中均能开启人像编辑、前后景焦点切换正确、发丝边缘无严重伪影；③ 许可证清晰合规。
- **No-Go / 暂缓**：若相对深度模型在前后景交错处频繁出现虚化错层、或 Depth Pro 体积/内存过高无法在消费级设备稳定运行，则先停留在 macOS 实验插件形态或继续观望上游 #102 收敛。

## 5. 分支与交付物

- 所有原型与标定脚本仅放在 `research/monocular-depth-portrait` 分支（模型权重严禁入 Git）。
- 交付 `docs/research/monocular-depth-portrait-YYYYMMDD.md`（模型横评表、disparity 标定公式、Photos 真机对比图与结论）。
