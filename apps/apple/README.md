# XDRemux for iOS / macOS (native SwiftUI)

This native Apple app and its share extension use the shared Rust core. [Version 1.5.0](../../tools/installer/RELEASE_NOTES_apple-v1.5.0.md) is in development. Each photo keeps its own export format, JPEG quality, Live Photo policy and last successful result. After converting one photo, resume the queue to process the remaining items.

The app supports HDR previews, Photos import on iOS, file import, export and sharing, Motion Photo to Live Photo conversion and OPPO ↔ Apple round trips. The macOS command-line tool also supports HDR Look for [stills](../../docs/validation/v1.5.0-b10-hdr-look.md) and [Live Photos](../../docs/validation/v1.5.0-b11-live-hdr-look.md). See the [native app plan](../../docs/plans/apple-native.md).

```text
apps/apple/
  project.yml                 xcodegen spec → XDRemux.xcodeproj (ignored)
  App/                        multiplatform SwiftUI target (iOS 17 / macOS 14)
    Model/                    LibraryModel (items, settings, pipeline), PhotoItem
    Views/                    ContentView (split view / stack), PhotoDetailView, SettingsView
    Platform/                 Photos picker (iOS), export (Photos / save panel / Finder)
  Packages/XDRemuxKit/
    Sources/XDRemuxKit/       Swift wrapper over the C ABI (background queue, RAII free, Codable reports, ImageIO)
    Sources/XDRemuxModel/     pure Swift model: ConversionConfig, ConversionJob, OutputPlanner, SettingsStore
    Sources/xdremux-cli/      `xdremux` command-line tool (macOS)
    Tests/                    `swift test` — no simulator, no private photos
  Frameworks/                 XDRemuxCore.xcframework (built, ignored)
```

## Per-photo gallery and model settings

For a paired **Apple Live Photo**, open the same menu in Settings or in the photo’s conversion options. **Auto** follows the photo’s output target. Apple Standard HEIC keeps the pair, OPPO Compatible HEIC produces Google HEIC, and ISO HDR JPEG produces Google JPEG. The menu shows the automatic result even when a different mode is selected. **Still Only** exports the photo without its video.

For an embedded Motion Photo, select **Android Motion Photo** and choose Android standard, OPPO, Xiaomi, vivo, Samsung, Huawei or HONOR. Keep the original still format or choose JPEG or HEIC. The [gallery table](../../docs/validation/v1.5.0-b11-android-motion.md) lists the layouts each source can produce. When converting HEIC to JPEG, the app encodes supported gain maps in dual-layer HDR JPEGs. Other HEIC stills use SDR JPEG. Before starting a batch, review the format and quality of each re-encoded still, any fallback to the standard layout and any files to be replaced. Open the result to check the actual format and any omitted resources.

On macOS, select Apple Standard HEIC and enable Styles 3 to choose Auto, Apple Native, Standard or Portable. For Portable, choose the folder containing `models.json`, select a profile and click **Verify models**. Supply your own [local model pack](../../docs/validation/v1.5.0-b10-portable.md) and a trusted ONNX Runtime library. Restart the app before switching runtime libraries. The sandbox keeps read-only bookmarks for selected folders on this Mac. Choose Still Only to apply Portable to the still of a Live Photo.

Set defaults in Settings or override them for one photo in its detail view. Resetting the photo restores inheritance. The last output stays available while you edit a new request. See the [SwiftUI verification record](../../docs/validation/v1.5.0-b11-swiftui.md) for tested workflows.

## iOS simulator

```bash
cd xdremux/rust && XDREMUX_APPLE_SLICES="macos ios-sim" ./build_apple.sh
cd apps/apple && xcodegen generate
xcodebuild -project XDRemux.xcodeproj -scheme XDRemux -destination 'platform=iOS Simulator,name=iPhone 18 Pro' build
xcrun simctl install booted <DerivedData>/Build/Products/Debug-iphonesimulator/XDRemux.app
# stage samples inside the app container, then launch with the same flags as macOS
C=$(xcrun simctl get_app_container booted io.github.beetman.xdremux.swiftui data)
xcrun simctl launch booted io.github.beetman.xdremux.swiftui --import "$C/Documents/samples/a.heic" --convert-all
```

