# XDRemux 鸿蒙原生版

**已发布版本 0.5.5** · 需要 HarmonyOS 7（API 26）及以上

[下载鸿蒙原生版 0.5.5](https://github.com/BeetMan/XDRemux-Flutter/releases/tag/harmony-v0.5.5) · Flutter 跨平台版：[最新版本](https://github.com/BeetMan/XDRemux-Flutter/releases/latest)

[问题反馈](https://github.com/BeetMan/XDRemux-Flutter/issues) · [构建与安装](BUILDING.md) · [开发计划](../../docs/plans/harmony-native.md)

**让照片跨越设备，也保留继续创作的可能。**

XDRemux 鸿蒙原生版是一款面向 HarmonyOS 的照片格式转换工具，采用 ArkTS / ArkUI 构建原生界面，搭配 Rust 图像处理引擎，将照片导入、浏览、信息查看、转换与导出整合到一个应用中。

它支持将 OPPO、一加、realme 拍摄的 ProXDR 照片转换为标准 HDR HEIC，并根据后续使用场景选择「OPPO 兼容」或「Apple 标准」输出。原生版还提供了华为照片识别、符合条件的华为人像转换、Apple 摄影风格数据写入，以及动态照片拆分和 Live Photo 配对等能力，让不同设备拍摄的照片拥有更多跨平台使用方式。

## [1.5.0 开发版](RELEASE_NOTES_v1.5.0.md)

打开应用直接进入「转换」。在页面或顶部页签栏左右滑动，可依次切换「转换」「应用图库」「互传」，也可以轻点页签直接跳转。全屏看图时，左右滑动只切换照片。右上角「…」里有设置、任务与存储、使用帮助与关于。宽屏空间足够时，左侧显示转换列表，右侧显示选中的照片。

[原生 0.5.5 更新说明](RELEASE_NOTES_v0.5.5.md)记录已发布版本的功能。其他平台可使用共享 Rust 引擎的 [Flutter 版](https://github.com/BeetMan/XDRemux-Flutter/releases/latest)。

## 转换

从系统图库选照片，或从文件选择照片、同名视频和 `.pvt.zip`。已有任务时点右下角「＋」继续添加。系统分享支持 HEIC、HEIF 和 JPEG。要保留 iPhone 实况，请同时选择同名的照片和 MOV，或导入完整的 `.pvt.zip`。同名视频有多个时可手动选择。配对失败时，在详情中重新配对或明确选择「仅用静帧」。

点列表中的照片打开单张详情。点预览进入全屏，左右滑动或点底片条切换，双击或双指缩放，上滑查看信息。按住照片对比 SDR，松开恢复 HDR。实况有独立播放键。退出全屏后，详情和操作跟随最后查看的照片。

点列表上方的默认输出调整整批设置。详情中点「照片输出」或「实况输出」可预览文件名、组成和画质，点「应用到这张」只修改当前照片。「恢复跟随默认」同时清除单张参数和实况选择。「转换这张」只处理当前照片。

| 实况输出 | 文件 | 内容 |
|---|---|---|
| Apple 实况 | `IMG_3672.pvt.zip` | 照片、视频和配对信息 |
| Google 动态 HEIC | `IMG_3672_MP.heic` | HEIC 内嵌视频 |
| Google 动态 JPEG | `IMG_3672_MP.jpg` | HDR JPEG 内嵌视频，主图质量可调 |
| 仅静帧 | `IMG_3672.heic` 或 `IMG_3672.jpg` | 成品只含照片，输入配对仍保留 |

点照片数按「全部」「待转换」「已生成」「需处理」筛选。底栏按当前列表分别显示可转换、可导出的数量。转换按顺序执行，单项失败后继续处理下一张。「停止」请求取消当前项，尚未开始的照片仍待转换。应用退到后台后，当前项结束时暂停。回到前台或重新启动后手动继续。

### 导出文件

「导出文件」打开系统文件选择器。返回详情可查看实际文件名和保存位置。取消选择会保留待导出状态。批量导出只包含当前列表中本次转换成功且尚未导出的成品。同名结果会自动编号，例如 `IMG_3672 (2)_MP.jpg`。

已生成的照片点「重新设置」，确认「重新转换这张」才开始处理。重转期间保留上次成品和导出位置。重转失败时可「导出上次成品」，新成品生成后会重新计入待导出数量。文件已写入而队列记录保存失败时，点「重试保存」可补存记录。右上角「…」里的「任务与存储」显示最近一批的具体结果。

### 存入系统图库

在单张详情的「…」里可将符合条件的原片或成品保存为系统动态照片。列表右上角「…」可批量保存。应用检查照片和视频的配对关系，准备 MP4，显示封面、时长和音轨。单张可先播放预览，再点系统「保存至图库」。系统图库、导出文件和互传各自记录结果。

「实况配对与拆分工具」可查看内嵌视频信息、分别导出照片和视频，或为符合条件的 Apple HEIC 成品生成配对文件。HEIC 和 MOV 可以成对导出，也可打包为 `.pvt.zip` 分享。

## 应用图库

应用图库保存 XDRemux 的本地副本。通过系统选择器导入的照片在重启后仍可浏览。点照片放大，展开信息查看设备、拍摄参数、HDR 和厂商数据。普通照片选「另存到应用图库」会生成新图并保留原片。选「加入转换」进入转换详情。需要配对处理的动态照片可以「加入并转换」。

## 互传

同一 Wi-Fi 下可与 XDRemux 或 LocalSend 设备直接收发文件。打开接收后，逐次确认传入请求。切换页签可以继续接收，应用进入后台后停止。发送时从系统图库选择文件，或从转换详情发送原片或成品。确认文件组成后选择设备。点「找不到设备？」可以手动输入 IP 或发起网段扫描。

收件箱将同一次传输中的同名照片和 MOV 显示为一组，也支持 `.pvt.zip`。

| 操作 | 结果 |
|---|---|
| 存为系统动态照片 | 将照片和视频合成系统图库中的一项 |
| 仅将照片存入应用图库 | 保留静帧副本，视频留在收件箱 |
| 分开存入系统图库 | 分别保存一张照片和一段视频 |
| 整组加入转换 | 在转换列表中保留配对，另在应用图库中保存静帧副本 |

## 已知限制

系统动态照片的视频最长 10 秒。只有 ISO `tmap`、缺少 Apple 辅助增益图的 HEIC 暂不直接写入系统动态照片，可保留原始配对或选择 HDR JPEG。JPEG 在系统图库中的实际提亮仍需真机确认。摄影风格、人像和实况播放取决于照片结构及目标设备。

## 设置：选择照片的输出方式

从右上角「…」打开设置。编辑默认输出或默认实况输出后，点「应用默认设置」保存。新设置在重启后保留，已生成的成品继续显示实际格式。

应用支持三种输出目标。

| 输出模式 | 适用场景 |
|---|---|
| **OPPO 兼容 HEIC** | 面向 OPPO、一加、realme 图库使用，可配置兼容策略及相机附加信息的保留方式。 |
| **Apple 标准 HEIC** | 面向 Apple 照片及标准 HDR 工作流，并可按照片条件写入摄影风格或人像编辑数据。 |
| **ISO HDR JPEG** | 使用带有效 HDR 增益图的 HEIC 原片，质量可调范围为 50–100，默认 95。 |

Apple 相关选项包括：

- **摄影风格数据**：为支持的照片写入可继续调整的摄影风格数据。
- **摄影风格 3（质感 + 颗粒）**：在基础摄影风格之外，加入用于支持设备上质感与颗粒编辑的数据。
- **人像数据**：对具备可用景深信息且结构受支持的照片，生成可供 Apple 照片继续编辑的人像数据。

这些选项用于生成可继续编辑的照片文件。人像转换需要源照片提供可用的景深信息，应用会根据照片条件决定可用功能。

原生版也提供了符合条件的华为人像照片向 Apple 人像转换的路径，并支持在该路径上追加摄影风格。对于已兼容 Apple 的华为 HDR 照片，可保存独立静帧或按条件附加风格数据。

## 安装

发布包为未签名 HAP，需通过 DevEco Studio 等方式完成本地签名与安装。建议保留原片，先用少量样本确认目标设备上的效果。

## 开发与技术文档

- [构建与验证](BUILDING.md)：Rust 库准备、DevEco 构建、本地签名与 HAP 校验。
- [开发说明（英文）](#development-notes)：各版本的同步记录、队列与持久化设计、主机测试。
- [鸿蒙原生开发计划](../../docs/plans/harmony-native.md)：开发阶段与验证记录。
- [技术文档索引](../../docs/README.md)：共享 Rust 引擎、照片容器、摄影风格与人像管线。

原生工程位于 `apps/harmony/`，复用 `xdremux/rust/` 图像处理引擎。应用使用独立包名 `io.github.beetman.xdremux.arkui`，可与 Flutter 版共存。发布 HAP 保持未签名，设备测试使用 DevEco 本地签名。

---

## Development notes

The native ArkUI app opens on 转换 with 应用图库 and 互传 alongside it. The same photo ID drives the phone detail, wide layout and full-screen viewer. The queue snapshots IDs for each run. The output editor uses the Rust planner's admission options, and conversion checks the effective request for that photo. Picker imports use app-owned copies. The app does not enumerate the system photo library.

Moving photos use a visible ArkUI SaveButton. Before authorization, the app verifies the still and companion identifiers or splits a single embedded source, then prepares the MP4 in its cache. After authorization, MediaAssetChangeRequest adds the two resources to one MOVING_PHOTO asset. A system gallery save is tracked separately for the original and the current product. A file export only marks the exact published product. Replacing it clears its export location and gallery save state together.

## Native 0.5.5 release (2026-11-28)

The native branch catches up to main `v0.4.8` (`1782fee`), advancing the shared Rust core to `0.4.8` (matching Flutter v0.4.8: unified ISO 21496-1 62/142-byte `tmap`, HarmonyOS 4:2:0 gain map encoding in all modes, Photographic Styles 2 → 3 append without losing HDR, ColorOS 17.24 portrait/watermark border restoration, Live Photo transactional publish/rollback, and x265 ARM64 NEON on OHOS). Native app metadata is `0.5.5` / code `50500`; `.arkui` bundle identity, `compatibleSdkVersion` 26 (HarmonyOS 7), and queue/settings schemas stay backward-compatible (legacy `strictTmap` JSON fields remain tolerated). Native UI & stability updates: gain-map app icon, upright thumbnail cache for the gallery grid, hold-anywhere SDR compare with the HDR layer hidden and backdrop fade on open, instant 互传 inbox listing on tab open while switching reception cleanly, reliable HDR/SDR button tap target, and coalesced gallery/queue persistence fixes. See [0.5.5 release notes](RELEASE_NOTES_v0.5.5.md).

## Native 0.5.4 release (2026-11-07)

The native branch merges main `ce35efd`, so the shared Rust core is `0.4.7` (same as Flutter v0.4.7, including the Live Photo MakerNote fix for styled stills). Native app metadata is `0.5.4` / code `50400`; the `.arkui` identity and queue/settings schemas are unchanged. New: the 互传 tab (LocalSend device transfer, described below), Settings → 开源许可 with the GPL-3.0-only notice and the XDRemux, x265 and LocalSend license texts, and the `INTERNET` / `GET_NETWORK_INFO` permissions. See [0.5.4 release notes](RELEASE_NOTES_v0.5.4.md).

## LocalSend device transfer (experimental)

The transfer tab uses the shared LocalSend adapter (`crates/xdremux-transfer*`, Apache-2.0). The foreground service lists the inbox over loopback until the user starts LAN discovery or reception. Each offer needs confirmation. Switching tabs retains reception. Backgrounding the app stops it. The app uses `ohos.permission.INTERNET` and `GET_NETWORK_INFO`.

The Send tab displays the selected files before choosing a peer. Manual address entry and subnet scanning are available under 找不到设备？. The inbox groups loose HEIC and MOV receipts from the same session and unpacks `.pvt.zip`. Its actions distinguish a verified moving photo, a still-only library copy, separate system assets and a paired conversion task.

Earlier device tests on Pura X View with LocalSend 1.18.2 on macOS covered discovery, receipt grouping and previews, queue import, manual IP connection and sending.

## Native 0.5.3 release (2026-10-31)

The native branch merges main `60b2b48` and `release/0.4.6-prep` (`c649570`), so the shared Rust core reports `0.4.6` (main already carried every 0.4.6 code change; the prep branch only adds the version bump). Native app metadata is `0.5.3` / code `50300`; the `.arkui` identity and queue/settings schemas are unchanged. New native features: Live Photo export/share as a stored `<stem>.pvt.zip` (new `livePhotoBundleMake` N-API call over `xdremux_make_live_photo_bundle`), Gallery "convert single" of an Apple-mode Motion Photo runs only that item through the queue, Live Photo exports are named after the original photo, and Photographic Styles 2 results can be paired as Live Photos (main #51). Fixes: taps on the expanded gallery info/settings panel no longer reach the hidden thumbnail strip, and the Styles toggles are named Photographic Styles 2 / 3. See [0.5.3 release notes](RELEASE_NOTES_v0.5.3.md).

This release was built on macOS (Apple Silicon) with DevEco Studio 26.0; see [BUILDING.md](BUILDING.md) for the macOS commands.

## Native 0.5.2 release (2026-10-25)

The native branch synchronizes main `ebabc301` and its unreleased Rust `0.4.5` core. Native app metadata is `0.5.2` / code `50200`; the `.arkui` identity, queue/settings schemas and gallery cancellation fix are preserved. The relevant core updates are JPEG HDR version fallback, RGB ICC profile preservation and JPEG HDR inspection diagnostics. Flutter layout, Linux packaging and iOS thumbnail changes are not native UI features.

Build an unsigned **debug-mode HAP** with the release-optimized core from the existing `build_ohos.sh`, following [BUILDING.md](BUILDING.md). See [0.5.2 release notes](RELEASE_NOTES_v0.5.2.md) for validation scope. The independent `harmony-v0.5.2` release contains the verified Debug unsigned HAP and SHA256SUMS. It preserves the Flutter Latest release; `harmony-v0.5.1` and its existing assets remain unchanged.

## Native 0.5.1 release (2026-10-22)

Native `0.5.1` / code `50100` synchronizes the shared Rust `0.4.4` core at main `6c34ed42` and retains the gallery inspection-cancellation fix. The `.arkui` bundle identity and queue/settings schemas remain unchanged. See [release notes](RELEASE_NOTES_v0.5.1.md) for scope and signing instructions. The release uses the independent `harmony-v0.5.1` tag and an unsigned HAP; it does not use the Flutter `v*` tag workflow or replace the cross-platform Latest release.

The following synchronization entries are historical build records.

## Main synchronization (2026-10-16)

This branch merges `origin/main` at `9ee2431f` while preserving the native README/screenshots, ArkUI app, `.arkui` identity and `0.5.0-alpha1` / code `50001`. Shared-core updates include OPPO front-camera portrait depth, Huawei Motion Photo still isolation, JPEG HDR metadata/color-space handling, Apple MakerNote preservation, and Live Photo source/output safety. Native-specific still-extraction FFI and Apple editing metadata inspection remain available.

The optional `libheif-decoder` sources are synchronized but are not enabled or bundled for OHOS. The native app keeps system image rendering and its existing paired document-export flow; Flutter-specific UI, PhotoKit export and runtime diagnostics are not native UI additions.

Validation: Rust workspace tests passed (core 226 passed / 3 ignored, host FFmpeg encoder fallback); six opt-in Huawei corpus tests passed; all 16 native Node suites, five HAP verifier tests and the C++ PS3 helper passed. Host FFI version/classification smoke released Rust allocations with their matching free functions. The existing `build_ohos.sh` rebuilt the OHOS core, the staging helper copied it into the app, and `devecocli build --product default --build-mode release` plus unsigned HAP verification passed. No device installation or new Apple Photos acceptance was performed for this sync. Evidence and the unsigned HAP are in the external `harmony-native/main-sync-20261016/` directory.

## Build

Run these commands from the repository root in PowerShell. Always pass the path of an already-built OHOS core explicitly; this helper stages that file and the matching DevEco C++ runtime into the ignored `entry/libs/arm64-v8a` directory and does not rebuild or modify the Rust core.

```powershell
$core = 'C:\path\to\existing\libxdremux_core.so'
.\tools\ohos\prepare_harmony_native.ps1 -CorePath $core
Set-Location .\apps\harmony
devecocli build --product default --build-mode debug
```

When no local signing profile is selected, the unsigned HAP is written to `entry/build/default/outputs/default/entry-default-unsigned.hap`. The app is displayed as `XDRemux`, with version name `0.5.5` and version code `50500`. The project targets arm64 devices and uses the independent bundle ID `io.github.beetman.xdremux.arkui`. Use local DevEco signing for device tests and leave release packages unsigned.

The local gallery index is `filesDir/xdremux-gallery/library.json`; imported originals live under `filesDir/xdremux-gallery/items/`. Queue-owned inputs remain separate under the queue sandbox. Import copies are committed to the index only after the copied file is verified, and the index is replaced atomically.

The gallery remains in the app's persistent private sandbox. A future task may let users choose a managed folder through the system document picker; if added, keep copying selected content into the app sandbox before inspection or passing a path to Rust. External-folder selection is deferred for now.

The historical code40011 signed test HAP uses the `.native` bundle ID. The current `.arkui` app has a separate identity and a matching local DevEco test-signing profile; it does not inherit `.native` app data. Release artifacts remain unsigned.

DevEco signing material is machine-specific and must remain untracked. Use local signing only for device-test packages; release artifacts remain unsigned. Do not reuse the Flutter application's identity or credentials.

## System image sharing

The `sendData` Share Kit target accepts supported file-backed HEIC/HEIF/JPEG image records. The ability reads shared records during `onCreate` or `onNewWant` and promptly copies each temporary URI into the app sandbox before queue import or Rust calls. Unsupported records are ignored with a visible count. The queue journal owns a copied file only after its durable checkpoint; restart reconciliation keeps a ready inbox copy protected until that handoff completes. If a temporary grant expires before copying, the failed task cannot retry the old URI: select that task and use **重新选择失效分享图片** to choose a replacement into the same queue item.

## Device smoke

After configuring new-app signing, list devices and run the module with the DevEco CLI. The run command performs the build using the configured signing profile:

```powershell
devecocli device list
devecocli run --module entry --device <device-serial>
```

Swipe on the page and the tab bar from 转换 through 应用图库 to 互传 and back. The first and last tabs stop at the edges. Switch by tapping a title and confirm that the queue filter and transfer selection survive. With reception off, slowly swipe back to 互传 and confirm previously loaded inbox rows stay visible throughout the gesture. In the full-screen viewer, swiping changes photos and returning to the list restores main tab swiping.

P3 device verification should select several real files, including one known-invalid input, and check that valid items continue when one item fails. Check start/resume, stop-after-current, retry, reconvert after changing the global mode, per-item progress, details, single export, and multi-file export. For batch export, verify shuffled picker URI order maps by the unique requested filename, one failed target does not block later targets, stop-after-current leaves later items canceled, and a journal failure reports physical writes separately from queue state. Select a converted item and request Motion Photo information on demand; check an ordinary photo, a supported Motion Photo, and an unreadable/invalid input, then switch items and confirm each result stays with its photo. The displayed ranges and optional video/audio details must remain readable. Compare source bytes with the materialized sandbox file before conversion. Confirm a failed reconversion still labels and exports its previous successful sandbox result. The settings checklist should change each supported option, save, reopen the panel, and restart the app to confirm persistence; then verify a running conversion keeps its start-time snapshot while a later item uses the newly saved settings. A signed-device P3 run is not part of the unsigned build evidence.

## Source main synchronization

This worktree merged `origin/main` at `747ad8ffd4e59ecc7ea2c65feb068bb989d1f692` in merge commit `e65c970` after checkpoint `82bbd04`. The source tree therefore contains the newer mainline Rust work, including the SDR photographic-style path, PS3 texture/grain and semantic-matte work, and EXIF orientation fixes.

The previously verified main-sync HAP used staged core `D2C6BBA679846718124FE77BDDDD0276367B9EFB810A789C97714F273B828A80`; that artifact and its old-feature limitation are historical. The current code40009 build reuses staged core `B994FB28E379C8C43B40BB952B7276EF75E38E5D40DC38DCC8E579C9F81CA63D` (4,321,800 bytes), including the native Photographic Styles 3 post-processing path.

The previous code40008 unsigned HAP (5,448,800 bytes, SHA-256 `FE8F31DB6C151A73F794124061B49BC216F7BDA03EDB0F4E08FD43BA54994F67`) and the earlier post-merge main-sync artifact are kept outside the repository, under the `harmony-native/` evidence directory (`p3-styles3/` and `main-sync/`), for historical comparison.

The user has confirmed the code40007 basic workflow works; that confirmation does not cover every error branch, boundary, cache/lifecycle path, or device compatibility case.

## Queue behavior and lifecycle

The queue journal is `filesDir/queue.json`; writes go to a sibling `.tmp`, verify the complete UTF-8 byte count, flush and close, then atomically rename the temporary record. Progress ticks stay in memory, while item creation, input ownership, attempt state, result publication, export state, deletion intent, and record deletion are checkpointed. A write failure is latched, stops later scheduling and maintenance, and must be explicitly retried before the queue can continue.

On startup the app validates the schema, stable IDs, decimal-string `u64` values, mode/config snapshots, input/result ownership, and sandbox file status before restoring the queue. A running or cleanup-pending item never resumes native work automatically: it becomes a visible manual-retry or cleanup record. A pending item whose sandbox input is missing becomes a visible failed item that must be re-imported. A malformed or unsafe journal is retained for an explicit quarantine/recovery action, and no orphan cleanup runs while recovery is required. The journal is sized for the bounded picker selection rather than split across Preferences keys.

The UI offers OPPO HEIC, Apple HEIC and ISO HDR JPEG output modes plus the Rust-backed OPPO compatibility, camera-tail, Apple Photographic Styles, Apple Photographic Styles 3, and Apple Portrait data options. Gallery and queue details request an output plan for the selected photo. Queue records preserve the output settings and validated Live Photo pairing through restart and reconversion. “Convert single” runs only that photo and leaves other pending queue items untouched, while “Add to queue” stores it without starting the queue. Photographic Styles 3 automatically enables the 2023 styles graph and uses a stable per-input seed for its texture metadata; switching back to OPPO clears all Apple feature flags. The values are captured as the exact five `ConvertConfig` bytes plus a separate bridge-only PS3 option for each item. Apple output and any Apple feature use `oppoCompat=0` and `oppoCameraTail=0`; the default OPPO output uses `oppoCompat=2` and `oppoCameraTail=255`. Each item receives a stable ID and moves through pending, running, succeeded, or failed states. Conversion is serial. A failed item does not block later pending items. Stopping the queue requests cancellation of the active conversion and leaves later items pending. Retry of an import failure repeats URI materialization, details, and classification before conversion. Queue items without a photo-specific override capture the current committed settings when conversion starts; all reconversions retain the last successful result if a Rust or PS3 post-process attempt fails.

The restored session is foreground-only. `onPageHide` detaches the UI and requests stop-after-current; `onPageShow` reattaches without automatically resuming. Queue records are not background work and are not automatically resumed after process restart. Removing an item persists deletion intent before cleaning its owned sandbox paths, then removes the record only after cleanup succeeds. Cleanup covers old outputs and temporary files from previous attempts, never the picker source URI or a successfully exported destination. A cleanup failure remains a retryable removal record. The explicit cache maintenance action validates the root and `inputs`/`outputs` directories, refuses symlinks or unsafe paths, and deletes only recognized unreferenced app artifacts; it is disabled during any import, conversion, export, settings save, recovery, or journal write.

Batch export snapshots successful, unexported results in the current filter and locks them for the picker and serial FD copies. A single target may be renamed. Multiple target URIs are matched by unique final filename regardless of return order, and every queue source and sandbox path is protected from becoming a target. The picker may pre-create empty targets, so a non-empty target is rejected and no document-provider URI is deleted on failure. A successful FD copy is recorded separately from the later queue journal checkpoint; a journal failure stops later copies while retaining the physical-export fact and sandbox result. Picker cancellation and foreground teardown leave later items explicitly canceled, and the batch is never resumed automatically after restart.

Motion Photo inspection is an explicit action for the currently selected, already imported photo. The panel reports an ordinary photo or unsupported structure, recognized Motion Photo ranges and available video/audio information, or a clear inspection error. Recognized Motion Photos can be split into still/video resources or paired with an Apple HEIC conversion from the same imported source. Inspection, split, and pair-generation caches are session-only.

## Persistent settings

`SettingsStore` uses the documented `@kit.ArkData` Preferences API with one JSON record (`schema=1`) under the native app's sandbox. The record stores the output mode, Rust OPPO compatibility value, camera-tail value, all three Apple feature flags, output container, JPEG quality and default Live Photo policy. A schema 1 record from before Photographic Styles 3 may omit that field; it migrates to `false`, while a present non-boolean value is rejected. Missing data uses the documented defaults: OPPO compatibility `2`, camera tail `255`, and all three flags `false`. Stored schema, enum ranges, and boolean types are checked before any value reaches N-API. Malformed data produces a visible warning and leaves the original record untouched.

Settings are edited as a draft. A successful `flush()` publishes the committed snapshot used by future queue items; failed saves restore the previous raw Preferences value, retain the draft for retry, and leave running items unchanged. Writes are serialized so an older asynchronous save cannot finish after a newer save. Restore defaults changes the draft and requires an explicit save. Each conversion retains its mode/config summary, so later settings changes cannot relabel an old result.

## ABI boundary

The Live Photo wrapper exposes the existing xdremux_make_live_photo and xdremux_live_photo_pair_valid functions asynchronously under the shared core mutex. The creation report is released with xdremux_free_string; pair validation returns u8.

The N-API bridge declarations mirror `xdremux/rust/src/lib.rs`: `xdremux_version` returns an owned string freed with `xdremux_free_string`; `xdremux_classify` returns `ClassificationResult` by value with six owned string pointers released with `xdremux_free_classification_result`; `xdremux_inspect_photo_details` returns an owned JSON string; and `xdremux_convert_with_progress` returns `ConversionResult` by value with three owned string pointers (`mode`, `family`, and `error_message`) released by `xdremux_free_result`. The arm64 static assertions in `entry/src/main/cpp/napi_bridge.cpp` guard the expected 72-byte classification and 48-byte conversion layouts. `u64` flags are exposed to ArkTS as `bigint` values.

## Deterministic queue tests

The controller tests exercise serialization, same-tick and double-start guards, single-item execution, photo-specific mode overrides, failure continuation, stop-after-current, defensive mode snapshots, retry/reconversion, missing-input rematerialization, detach/resume, cleanup failure boundaries, and remove/export locks. The persistence regression tests also cover photo-specific mode snapshots, immutable records, first-write failure latching and explicit retry, native-result retention when a result checkpoint fails, deletion intent ordering, progress-only updates, and restore waiting for an in-flight write. Run them from the repository root with Node 24 or newer:

```powershell
node --test apps/harmony/tests/*.mjs
python -m unittest apps.harmony.tests.hap_verifier_test
```

The persistence and sandbox tests exercise the production queue codec/store and path policy through fake IO adapters, including malformed-record preservation, missing-file recovery, ownership isolation, symlink refusal, orphan cleanup, schema validation, exact Rust mappings, serial writes, and flush failure recovery. These tests do not prove Harmony picker, N-API, codec, Preferences framework integration, or device export behavior. Those require the signed-device checklist above.
## Motion Photo split (code40009)

The previous code40009 unsigned artifact (5,537,354 bytes, SHA256 `A80165677C2F709E29FEC1E6FAAA91EA1AEA4D7F6CCE33C3BE0955C7240A76CA`) is kept outside the repository, under the `harmony-native/p3-motion-split/` evidence directory together with its build and test evidence and the pending device checklist. It reuses the code40008 Rust core without rebuilding it.

After inspection identifies a Motion Photo, the details panel can split its still and video resources. Each attempt copies the materialized input to a unique scratch path and registers all candidate outputs before writing. Existing files or ownership conflicts stop the attempt without deletion. The split report must match exact candidate names, MIME-derived extensions, regular files, and expected byte lengths. Failures clean only that attempt and preserve previous successful split and conversion results; cleanup failures retain ownership for later task deletion.

Split results are cached by task and source input for this session. Restart requires reinspection and splitting again; previous files remain task-owned and are removed with the task. Each resource exports through a single save picker with source and sandbox URI-alias protection. Resource export does not mark the converted image as exported. The full video may contain multiple streams or vendor trailing data; a primary-video option appears only when Rust reports one. Live Photo pairing and gallery integration are outside this batch.

Twelve Node test files and the unchanged C++ PS3 helper regression passed for code40009. This is host-side validation, not device N-API, picker lifecycle, playback, or Apple Photos validation. code40008 and code40009 device checks remain pending; unsigned delivery is unchanged.

## Live Photo paired files (code40010, historical)

This section records the code40010 test build from before the `.arkui` identity existed: it used the bundle ID `io.github.beetman.xdremux.native` (distinct from the Flutter app's `io.github.beetman.xdremux`, so both could be installed side by side), versionCode 40010 and the staged Rust 0.4.2 core. The current app is `io.github.beetman.xdremux.arkui` at 0.5.4 (see Build above). The unsigned DevEco artifact (5,636,835 bytes, SHA256 `8ADAE2D6540500726C09E891897AE4032CEE2DF12504A2CAD21B962653A1B42B`) is kept outside the repository under the `harmony-native/p3-live-photo/` evidence directory. DevEco skipped signing because the project had no signing profile; sign locally in DevEco only for device testing.

Pair generation requires a currently identified Motion Photo and an Apple HEIC result whose persisted sourceInputPath exactly matches the current source. Older queue records may omit this field and remain exportable, but must be converted again before pairing. This prevents a newly imported Motion Photo from being combined with a stale successful result retained during preparation.

Each attempt allocates a unique source scratch file and flat HEIC/MOV candidates. All paths are checked for collisions, registered to the queue item, and durably saved before copying or calling Rust. The N-API calls run asynchronously under the existing core mutex. Rust's owned JSON string is released with xdremux_free_string; pair validation is invoked only after both output paths are confirmed non-empty regular files. Exact report paths, a UUID-shaped content identifier, output files, and Rust pair validation must pass before publishing the pair. Failure cleanup is limited to that attempt and keeps previous pairs and conversion output.

The session cache key contains task ID, current input path, and Apple result path; restart does not resume pair generation. Pair files remain queue-owned until task deletion. Paired export requests same-stem HEIC and MOV names from one save picker, maps returned URIs by decoded filename regardless of response order, and checks the complete target set against all source and sandbox aliases before opening a file. Copies are serial, each file reports its result, and partial success is visible. Pair export never changes the converted result's exportedUri.

Rust verifies that the two embedded identifiers match. This feature does not import the pair into the system gallery or claim Apple Photos playback compatibility. Host tests cover exact source binding and legacy records, ownership/persistence ordering, candidate collisions, malformed reports, native pair-validation failure, per-attempt cleanup, unordered picker URI mapping, alias rejection, and 1-of-2 serial export. All 13 Node tests and the C++ PS3 helper regression passed. The unsigned HAP manifest reports bundle `io.github.beetman.xdremux.native`, version `0.4.2` / code `40010`, API 18; its packaged Rust core hash matches code40009. Device picker/copy, gallery import, and Apple Photos playback remain unverified; see the external p3-live-photo device checklist.
