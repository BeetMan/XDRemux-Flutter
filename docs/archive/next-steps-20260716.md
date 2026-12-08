# XDRemux 下一步规划

> 历史文档，勿当现状。归档日期：2026-12-08；原始写作日期与适用范围见正文。

## Phase A — 落地整理（今天，~1h）

**A1. .gitignore 补充**
- 加 `example/rust_output/`、`example/swift_output/`、`*.heic`（已有）、`target/`（已有）

**A2. README 更新**
- 在 `README.md` 加 "验证状态" 一节，列出 Tier 1–4 通过结果
- 节选 `Tier 1+2 14/14 pass`、`Tier 3 100% 结构匹配`、`Tier 4 增益图可解码 + SDR base bit-exact`
- 附一段怎么跑 driver：`python3 tests/conformance/driver.py --sample-dir <dir> --out-report report.md`

**A3. CI workflow**
- 新建 `.github/workflows/conformance.yml`
- 每次 push 到 `main` 时：`cargo build --workspace`, `cargo test -p xdremux-core`, `python3 tests/conformance/driver.py --sample-dir <fixtures> --skip-convert`
- 样本使用外部 URL（不提交）。首次只跑 inspect（不需要 ffmpeg）。

---

## Phase B — 完整一致性 100%（本周末，~2h）

**B1. 修复 ipco 数量差异（Rust 15 vs Swift 14）**
- Rust 多写 2 个 `clli` box（Apple 不需要，移除或改 non-essential）
- 或者确认 clli 无害但保留，在 compare-dump 里标记为已知差异

**B2. 修复 iref 数量差异（Rust 7 vs Swift 6）**
- Rust 多写一对 `cdsc`（Exif→primary standalone + Exif→tmap merged），Swift 只写合并版
- 统一为 Swift 一行 `cdsc from=10049 to=[10048, 10063]`
- 同时删除 standalone `cdsc 10049 -> [10048]`

**B3. 跑完整 driver，记录黄金快照**
- 跑 `python3 tests/conformance/driver.py --sample-dir ../example --out-report docs/design/conformance_v1.md`
- 如果 Tier 3 还有 diff，记录为 "已知差异，不影响功能"，加入 `tests/conformance/exemptions.toml`
- 后续 PR 如果有新的 diff 就自动标记出来

---

## Phase C — 样本扩展（本周，~1d）

**C1. 准备样本集**
- 从 OPPO/OnePlus/realme 不同机型收集 8-10 个 ProXDR HEIC
- 覆盖 UHDR、LHDR（x6/x7 family），不同分辨率和 aspect ratio

**C2. 写 manifest**
- 新建 `fixtures/samples.toml`：
  ```toml
  [[samples]]
  id = "55054"
  file = "IMG20260707155054.heic"
  source_device = "OPPO Find X7"
  format_family = "UHDR"
  expected_edr_scale = 4.926
  sha256 = "..."

  [[samples]]
  id = "121521"
  ...
  ```

**C3. 跑全量 driver，生成报告**

---

## Phase D — Flutter 集成（2–3d）

**D1. FFI 适配**
- `apps/flutter/lib/ffi/xdremux_ffi.dart` 已有基本绑定
- 补充 `xdremux_inspect` 的返回值序列化（现在返回值是 C struct，需要转 Dart 对象）
- 把 `xdremux_convert` 的 `ConvertConfig.oppo_compat` 暴露为 Dart 参数

**D2. 简易 UI**
- 选图 → 调用 `xdremux_inspect` → 显示：mode / family / edr_scale / gainMapMax
- 转换按钮 → 调用 `xdremux_convert` → 显示结果
- 加 `verify_iso_gain_map` 按钮，用平台的 native API（iOS: ImageIO，Android: MediaExtractor）

**D3. 跨平台编译**
- Android: `cargo build --target aarch64-linux-android` → `.so`
- iOS: `cargo build --target aarch64-apple-ios` → `.a`（staticlib）
- 把 target-specific 的 .dylib/.so/.a 放进 Flutter 的 `ios/` / `android/` 对应位置

---

## Phase E — 人眼验证 & Tier 5（1d）

**E1. macOS Preview 验证**
- 把 `example/rust_output/` 的所有文件用 Preview 打开
- 检查：是否显示 HDR badge？在 XDR 显示器上亮度是否明显高于 SDR？
- 截图记录

**E2. iOS 实拍验证**
- AirDrop 到 iPhone → Photos.app 打开
- 检查：是否显示 HDR？左右滑动对比原图 vs 转换图
- 屏幕亮度是否自动提升（典型的 HDR 照片行为）

---

## Phase F — 性能 & 文档（1d，可选）

**F1. 转换耗时基准**
- 给 `xdremux-conformance` 加 `--bench` 模式：3 次 warmup + 10 次计时
- 对比 Rust x265 vs Python pillow-heif passthrough vs Swift ImageIO
- 出 Markdown 表格

**F2. 文档补全**
- `README.md` 加 Flutter 接入指南
- `docs/design/` 加 ISOBMFF 写入决策记录（为什么 62B vs 142B tmap、为什么 auxl 放在 gain grid 等）