HEIF photo conversion defaults to libheif. Settings also offers Rust.
Install CMake and Ninja for the native decoder build. Set
`XDREMUX_APPLE_LIBHEIF=0` to build only the Rust decoder.
See [HEIF decoder selection](../../tools/native/README.md).

`build_apple.sh` builds arm64 only (Intel Macs are not supported; `XDREMUX_APPLE_ARCHS="arm64 x86_64"`
still produces fat macOS and simulator slices, untested). The simulator has no EDR headroom, so previews are shown SDR there; a device with an HDR panel gets the
HDR decode. Live Photo saving was verified on the simulator (Photos shows the LIVE badge). Settings → 照片 →
转换完成后自动存入照片 saves every finished photo to the library when a batch (or a single conversion) ends; photos
already saved are skipped.

## Share Extension (iOS)

`XDRemuxShare` adds XDRemux to the share sheet. It copies the shared photos (HEIC original representation
first, so Photos does not transcode to JPEG) into the app-group inbox
`group.io.github.beetman.xdremux.swiftui/Inbox`; the app imports and clears the inbox on launch and
whenever it returns to the foreground. No conversion runs inside the extension.

## Command line (macOS)

```bash
cd apps/apple/Packages/XDRemuxKit && swift build -c release --product xdremux
.build/release/xdremux convert ~/Pictures/oppo/*.heic -o ~/Pictures/converted          # OPPO 兼容 (default)
.build/release/xdremux convert photo.heic -m apple --styles3 --json                     # Apple 标准 + Photographic Styles 3 (post-process + styles verify)
.build/release/xdremux inspect ~/Pictures/oppo                                          # convertible? family / hdr kind
.build/release/xdremux plan ~/Pictures/oppo -m apple --styles3                          # core's plan: classification, policy, output name
.build/release/xdremux plan motion.jpg --target vivo --json
.build/release/xdremux convert motion.heic --target samsung -o exported
.build/release/xdremux convert motion.jpg --target honor --allow-fallback -o exported
.build/release/xdremux categorize ~/Pictures/oppo -r -o ~/Pictures/sorted --dry-run --json
.build/release/xdremux hdr-look IMG_3715.HEIC IMG_3715.MOV --dry-run
.build/release/xdremux hdr-look IMG_3715.HEIC IMG_3715.MOV --motion-format pair -o hdr
.build/release/xdremux hdr-look ~/Pictures/Live -r --no-de-ltm --motion-format pvt -o packages --json
.build/release/xdremux details photo.heic                                               # EXIF / HDR summary
.build/release/xdremux verify out/*.heic                                                # decode + structure check
.build/release/xdremux models list --models-dir ~/Models/xdremux --json
.build/release/xdremux models verify --models-dir ~/Models/xdremux --model-profile standard --json
.build/release/xdremux capabilities                                                     # encoder paths in this core
.build/release/xdremux edit-copy oppo.heic                                              # round trip step 2 → oppo.apple-edit.heic
.build/release/xdremux writeback returned.heic --donor oppo.heic -m oppo                # round trip step 4 → returned.oppo-final.heic
```

Ctrl-C cancels the running conversion in the core (`xdremux_progress_cancel`), discards the partial
file and exits 130. `convert` writes each output to a temporary path, verifies it, then publishes `<stem><suffix>.heic`
(`--suffix`, `--no-overwrite` appends ` (2)`, `--categorize` adds a mode folder). Exit status 1 if any
input failed; `--json` prints one object per input. The CLI and the app share `ConversionJob`, so
results are identical for the same options. The encoder's own log lines are silenced unless `-v`.
When the core carries two HEVC encoders (see Build), `--encoder <name>` picks one; `xdremux capabilities`
lists them under `hevcEncoders`.

For [embedded Android Motion Photos](../../docs/validation/v1.5.0-b11-android-motion.md),
`--target` selects `android-standard`, `oppo`, `xiaomi`, `vivo`, `samsung`, `huawei` or `honor`.
The output is one `_MP.jpg` or `_MP.heic` file. The original main video is copied intact.
The default keeps the source container. Both `plan` and `convert` report the requested
gallery, actual layout, cover time and omitted resources with `--json`.
Huawei preserves native OpenHarmony HEIC. Other Huawei outputs and all HONOR exports
require `--allow-fallback` to use the standard Android layout. HEIC to JPEG also requires
`--motion-format jpeg --allow-lossy` because it discards HDR and auxiliary images.

