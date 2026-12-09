# 原生 Apple macOS Intel（x86_64）支持计划

> 日期：2026-12-08。状态：spike 已能在 Apple Silicon 上交叉编译 x86_64 macOS App；**还没有 Intel 真机运行验收**。本文只覆盖原生 SwiftUI 版，不覆盖 Flutter macOS 版。

## 目标与边界

- 第一阶段：GitHub Release 单独的 experimental Intel DMG，不进 TestFlight / App Store。
- 默认文件名：`XDRemux-Apple-macOS-x86_64-<version>.dmg`；现有 arm64 DMG 文件名不变。
- iOS 仍只支持 arm64；macOS x86_64 只影响 Mac 包。
- Flutter macOS 版后置，不与本阶段混合排查。

## 已完成的构建 spike（已实测，Apple Silicon 交叉编译，未运行）

- `XDREMUX_APPLE_SLICES=macos XDREMUX_APPLE_ARCHS='arm64 x86_64' XDREMUX_APPLE_HEVC=vt` 可生成 universal macOS core slice。
- `XDREMUX_APPLE_SLICES=macos XDREMUX_APPLE_ARCHS=x86_64 XDREMUX_APPLE_HEVC=vt+x265` 可生成 x86_64 macOS core slice，含 VideoToolbox 与 x265。
- `XDREMUX_TRANSFER_SLICES=macos XDREMUX_TRANSFER_MACOS_ARCHS=x86_64` 可生成 x86_64 transfer framework。
- `xcodebuild -destination 'platform=macOS,arch=x86_64' -configuration Release CODE_SIGNING_ALLOWED=NO build` 成功，产物 `XDRemux` 为 x86_64。

这些结果只证明可编译、可链接，不证明 Intel Mac 上能运行或 VideoToolbox 可用。

## WSM 环境 smoke（已实测，2026-12-08；不是 Intel Mac 真机）

测试环境为 WSM，具体实现/虚拟化边界待补；不能据此推断真实 Intel Mac 硬件能力，尤其不能把 VideoToolbox 结果当作硬件验收。

| 项目 | 结果 |
|---|---|
| App 启动 | OK |
| 导入 | OK |
| 静帧转换 | OK |
| Live Photo | 未测 |
| VideoToolbox | OK |
| x265 | OK |
| 保存输出 | OK |

结论：x86_64 experimental DMG 在 WSM 中已完成首次功能 smoke。下一阶段仍需 Intel Mac 真机验证启动、VideoToolbox、x265、Live Photo、照片保存与性能；在此之前发布只能标 experimental。

## 脚本接口

- `xdremux/rust/build_apple.sh`：已有 `XDREMUX_APPLE_ARCHS`，支持 `arm64`、`x86_64` 或 `arm64 x86_64`；新增 `XDREMUX_APPLE_SIM_ARCHS`（默认沿用 `XDREMUX_APPLE_ARCHS`）单独控制 `ios-sim` slice。
- `tools/apple/build_transfer_xcframework.sh`：`XDREMUX_TRANSFER_MACOS_ARCHS` 控制 macOS slice 架构（模拟器 slice 始终 arm64）。
- `tools/apple/package_release.sh`：`XDREMUX_MACOS_ARCH=arm64` 保持现有行为；`XDREMUX_MACOS_ARCH=x86_64` 构建 Intel macOS DMG，iOS 仍按 arm64 打包。

## 打包脚本的两个架构耦合（已修复，2026-12-09）

PR #154 的 Devin Review 指出两处会互相踩踏的问题，均已修复：

1. **默认输出目录按架构隔离**。原来两次运行都写 `apps/apple/build/release/<version>/` 并在开头 `rm -rf`，先 arm64 后 x86_64 会删掉 Apple Silicon 的 DMG、校验和与 `BUILD_RECORD.txt`。现在 x86_64 默认写 `<version>-x86_64/`，`XDREMUX_RELEASE_OUT` 仍是显式覆盖。默认目录由 `tools/apple/release_paths.sh` 的 `release_out_dir()` 决定，`tools/apple/test_package_release.py` 覆盖「arm64 保持旧目录 / 其他架构独立目录 / 两者不共用路径」。
2. **模拟器 slice 固定 arm64**。原来 `XDREMUX_APPLE_ARCHS=x86_64` 会同时作用于 `ios-sim`，core 只剩 `ios-x86_64-simulator`，而 transfer 仍是 `ios-arm64-simulator`、app 的模拟器 target 又排除 x86_64，于是 Intel 打包后模拟器构建失效；未签名设备包不选模拟器 slice，发版流程发现不了。现在打包固定传 `XDREMUX_APPLE_SIM_ARCHS=arm64`，并在打包脚本里把 `ios-arm64-simulator` 加入两个 xcframework 的 slice 校验。

验证（已实测，2026-12-09，Apple Silicon，仅 `ios-sim` slice、VideoToolbox 内核，输出到临时目录）：

| 调用 | 产物 slice |
|---|---|
| `XDREMUX_APPLE_ARCHS=x86_64 XDREMUX_APPLE_SIM_ARCHS=arm64` | `ios-arm64-simulator`（`lipo -info` 为 arm64） |
| 默认（`XDREMUX_APPLE_ARCHS=arm64`，不传覆盖） | `ios-arm64-simulator`（CI 路径不回归） |
| `XDREMUX_APPLE_ARCHS=x86_64`，不传覆盖 | `ios-x86_64-simulator`（复现原问题） |

`python3 -m unittest tools.apple.test_package_release` 13 项通过；`shellcheck` 对三个脚本只报改动前就存在的 SC2337 / SC1091。尚未验证：完整 `XDREMUX_MACOS_ARCH=x86_64` 打包（vt+x265 内核 + xcodebuild + DMG），因此「顺序打两个架构后两份产物都在」目前只由 `release_out_dir()` 的单元测试保证，没有端到端跑过。

## Intel Mac 验收清单

在 Intel Mac 上至少记录型号、CPU、macOS、Xcode/CLT 版本，然后执行：

1. `xdremux --version`、`xdremux capabilities --json`。
2. 损坏随机文件 `inspect` 必须失败。
3. OPPO LHDR 静帧样本转换并 `verify`。
4. OPPO UHDR 静帧样本转换并 `verify`。
5. Live Photo 样本转换，检查 HEIC/MOV pair 与输出可解码。
6. 分别跑 VideoToolbox 与 x265 路径，记录耗时、失败信息、输出大小。
7. App 启动、导入、转换、预览、保存到文件/照片。
8. 若 VideoToolbox 不可用或质量/性能不可接受，x86_64 GitHub 包默认使用 x265，并把限制写入 release notes。

## CI 策略

- 日常 CI 只做交叉编译与 `lipo` 架构检查，不把编译成功写成 Intel 验收。
- Intel 真机验收先手工执行；只有稳定后再考虑 self-hosted runner。
- 未通过 Intel 真机清单前，发布资产必须标 experimental。

## 后续再决定

- 是否改为 universal DMG；当前倾向单独 x86_64 DMG，避免增大 arm64 用户下载体积。
- 是否把 Flutter macOS 版也扩展到 x86_64；需要另评 Rust dylib、transfer core、Flutter 产物和 DMG 链路。
