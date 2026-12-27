# U2 · OPPO 原片人像与焦点

[1.5 同步计划](README.md) · [#199](https://github.com/BeetMan/XDRemux-Flutter/pull/199) 已接入实拍人像与水印回写。[焦点与视差验收](../../validation/v1.5.0-u2-focus.md)

**用户结果**　符合条件的 OPPO 原片转出可在 Apple「照片」调整光圈与焦点的人像。保留实拍对焦位置，前后景顺序正确。相册二次编辑成品若缺失必要资源，开启人像时提示无法转换，关闭人像后仍可走适用的普通 HDR 路径。

## 基线

对照上游 [#125](https://github.com/21Z121Z1/XDRemux/pull/125) 和 [portable_portrait.rs](https://github.com/21Z121Z1/XDRemux/blob/7ede8c74/crates/xdremux-runtime/src/portable_portrait.rs)。其 `portrait-oppo` 显式 portable 路径使用原始未虚化主图、实拍视差、焦点和可用源蒙版，单文件写新目标，运行时无需推理模型。上游批处理限制只用于对照命令。本项目继续支持合格输入的单张和批量混合。

本项目 `xdremux/rust/src/portrait.rs` 已区分前后摄。先定位 `parse_depth`、`parse_front_depth`、`parse_rear_depth`、`orient_focus`，再对照 `portrait_depth.rs`、`portrait_graft.rs`、`semantic_mattes.rs` 的标定、方向与辅助图关联。优先找出用户能看见的差异。

## U2a · 同图对照

| 素材 | 核对项 |
|---|---|
| 上游 `fixtures/proxdr/oppo/find-x9-ultra/uhdr-portrait-02.heic` | 用相同输入比较主图来源、增益映射、视差范围、对焦区域和实际可用的蒙版 |
| Find X8 Ultra `IMG20261210151558.heic` 与 `IMG_20261210_151426.jpg` | 两个独立样本。复用[既有准入结论](../../validation/v0.4.9-oppo-portrait-reedit-20261212.md)，验证编辑成品拒绝原因和关闭人像后的重试 |
| 前摄镜像、横竖构图、人物偏离中心、前后两人 | 在显示坐标点选眼部与背景，再回到存储坐标核对取值，检查镜像、方向与裁切只应用一次 |
| 华为人像、普通 SDR、缺失或截断的深度资源 | 已支持华为路径无退化，缺真实景深时不自动切换到 U3 |

在固定上游提交的 CLI 上运行 `xdremux convert input.heic --apple portrait-oppo --inference-backend portable -o reference.heic`。输出到新目录。保留本项目基线、上游、候选三份成品，报告各自接受或拒绝的依据。若某项已经一致，提交对应回归即可。

## U2b · 修复与接入

1. 对实拍深度核对远近方向、单位、量化参数及有效区域。让焦点标记和视差采样使用同一变换。若上游和本项目标定不同，用实拍前后景与系统渲染决定取舍。
2. 分开验证「仅有源蒙版」与「完整语义蒙版」。检查人像、发丝与其他语义在头发、眼镜、肩部的效果。保留现有完整输出要求。只有原始资源确实支持且系统能编辑时才采用精简组合。
3. 在共享规划和执行里给出相同原因。验证开关人像、改变风格、切换输出、重新规划和重启。拒绝项释放同名输出占用，其他可转换项继续执行。保留用户原片和原有成功结果。

## 验收

运行 `cargo test --locked -p xdremux-core --lib portrait` 和 Flutter `test/oppo_portrait_queue_test.dart`，补前摄镜像、偏心焦点、资源残缺及同名输出用例。macOS 与 iPhone「照片」实测调整光圈、切换焦点、保存、关闭再打开。检查 HDR 和已有摄影风格能否继续编辑。至少一份非 Apple 平台生成的成品转到 iPhone 验证。

输出 `docs/validation/v1.5.0-u2-portrait.md`，附对照图、焦点坐标和不同平台的结论。将可复用的视差、焦点与方向预期交给 U3。