`hdr-look` checks the content identifier of a same-name MOV next to a HEIC or HEIF.
Pass a renamed MOV explicitly. Use `--still-only` to process just the photo.
By default, De-LTM rebuilds the HDR gain map and renders a Main 10 BT.2020 HLG
movie at the camera's presentation times. With `--no-de-ltm`, the original HEIC
is copied intact and the movie highlights follow the still's HDR gain map.
`--motion-format pvt` packages the pair with `metadata.plist`. Single stills always
produce HEIC files. Existing targets are never replaced. Live rendering requires
Apple Silicon, macOS 27 or later, supported camera style tracks and the matching
`xdremux-texture-adapter` next to the CLI or set via `XDREMUX_TEXTURE_ADAPTER`.

Keep the original HDR Look export before editing in Photos on Mac. A new key photo
may look darker. With Photographic Styles, saving a new key photo or color edits
may also dim HDR playback. The CLI prints this reminder once to stderr when it
plans or exports at least one Live Photo. JSON stays on stdout.

`categorize` copies original HEIC, HEIF and JPEG files into `静态照片` or `实况照片` and
a capture-mode folder when known. It accepts multiple images and folders. Folder scans
are shallow by default. Use `-r` to descend into subdirectories. Scans skip Live Photo
bundles and the nested output folder. Explicit images also look for a matching sibling
MOV. Verified pairs share a filename stem, including any collision suffix. Existing files
are preserved. An input already in its destination is skipped. Repeating the command
on the original uses the next available suffix. Remove `--dry-run` to write the files.

`categorize --json` emits one receipt per invocation. Counts are in files. Each image
and paired video share an `asset_id` within the receipt. A failed pair counts as two
failed files. The command reports unreadable subdirectories in `scan_errors` and
continues processing accessible files. A scan or copy failure exits 1 after processing
the remaining assets.

### Local model diagnostics

`models list` reads only `models.json`. Set `XDREMUX_MODELS_DIR` or pass `--models-dir`
to override it. `models verify` checks the weights and graph settings for the selected
profile, opens ONNX Runtime sessions and runs each available Styles adapter on a
small test image. The landmark adapter runs even when the detector finds no face.
Set `ORT_DYLIB_PATH` to choose a local runtime. Research models such as Depth Pro 2
require `--allow-research-models`. Neither command downloads models.

The default profile is `standard`. With `--json`, each invocation prints one report.
A partial profile can pass verification. Check `missingStylesRoles` before using it
for Styles 3. A profile containing just the detector returns a report like this.

```json
{
  "success": true,
  "profile": "standard",
  "runtimeLibrary": "libonnxruntime.dylib",
  "loadedRoles": ["face_detect"],
  "missingStylesRoles": ["face_landmarks", "person", "sky", "selfie_multiclass"],
  "yuNetRan": true
}
```

Successful commands exit 0. Inventory, model and runtime errors exit 1 with
`success: false` and an `errorMessage` in JSON mode. Ordinary conversions,
Native, Standard and `categorize` do not load the runtime.

### App launch options

