# 发版流程

> 触发：推送与 `apps/flutter/pubspec.yaml` 包版本匹配的 `vX.Y.Z`、`vX.Y.Z-pre.N` 或 `vX.Y.Z-rc.N` tag 到 GitHub -> `release.yml` 先统一解析版本，再构建五个平台产物并创建 Release 草稿（`draft: true`）；Flutter 鸿蒙另行本地构建并补传附件，全部核对后由维护者在 GitHub 手动点击 Publish 正式公开。
> **tag 与 Release 文案由维护者掌控**：CI 只负责构建和创建草稿，不覆盖手写文案，也不直接公开更新 `/releases/latest`。`workflow_dispatch` 即使手动选择某个 tag，也只做构建预检，绝不创建 Release。

## 1. 三个客户端的发布顺序

1. 冻结同一个已验收的 main 提交。Flutter、SwiftUI 和 ArkUI 的版本号统一为 1.5.0，各应用的构建号独立递增。发布前核对已分发包和 TestFlight 最高构建号。包名、应用标识和发布证书沿用各自上一版。
2. 在该提交上执行第 3.1 节的手动全平台预检。各端实测覆盖升级与恢复，核对实际包内版本、扩展版本、内核版本和附件名称。
3. 经维护者确认后，分别准备下表中的三个发行页。Flutter 标签触发五端构建，七项云端附件全部通过清单检查后再补传 Flutter HAP。Apple 和 ArkUI 附件分别在本机制作。三个标签都指向冻结提交。
4. 核对签名、发行页说明与附件。公开原生版时保留 Flutter 的 Latest 标记。等三个下载页的附件都可用，再上线官网链接。

