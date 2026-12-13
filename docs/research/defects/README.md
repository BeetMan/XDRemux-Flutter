# 缺陷单（研究分支产出）

跨系统 HDR 回归实验室（研究 07）在实测中暴露、但**不属于实验室本身**的问题，单独立单，便于在
`dev/0.5.0` 上定位修复。每张单都写明「已实测 / 推断 / 未验证」，不要在验证完「待验证」清单前改代码。

| 单号 | 标题 | 状态 |
| --- | --- | --- |
| [20261213-lhdr-apple-gainmap-pixi-hvcc.md](20261213-lhdr-apple-gainmap-pixi-hvcc.md) | LHDR 源 Apple 模式产物 `pixi` 声明 3 通道、增益图 `hvcC` 却是单色（有意为之，需产品决策） | 待决策 |
| [20261213-uhdr-landscape-gainmap-misalignment.md](20261213-uhdr-landscape-gainmap-misalignment.md) | UHDR 横构图样本导出的增益图与主图错位（P0-1 像素阶段新发现） | 已定位关闭（无几何错位） |