The app also accepts `XDRemux --import <files…> [--convert-all] [--round-trip]` at launch for scripting;
the files must be readable from inside the app sandbox (e.g. its container's `Documents`). Finder
"Open With", Dock drops and iOS "Open in XDRemux" import through the same path.

## Localization

Source language is Simplified Chinese; `App/Localizable.xcstrings` carries the English translations
(terminology matches the Flutter app: Apple Standard / OPPO Compatible). Strings outside SwiftUI views
go through `L(_:)` (see Language below), never `String(localized:)` directly, so the in-app language
setting applies to them too. Test with `-AppleLanguages "(en)"` or the Settings picker.

## Build

```bash
# 1. Rust core → XCFramework (macOS arm64, iOS arm64, iOS simulator arm64), HEVC through VideoToolbox
xdremux/rust/build_apple.sh            # XDREMUX_APPLE_SLICES="macos" for a quick macOS-only build

# 2. Packages
cd apps/apple/Packages/XDRemuxKit && swift test

# 3. App
cd apps/apple && xcodegen generate
xcodebuild -project XDRemux.xcodeproj -scheme XDRemux -destination 'platform=macOS,arch=arm64' build
xcodebuild -project XDRemux.xcodeproj -scheme XDRemux -destination 'generic/platform=iOS Simulator' CODE_SIGNING_ALLOWED=NO build
```

Prerequisites: Xcode 16+, `rustup target add aarch64-apple-darwin aarch64-apple-ios aarch64-apple-ios-sim`,
`brew install xcodegen`, `cargo install cbindgen` (only to regenerate the header). Builds on Apple Silicon,
for Apple Silicon. The iOS simulator build needs an iOS runtime installed in Xcode.

### HEVC encoder

`XDREMUX_APPLE_HEVC` selects what the core is built with (recorded as `hevc_backend=` in the
XCFramework's `BUILD_RECORD.txt`):

| Value | Core contains | Used by |
|---|---|---|
| `vt` (default) | VideoToolbox only. No x265 code, no `vendor/x265` checkout needed | development, CI, App Store (`XDREMUX_APPLE_HEVC=vt tools/apple/upload_testflight.sh`) |
| `vt+x265` | VideoToolbox and x265, chosen at run time, VideoToolbox by default | GitHub release packages (`tools/apple/package_release.sh`), TestFlight for now (`tools/apple/upload_testflight.sh`) |
| `x265` | x265 only | comparisons |

The two x265 variants need the vendored x265 checkout in `xdremux/rust/vendor/x265` (see
`docs/operations/building.md`). The Apple build stages `x265.h` and the slice's generated
`x265_config.h` before compiling the Rust helpers.

The app asks the core which encoders it has (`hevcEncoders` in `xdremux_codec_capabilities`). With one
encoder there is nothing to choose and Settings shows no encoder option; with two, Settings → 编码 →
编码器 offers VideoToolbox or x265. The setting is stored in the existing `hardwareEncode` key
(true = VideoToolbox), sent to the core as `hevcEncoder` per conversion and applied process-wide with
`xdremux_set_hevc_encoder` for Live Photo and writeback. Settings saved before this choice existed are
migrated once to VideoToolbox. With VideoToolbox, three-channel gain maps are 4:2:0 (x265 keeps 4:4:4).

`tools/apple/verify_local.sh` runs the same steps as the `Apple native` CI job (header check, both
XCFrameworks, `swift test`, CLI smoke, macOS and iOS simulator builds) and prints a summary to paste
into a PR. CI only runs that job for PRs touching `apps/apple`, `tools/apple`, `build_apple.sh` or the
committed header, and on `main` after a Rust-core merge; run the script before merging a Rust PR that
changes what the Swift side depends on.

`XDREMUX_SAMPLE_DIR=/path/to/proxdr-heics swift test` additionally converts one real sample
through the Swift wrapper and verifies the output; it is skipped otherwise.

## C ABI

`xdremux/rust/include/xdremux_core.h` is generated by cbindgen from `src/lib.rs`
(`cbindgen.toml` next to it) and committed; `tools/apple/check_header.sh` fails when it is stale.
Swift imports it as `XDRemuxCoreC` through `include/module.modulemap`, packaged into the XCFramework.
Ownership and error rules are in `docs/architecture/ffi-contract.md`; `XDRemuxKit` enforces them
(`RustString`, `Classification(consuming:)`, `ConversionReport(consuming:)`).

The core staticlib does not carry link flags. `XDRemuxKit`'s `linkerSettings` link the system frameworks
its VideoToolbox backend needs (VideoToolbox, CoreMedia, CoreVideo, CoreFoundation). A core that also
contains x265 needs `libc++`; `build_apple.sh` then adds `link "c++"` to the packaged module map, so
importing `XDRemuxCoreC` links it and neither the package nor the app declares it.

## Identity

Bundle ID `io.github.beetman.xdremux.swiftui`, distinct from the Flutter app
(`com.example.xdremux` on macOS, `io.github.beetman.xdremux` on iOS). On macOS the Flutter app
ships as `XDRemux Flutter.app` while the native SwiftUI app keeps `XDRemux.app`, so both install
side by side in `/Applications` without colliding. The Xcode project stays ad-hoc signed by
default for local/CI builds; `tools/apple/package_release.sh` supports Developer ID signing and
notarization for macOS releases, while iOS GitHub artifacts remain unsigned IPAs.

## Release

Like the HarmonyOS native app, releases are built on a developer Mac and uploaded by hand under
their own tag (`apple-v<version>`, never `v*`, so the Flutter release workflow and the Latest
release are untouched):

```bash
tools/apple/package_release.sh      # XDREMUX_SKIP_CORE=1 / XDREMUX_SKIP_TRANSFER=1 to reuse the built cores
XDREMUX_NOTARY_PROFILE=xdremux-notary tools/apple/package_release.sh   # Developer ID sign + notarize + staple
```

It rebuilds both xcframeworks from the checked-out sources (and refuses a core whose
`BUILD_RECORD.txt` predates a change to `xdremux/rust` or the transfer crates), builds the macOS
Release app and an unsigned iOS archive, checks version / bundle id / embedded core /
transfer framework / Share Extension, then writes `apps/apple/build/release/<version>/`:
`XDRemux-Apple-macOS-<version>.dmg`, `XDRemux-Apple-iOS-<version>-unsigned.ipa`, `BUILD_RECORD.txt`
and `SHA256SUMS.txt`.

`XDREMUX_MACOS_ARCH=x86_64` packages the experimental Intel macOS DMG
(`XDRemux-Apple-macOS-x86_64-<version>.dmg`) into `apps/apple/build/release/<version>-x86_64/`, so
both architectures of one version can be packaged without one run deleting the other's artefacts
(`XDREMUX_RELEASE_OUT` still overrides the directory). iOS stays arm64-only, and the packaging run
keeps the `ios-arm64-simulator` slice in both xcframeworks so simulator builds keep working after an
Intel package.

macOS signing & notarization (`XDREMUX_MACOS_SIGN=auto` by default):

- If a `Developer ID Application` certificate for `XDREMUX_TEAM_ID` (default `W94G5B6VGC`, or set
  `XDREMUX_DEVELOPER_ID` explicitly) is present in the keychain, the script enables Hardened Runtime
  (`--options runtime`) and secure timestamps (`--timestamp`), signs the embedded
  `XDRemuxTransferCore.framework` and `XDRemux.app` inside-out, verifies the signature, and signs
  the `.dmg`. With `XDREMUX_NOTARY_PROFILE` (a `notarytool` keychain profile) or
  `ASC_KEY_PATH` / `ASC_KEY_ID` / `ASC_ISSUER_ID`, it notarizes and staples the signed `.dmg` in
  one pass (covering the embedded app too; pass `XDREMUX_STAPLE_APP=1` to also staple `XDRemux.app`
  individually before packing, and `XDREMUX_NOTARY_TIMEOUT=20m` to bound `--wait`). Setting
  `XDREMUX_NOTARIZE=1` fails instead of skipping when credentials are missing.
- If no Developer ID certificate is found (or `XDREMUX_MACOS_SIGN=ad-hoc`), it falls back to
  ad-hoc signing and adds a `打开隐私与安全性 (Privacy & Security).inetloc` shortcut inside the DMG
  (omitted from notarized DMGs).
- The DMG opens on an installer window (app, an arrow, the Applications link, the licence files
  and the shortcut in a row underneath) built by `tools/apple/dmg/make_dmg.sh`; it needs Python
  >= 3.11 for dmgbuild. `package_release.sh` sets `XDREMUX_DMG_STRICT=1`, so a missing dmgbuild
  fails the package instead of signing a plain image.

The version comes from `CFBundleShortVersionString` in `project.yml`; bump it
(in both targets) and `CURRENT_PROJECT_VERSION`, the build number shared by the app and the Share
Extension, before packaging. Release notes live in
`tools/installer/RELEASE_NOTES_apple-v<version>.md`; publish with
`gh release create apple-v<version> --prerelease --latest=false -F <notes> <dmg> <ipa> SHA256SUMS.txt`.

### TestFlight

```bash
tools/apple/upload_testflight.sh                      # signed archive + App Store Connect IPA, no upload
XDREMUX_UPLOAD=1 XDREMUX_BUILD_NO=3 tools/apple/upload_testflight.sh
```

The project itself stays ad-hoc signed; the script overrides one iOS archive to the developer
team's automatic signing (`XDREMUX_TEAM_ID`, default `W94G5B6VGC`), checks that the app and the
Share Extension are signed for the team with the App Group and carry `PrivacyInfo.xcprivacy`, then
exports for App Store Connect into `apps/apple/build/testflight/<version>-<build>/`. Nothing leaves
the Mac without `XDREMUX_UPLOAD=1`. App Store Connect refuses a build number it has already seen
for the same version, so pass a higher `XDREMUX_BUILD_NO` (or bump `CURRENT_PROJECT_VERSION`) for
every upload. Signing uses the Xcode account session, or an App Store Connect API key through
`ASC_KEY_PATH` / `ASC_KEY_ID` / `ASC_ISSUER_ID`. One-time setup: both App IDs
(`io.github.beetman.xdremux.swiftui`, `….swiftui.share`) with App Groups bound to
`group.io.github.beetman.xdremux.swiftui`, and an app record in App Store Connect.

TestFlight builds carry both encoders for now (`XDREMUX_APPLE_HEVC=vt+x265`, the script's default),
so testers get the 编码器 choice in Settings; this needs the vendored x265 checkout. Pass
`XDREMUX_APPLE_HEVC=vt` for the VideoToolbox-only variant. Either way the script refuses a core whose
`BUILD_RECORD.txt` names a different `hevc_backend`, and checks the archived binary for x265 (present
for `vt+x265`, absent for `vt`).

Keep the signed archive with its `dSYMs` directory. Each transfer framework slice carries its
own `XDRemuxTransferCore.framework.dSYM` alongside the framework in the XCFramework. Xcode copies
the device symbols into the iOS archive. Both packaging scripts check that the UUIDs match and
that the transfer entry point has source lines before exporting. When reusing an older XCFramework
without symbols, rebuild it with `tools/apple/build_transfer_xcframework.sh`.

## Language

Settings → 语言 / Language switches the UI between the device language, Simplified Chinese and English without a
restart. `Text` keys follow the `locale` environment set at the root of `ContentView`; strings built in model code go
through `L(_:)` (`App/Platform/L10n.swift`). To pull new keys into `App/Localizable.xcstrings`, run
`xcodebuild -exportLocalizations -project XDRemux.xcodeproj -localizationPath out -exportLanguage en -sdk iphonesimulator ARCHS=arm64`
and translate the untranslated units; a plain `xcodebuild build` does not update the catalog.

## Local network transfer

`⋯ → 局域网传输` sends photos to, and receives them from, another XDRemux or LocalSend device (LocalSend v2 over mTLS).
The core is `crates/xdremux-transfer-ffi`, packaged as a dynamic framework by
`tools/apple/build_transfer_xcframework.sh` (Rust 1.97.1; `XDREMUX_TRANSFER_SLICES="macos ios-sim"` for a dev box without
device signing). The Swift side is the `XDRemuxTransfer` package target; `swift test --filter XDRemuxTransferTests` runs a
loopback round trip, and `XDREMUX_TRANSFER_PEER=ip:port XDREMUX_TRANSFER_FILE=/path swift test --filter ExternalPeer`
sends one file (or several, `:`-separated) to a device that is receiving; `XDREMUX_TRANSFER_RECEIVE=ip:port swift test
--filter ExternalReceiver` is the other direction, a Mac that accepts every offer and copies the files into
`XDREMUX_TRANSFER_OUT`. Multicast discovery needs Apple's multicast
entitlement on a real iPhone; without it the page scans the /24 subnet on the LocalSend ports (automatically after a few
quiet seconds, or from the "扫描网段" button) and still takes a typed `IP:port`. The device name other peers see is
editable on the receive section; received photos can be saved to Photos (a still with a same-named `.mov`, or a `.pvt.zip` bundle as the Flutter app
sends it, becomes one Live Photo) or queued, singly or all at once. Besides the conversion list, the send section takes
files picked with "选择照片" (the system photo picker, photos and videos; a Live Photo is sent as its still + `.mov` under
the original name) or "选择文件".
