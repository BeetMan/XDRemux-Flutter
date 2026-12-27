# U7 · CLI、依赖与 CI

[1.5 同步计划](README.md) · [整理](../../validation/v1.5.0-u7a-categorize.md)、[模型检查](../../validation/v1.5.0-b10-portable.md)、[静图 HDR Look](../../validation/v1.5.0-b10-hdr-look.md)、[实况 HDR Look](../../validation/v1.5.0-b11-live-hdr-look.md) 和 [CI 摘要](../../validation/v1.5.0-u7c-ci.md)已接入。

目标是让维护者能用同一组样本对照上游和三个客户端，定位不同结果来自参数、解码库还是转换算法。保留现有 macOS CLI 脚本、应用的 Rust 接口和正式包发布方式。

## U7a · 公共命令与开发工具

参考 [#124](https://github.com/21Z121Z1/XDRemux/pull/124) 和[上游命令说明](https://github.com/21Z121Z1/XDRemux/blob/7ede8c74/docs/cli.md)。先从 `apps/apple/Packages/XDRemuxKit/Sources/xdremux-cli/XDRemuxCLI.swift` 盘点 `convert`、`edit-copy`、`writeback`、`plan`、`inspect`、`classify`、`details`、`verify` 和 `capabilities` 的现有调用方，保留旧参数、输出字段与退出码。

| 上游入口 | 本项目开发任务 | 验收 |
|---|---|---|
| `convert` | 统一单文件与目录输入、目标路径、错误和批量结果。对接 U2–U6 已可用的选项，复用 Rust 规划 | 同一输入对比 CLI、Flutter、SwiftUI、ArkUI 的支持原因和产物。已有脚本无须修改 |
| `hdr-look` | 静图与实况支持保留原观感和逆色调映射。`--motion-format pair\|pvt` 选择配对文件或实况包，`--still-only` 只导出静图 | 对照主图、增益图、HLG 亮度和封面前后帧。核对显示时间、音频、伴随轨道、取消与旧目标保护 |
| `categorize` | 对照当前分类和整理能力，按拍摄模式复制文件，保留配对与目录包 | 源文件不变，相同文件名、同名实况、目录重复执行和冲突均有明细 |
| `models list / verify` | 供 U3 检查已准备模型、运行后端和需要补齐的资源 | 缺模型、错误输入尺寸或缺运行库均能说明原因。普通转换无需模型 |
| 开发诊断 | 新增的轨道剥离、模型实验、基准和样本报告放在开发工具中 | 发布包不夹带研究工具、样片、模型权重和本地路径。已有用户命令照常工作 |

在同一组样片上保存命令、有效参数、预期拒绝原因、输出清单和逐项比较结果。对外只列已实现且通过验收的命令。

## U7b · 依赖与解码回归

参考 [#128](https://github.com/21Z121Z1/XDRemux/pull/128)、[#129](https://github.com/21Z121Z1/XDRemux/pull/129) 和待合并的 [#133](https://github.com/21Z121Z1/XDRemux/pull/133)。

- 在项目和传输库的实际依赖树分别确认 half、sha2、uuid、moxcms、serde、serde_json 与 JPEG 解码库的使用者。仅对确认可删的依赖做精简。保留已有标准库实现和当前协议行为。
- 上游报告更新 zune-jpeg 曾改变 Find X6 Pro LHDR 输出。项目核心当前使用 jpeg-decoder 0.3.2。先用本项目的解码路径建立相同输入的样本对照，无需引入 zune-jpeg。依赖变更与算法提交分开验证。
- 比较 Find X6 Pro LHDR、强色 UHDR、JPEG 品质 95/75、人物纹理、实况静帧与视频。无损路径直接比应保留的资源，有损路径使用 `tools/hdr-lab` 的像素指标。发现差异时单独定位依赖，保留原可用版本直至原因明确。

## U7c · 让 CI 直接指出失败环节

参照 [#130](https://github.com/21Z121Z1/XDRemux/pull/130) 和待合并的 [#132](https://github.com/21Z121Z1/XDRemux/pull/132)。本仓库将 PVT 包格式测试与上游的回放测试分别处理。

1. 盘点 `.github/workflows` 中 PR、主线、手动打包与正式标签的触发规则。选文档、Flutter、Rust 核心、Apple 转换和发布脚本五类改动，给出应执行的作业与当前重复工作。
2. 优先完善错误摘要，显示失败阶段、执行平台、实际提交、退出码或超时。让独立测试继续，失败的构建不得进入发布。分别验证测试断言失败、依赖作业失败和未分配执行器取消。
3. 只减少已证实重复的任务。改 Rust 与 ABI 时保留头文件和跨端消费者检查，改原生代码时保留相应平台检查。完整五端打包、七件清单和手动运行不发布的规则保持不变。
4. 评估上游每周自动修复草案的收益、权限和费用，保留为单独提案。本轮 CI 改动不需要新增 Secret、写仓库权限或自动提交。

交付 `docs/validation/v1.5.0-u7-tooling.md`，列命令变化、依赖差异、典型 PR 的作业对比与实际运行链接。无可移除项时记录保留理由即可。
