# U1 · 修复损坏的实况包被当作完成结果

[1.5 同步计划](README.md) · [#195](https://github.com/BeetMan/XDRemux-Flutter/pull/195) 已修复恢复和交付前的校验。[实况包验收](../../validation/v1.5.0-u1-pvt.md)

**验收目标**　当一组 HEIC 与 MOV 仍然匹配，但 `metadata.plist` 已损坏时，队列不得把这个包作为有效成品跳过或恢复为成功。能重新转换的任务保留输入和设置，已有文件须经用户确认才可替换。

## 修复前的复现条件

使用 `test-media/p0-2-verify/out/IMG_3715_iso.pvt` 的临时副本，保留 HEIC 与 MOV，逐次替换 plist，调用 `xdremux_live_photo_bundle_valid`。实测使用 `28133a05` 的 macOS 核心。

| metadata.plist | 修复前 | 修复后 |
|---|---:|---:|
| 原始 XML，版本为字符串 1 | 1 | 1 |
| 版本键的 `</key>` 后截断 | 1 | 0 |
| 版本字符串改为 2 | 1 | 0 |
| 无版本键 | 0 | 0 |

上游 [#131](https://github.com/21Z121Z1/XDRemux/pull/131) 将既有规则交给 LibLivePhoto。参照其[正负例](https://github.com/21Z121Z1/XDRemux/blob/7ede8c74/crates/xdremux-runtime/src/live_photo_package.rs#L289)实现本项目的 XML 版本 1 契约。

## 实现顺序

1. 在 `xdremux/rust/src/live_photo_bundle.rs` 为 `read_bundle` 加入上述复现。先用项目写出的 plist，再用真实 Apple 包验证 XML 声明、DOCTYPE、空白及其他合法键。保留已有目录成员、文件名、配对标识和隐藏文件规则。
2. 用已有 `quick-xml` 读完一个完整 XML plist。只认根字典里唯一的 `PFVideoComplementMetadataVersionKey` 和对应的 `<string>1</string>`。嵌套键、注释中的同名文本、错误类型、重复版本键、截断和多个拼接文档均拒绝。保持写出的 plist 字节与有效配对文件不变。
3. 保持原有 C 接口和调用方式。沿 Flutter `main.dart` 的旧队列恢复、跳过已有、`services/output_export_service.dart` 的分享与图库保存追踪实际路径。已做整包校验的直接复用。仅检查存在性且会交付整个包的入口，改为在交付前调用现有校验。核对 SwiftUI、ArkUI 导入或分享 PVT 的实际入口，区分整包和仅导出有效静帧的行为。
4. 拒绝损坏包应提示可重新转换。禁止自动修补用户目录。保持松散实况、拆分文件和单个 `_MP.jpg` 原有行为。

## 交付证据

- Rust 定向运行 `cargo test --locked -p xdremux-core --lib live_photo_bundle`。有效包、现有错误文件数、配对错位及新增版本负例均须符合预期。
- 用修复后本机库重跑上表。在 `apps/flutter` 执行 `flutter test --no-pub test/live_photo_bundle_test.dart test/queue_live_photo_test.dart test/output_export_test.dart`，至少一次经实际 FFI 验证，记录跳过项。覆盖恢复、再次运行、用户取消替换、共享目录中同名其他任务。
- 交付对应提交和 `docs/validation/v1.5.0-u1-pvt.md`。给出损坏包触发的状态、原目录保持不变的证据及正常包导出结果。
