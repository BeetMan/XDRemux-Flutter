# 长期研究立项与多分支统筹索引（v0.5.x+）

> 建立日期：2026-12-13；基线：`dev/0.5.0 @ cf76e3b4`（待 `v0.5.0` 合入 `main` 后，新开研究分支统一以 `main` 为基线）。
> 本目录存放**可独立委派给不同会话 / Agent 的长期研究立项文档**。每份文档自包含问题定义、仓库已有证据、上游对照、分步实验方案与 Go/No-Go 退出标准。

---

## 1. 多分支与 Worktree 统筹规范（所有研究项共同遵守）

1. **严禁直接在 `main` 或 `dev/0.5.0` 上提交研究代码**
   - 所有验证代码、探针、实验依赖、临时模型胶水**必须**在独立研究分支上开发，命名统一为 `research/<slug>`。
   - 多 Agent 并行时，强烈建议各自用 `git worktree add` 切出独立目录（放在 `/Volumes/MacData/XDRemux/wt-<slug>`），避免互相踩踏构建缓存与未提交文件：
     ```sh
     cd /Volumes/MacData/XDRemux/XDRemux-Flutter
     git worktree add ../wt-<slug> -b research/<slug> dev/0.5.0
     ```
2. **禁止污染与依赖红线**
   - 未通过 Go/No-Go 门禁前，研究分支不得引入重型第三方运行时（如 ONNX Runtime 静态/动态库、模型权重）到主发布工作流。
   - 模型权重、大体积样本、真机导出的临时媒体文件不得入 Git，统一放在 `/Volumes/MacData/XDRemux/test-media/` 或 `/Volumes/MacData/XDRemux/samples/`。
   - 保持本仓库卫生：不修改根目录 `README.md`（PR #156），不提交 `experiments/`、`xdremux/rust/examples/*.rs` 或意外改写的 `pubspec.lock` / `Podfile.lock`。
3. **结论沉淀与合入方式**
   - 研究结束时，**结论与实测数据**写成带日期的研究报告落盘到 `docs/research/<topic>-YYYYMMDD.md`（标明 `[已实测]` / `[推断]` / `[未验证]`），仅挑结论与干净代码以独立 `feat/` / `fix/` PR 提回主线；原始探索分支验证完即可归档或删除 worktree。
   - 若上游（`21Z121Z1/XDRemux`）有对应 PR，优先做「上游 CLI / 样片对照 spike」，确认真机效果后再决定移植、复用还是自研。

---

## 2. 研究项目总览与并行编排建议

| 编号 | 研究项目 | 建议分支 | 建议 Worktree | 主要载体 | 硬件 / 样本依赖 | 可并行组 |
|---|---|---|---|---|---|---|
| [01](01-cross-platform-styles3-texture.md) | 开源跨平台 Styles 3 纹理推理 | `research/portable-styles3-texture` | `../wt-portable-styles3` | Rust + ONNX / CoreML | macOS 27 原生基线 + iPhone 真机 | A（算法/模型，长周期） |
| [02](02-uhdr-3ch-tmap.md) | OPPO UHDR 强色区三通道 `tmap` 与跨系统兼容 | `research/uhdr-3ch-tmap` | `../wt-uhdr-3ch-tmap` | Rust Core + 探针 | OPPO UHDR 原片 + iPhone / Android / 鸿蒙真机 | B（HDR 核心，短中期） |
| [03](03-harmony-moving-photo.md) | HarmonyOS 原生 `MovingPhoto` 写入研究 | `research/harmony-moving-photo` | `../wt-harmony-moving` | HarmonyOS ArkTS | HarmonyOS 7 真机（Pura X） | C（鸿蒙平台，独立） |
| [04](04-apple-live-photo-styles3-mov.md) | Apple 实况 `.mov` 的 Styles 3 伴随轨逆向 | `research/live-photo-styles3-mov` | `../wt-live-styles3-mov` | Rust Core + 样本分析 | iPhone 18 Pro GM 实拍 Styles 3 实况 | B（Apple 格式，独立） |
| [05](05-monocular-depth-apple-portrait.md) | 单目深度估计补齐 Apple 人像数据 | `research/monocular-depth-portrait` | `../wt-monocular-depth` | Rust / CoreML / ONNX | 普通人像照 + iPhone 真机 Photos 验收 | A（算法/模型，长周期） |
| [06](06-cross-platform-hw-hevc.md) | 全平台硬件 HEVC 与 10-bit / 4:4:4 编码矩阵 | `research/hw-hevc-matrix` | 复用/迁移 `../wt-harmony-native` 探针 | Rust + OHOS / Android / Apple | Pura X + Find X8 Ultra + Apple Silicon | C（性能/编码，独立） |
| [07](07-cross-platform-hdr-regression-lab.md) | 跨系统真机 HDR 回归实验室（含 ColorOS HEIC 动图 HDR） | `research/hdr-regression-lab` | `../wt-hdr-lab` | Python + Rust + 探针脚本 | ADB 设备 + macOS + 可选鸿蒙设备 | B（质量基建，高复用） |

> 暂不立项项说明：相机 10-bit PQ/HLG 单层转双层、vivo/三星等厂商扩展因目前缺乏真机/原片条件暂缓；独立无头 CLI / NAS 集成更偏向[上游项目](https://github.com/21Z121Z1/XDRemux)（v1.5 收敛方向），本分叉按需跟进即可。

---

## 3. 推荐推进节奏

- **第一批（低门槛、见效快，可立即并行 2–3 个 Agent）**：`02`（三通道 `tmap`）、`07`（跨系统 HDR 回归实验室 + 顺手查 ColorOS HEIC 动图 HDR）、`03`（鸿蒙原生 `MovingPhoto`）。
- **第二批（依赖特定样本或整理旧 WIP）**：`04`（补采 iPhone 18 Pro GM Styles 3 实况样本后开工）、`06`（先把 `wt-harmony-native` 里未提交的 `hevc_probe` 迁移到 `research/hw-hevc-matrix` 再上 Pura X 跑数）。
- **第三批（长周期模型与上游跟进）**：`01`（先做上游 #121 portable inference spike）、`05`（跟进上游 #102 Depth Pro 2 实测对比）。