| 标签 | 构建号 | 安装包来源 | 更新说明 |
| --- | --- | --- | --- |
| `v1.5.0` | 43 | 五端 Release 工作流及第 3.5 节的 Flutter HAP | [Flutter](../../tools/installer/RELEASE_NOTES_v1.5.0.md) |
| `apple-v1.5.0` | 16 | [SwiftUI 打包指南](../../apps/apple/README.md#release)，核对主应用和分享扩展 | [SwiftUI](../../tools/installer/RELEASE_NOTES_apple-v1.5.0.md) |
| `harmony-v1.5.0` | 1050000 | [ArkUI 构建与检查](../../apps/harmony/BUILDING.md)，附件名为 `XDRemux-HarmonyOS-Native-1.5.0-unsigned.hap` | [ArkUI](../../apps/harmony/RELEASE_NOTES_v1.5.0.md) |

Android 正式包沿用 `io.github.beetman.xdremux` 和已登记的 Release 证书。日常发版使用 Release 工作流中的签名配置。

### Flutter 标签

1. `apps/flutter/pubspec.yaml` 版本号更新。CI 统一从 pubspec 读取包内版本和构建号：名称必须是三段数字，构建号必须是正整数。主包与 `pubspec.ohos.yaml` 均为 `1.5.0+43`。
2. 同步 `xdremux/rust/Cargo.toml` 中的核心版本、工作区根目录的 `Cargo.lock` 和 Windows 安装器默认版本。
3. `tools/installer/RELEASE_NOTES_v<版本>.md` 手写发布说明
4. 检查发版检查单：**本轮改动涉及的 docs/ 页面是否更新**
5. 提交 -> 打 tag -> 推送 tag：

```bash
git tag vX.Y.Z
git push origin vX.Y.Z
```

tag 去掉开头的 `v` 和可选 `-pre.N` / `-rc.N` 后缀后，必须等于 pubspec 的包内版本。版本不同、格式畸形或 pubspec 缺少有效构建号时，`version` job 会在任何平台编译前失败，打包 job 与 `publish` 都不会启动。

## 2. 产物命名（CI 强制约定）

正式 tag 推送（`<tag>` 不含开头的 `v`，但保留 pre-release 后缀，如 `0.3.0-pre.1`）：

```
XDRemux-Windows-<tag>-Setup.exe          (x64)
XDRemux-Android-<tag>.apk
XDRemux-iOS-<tag>-unsigned.ipa
XDRemux-macOS-<tag>.dmg
XDRemux-Linux-<tag>-x64.AppImage
XDRemux-Linux-<tag>-x64.tar.gz
XDRemux-Linux-<tag>-x64.sha256
XDRemux-HarmonyOS-<tag>-unsigned.hap     （本地构建，见 §3.5）
```

资产名由各平台 `TAG_VERSION` / Linux `version` 输入拼接，改名需同时改 `release.yml` 的 path 声明。Windows ARM64 不是正式 Release 资产；实验安装器见 §3.2。

手动预检只构建、不发布，并保留平台历史 CI 命名（即使手动选择的 ref 是 tag）：

| 平台 | 手动预检资产版本 |
|---|---|
| Windows x64 | `ci-<workflow run id>` |
| Android / macOS / iOS | `ci-<短提交号>` |
| Linux | pubspec 包内版本 |

## 3. CI job 概览

| Job | Runner | 产物 / 作用 |
|---|---|---|
| version | ubuntu-latest | 读取 pubspec 与事件/full ref，输出包内版本、构建号及各平台资产版本；tag 校验失败在这里结束 |
| Windows installer | windows-2022 | x64 Setup.exe（x265 缓存 + NASM） |
| Android | ubuntu-latest | APK（SDK 36 / build-tools 36.0.0） |
| macOS | macos-latest | DMG（`v0.4.7` 之后产物包内应用改为 `XDRemux Flutter.app`，附「隐私与安全性」`.inetloc` 快捷入口，资产文件名仍为 `XDRemux-macOS-*.dmg`） |
| iOS | xcode-27，显式选 Xcode 27.2 | unsigned IPA（自 `v0.4.8` 起桌面显示名为 `XDRemux Flutter`，保留包名 `io.github.beetman.xdremux`；编译前验证 Duo API，打包前校验所有 Dart FFI 符号） |
| Linux | ubuntu-22.04（复用 linux.yml） | x64 AppImage / tar.gz / sha256（预览） |
| publish | ubuntu-latest | 汇总挂载到草稿 Release（`draft: true`，`needs` 为五个正式构建 job） |

macOS / iOS 已纳入 CI；Windows ARM64 移到独立的 `windows-arm64.yml` 手动实验 workflow，不出现在正式 Release 的 needs、上传清单或下载承诺中。x265 在 ARM64 实验里按 runner 实际 VS 版本选择 CMake 生成器。

两个 macOS DMG（CI 的 Flutter 版、本机 `package_release.sh` 的原生版）的安装窗口都由 `tools/apple/dmg/make_dmg.sh` 生成：app → Applications 拖拽布局、浅色网格背景，图标名字底下有中灰底（Finder 的标签颜色随系统外观变，纯浅或纯深的底都会让其中一种外观看不清），许可证文件和「隐私与安全性」快捷入口排在窗口底部，快捷入口带“系统设置”图标（打包时从本机系统取，仓库不存 Apple 素材）。布局由 dmgbuild 直接写 `.DS_Store`，需要 Python ≥ 3.11（CI 固定 3.12；本机首次运行会装到 `~/.cache/xdremux/dmgbuild-venv`）。装不上时 CI 和 `package_release.sh` 都直接失败（两者都设 `XDREMUX_DMG_STRICT=1`），不会签一张没有布局的镜像。改窗口尺寸或图标位置要同时改 `settings.py` 与 `gen_background.swift`，再用 `swift tools/apple/dmg/gen_background.swift` 重新生成背景。

`publish` 只在 `github.event_name == 'push'` 且 ref 以 `refs/tags/v` 开头时评估发布，并要求 **windows / android / macos / ios / linux 全部成功**；`always()` 只用于让条件能看到依赖结果，逐项 `success` 检查会显式排除失败、跳过和取消。job 内还额外校验各类产物文件已落地，缺任何一个都不创建 Release 草稿。如果 macOS/iOS 因托管 runner 容量被取消，tag 会存在但没有 Release 草稿：先重跑失败 job，再 `Re-run all jobs`（被 `needs` 跳过的 publish 不会被“重跑失败 job”带走）。Release 草稿生成后不会立刻出现在 `/releases/latest`，方便先补传鸿蒙 HAP 并验包再公开。

### 3.1 只构建的发版预检

在实际准备分支上运行 `release.yml` 的 `workflow_dispatch`：

```bash
gh workflow run release.yml -R BeetMan/XDRemux-Flutter --ref <branch-or-tag> -f platforms=all
# 或定向重跑：-f platforms=ios / -f platforms=android
```

`platforms=all` 构建五平台；`platforms=ios` / `android` 只构建所选平台，其余平台与 `publish` 跳过。手动运行即使选择 `v*` tag 也只使用 §2 的 CI 资产名，不按 tag 发布；不要为了预检创建真实 `v*` 标签。

Android 仅交付 ARM64。`defaultConfig.ndk` 先清空 Flutter 自动填充的 ABI，再设置 arm64-v8a，CI 显式 `--target-platform android-arm64`。`tools/android/verify_apk.py` 在上传前检查 APK CRC、实际 ABI、必需的 Flutter/AOT/Rust/C++ 库以及每份库的 ELF 架构，不能只看 Gradle 配置或构建成功。

iOS 使用 `xcode-27` runner，并显式设置 `DEVELOPER_DIR=/Applications/Xcode_27.2.app/Contents/Developer`；镜像清单里有该 Xcode，但默认选择不保证为 27.2，不能只换 runner 名字。`tools/apple/check_ios_sdk.sh` 校验 iPhoneOS SDK >= 27.1，并实际 typecheck `verticalBarEdge` / leading / trailing。应用最低部署目标仍为 iOS 15.0。若 runner 排队或缺少该 Xcode，停止该平台预检，使用装有新 SDK 的 Mac 完成归档，不删除 Duo 代码、不用旧 SDK 伪造成功。

Linux 使用 `workflow_call` 复用构建。Release 调用时显式传入统一解析出的包内版本、构建号和资产版本；Linux workflow 不再从当前 ref 推断 tag，因此手动选择 tag 也不会把预检误当发布。独立 Linux 手动上传 job 不会在 Release 调用时执行；统一附件由 `publish` 汇总上传。Flutter OHOS 仍需 §3.5 的本地出包，CI 的 OHOS Rust smoke 不等于 HAP 验收。

### 3.2 Windows ARM64 实验

`.github/workflows/windows-arm64.yml` 仅支持 `workflow_dispatch`。合入默认分支后按需运行：

```bash
gh workflow run windows-arm64.yml -R BeetMan/XDRemux-Flutter --ref main
```

实验保留 `windows-11-arm` 原生 runner、显式 ARM64 Flutter SDK、x265 无汇编构建、EXE/DLL PE 架构核验和独立的 `XDRemux-Windows-arm64-<ci-run-id>-Setup.exe` 命名。产物只作为 workflow artifact 供验证，不上传到正式 Release；实验失败不影响 Windows x64、Android、macOS、iOS 或 Linux 的发布门禁。

## 3.5 鸿蒙 hap（本地发布流程）

鸿蒙不进 CI（见 `operations/ci.md` §2.5）。本地发布：

1. `bash xdremux/rust/build_ohos.sh` 构建 Rust 核心，产物拷到 `apps/flutter/ohos/entry/libs/arm64-v8a/`
2. `tools/ohos/build_hap.ps1 -Profile`（**PowerShell**，必须显式使用 profile；无参数是 debug/JIT）；macOS 用 `tools/ohos/build_hap.sh --profile`（需 Rosetta，见 `building.md`）。局域网传输库：macOS 脚本会自动跑 `tools/native/build-transfer.sh ohos` 并检查 hap 里有 `libxdremux_transfer.so`；Windows 需先在 Git Bash 里跑这条命令，否则 `build_hap.ps1` 直接报错。缺这个库时应用会隐藏传输入口，只有纯图片测试包才用 `--no-transfer` / `-NoTransfer` 跳过
3. 取签名构建的 `entry-default-unsigned.hap` 中间产物作为公开包（hap 签名是 zip 块，unsigned 中间产物可直接被侧载工具签名）
4. 手动挂到 Release 资产

侧载规则：Development Profile 只能签 `app.debug: true` 的包——所以发布用 profile 模式（AOT + debug:true）；release 模式包（debug:false）侧载工具全拒。安装方式：DevEco 自动签名构建，或 hap-sign-tool 自备 AGC 证书。

## 4. 历史踩坑（排障索引）

- JVM target 不一致（`compileReleaseJavaWithJavac (11) vs Kotlin (17)`）-> 分插件对齐（`f258f3e`）
- Android API 37 缺失 -> 锁 SDK 36（`27e8094`）
- Windows ARM runner 的 x265 汇编不支持 -> `-DENABLE_ASSEMBLY=OFF`（`d24aecc`）
- 在 ARM64 仍位于 `release.yml` 的历史结构中，publish job 漏 needs windows-arm64 -> pre.2 缺 ARM64 包（`0eb097b` 修）。1.5 起 ARM64 独立成手动实验，不再是 publish needs
- Release 失败但 tag 已推：**先征得维护者同意再移动 tag**（v0.3.0 曾强移到修复提交）
- v0.4.4：托管 macOS arm64 runner 容量不足，iOS job 排队 15 分钟后被判 `The job was not acquired by Runner of type hosted`，而 publish 当时只 gate windows+android，于是 Release 缺 iOS IPA。补救方式：本机用同一 Flutter/Xcode 线 `flutter build ipa --release --no-codesign`，校验 Dart FFI 符号后打包上传到已有 Release；同时给 publish 加上 macOS/iOS 成功门禁与产物校验（见 §3）
- v0.4.4：Windows ARM64 job 用 `architecture: arm64` 请求 Flutter SDK 会在 setup 阶段 4 秒失败（`Unable to determine Flutter version ... architecture: arm64`），说明上游没有该版本的 Windows ARM64 SDK；当时靠 `continue-on-error` 不阻塞发布，1.5 起该实验在独立 workflow 中失败与否均不影响 Release
- Flutter 3.50（AGP 9.3.1）：lint 32.3.1 自带的 intellij-core 调用 JDK 21 才有的 `List.removeLast()`，Android job 在 Temurin 17 上 `lintVitalAnalyzeRelease` 崩溃（`NoSuchMethodError`，预检 run `43480790620`）-> 改用 JDK 21（`58e1613`）。Google 在 AGP 9.3.2 修了这个崩溃；以后若退回 JDK 17，AGP 至少要 9.3.2。

## 5. 发版后验证

1. 下载每个资产：能安装/打开
2. Android 装真机跑一次完整工作流（含水印恢复）
3. 确认 `/releases/latest` 指向 `v1.5.0`，Flutter 0.4.8 提示更新，1.5.0 不重复提示。
4. 在 GitHub Release 页面把预写的说明文案校对一遍
