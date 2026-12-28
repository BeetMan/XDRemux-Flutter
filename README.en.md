# XDRemux

English | [简体中文](README.md)

XDRemux is a cross-platform photo conversion and workflow app. It converts ProXDR photos captured on OPPO, OnePlus, and realme devices into ISO/TS 21496-1 standard HDR HEIC files, converts supported Android and OpenHarmony Motion Photos into Apple Live Photo pairs, and supports eligible Portrait, Apple Photographic Styles, and OPPO ↔ Apple round-trip editing workflows.

All front-ends share a common **Rust image processing core**: a Flutter cross-platform app (Windows, macOS, Linux, Android, iOS, HarmonyOS), a **HarmonyOS ArkUI native app**, and an **Apple SwiftUI native app** (iOS / iPadOS / macOS). Source compatibility depends on the actual container structure and embedded resources in each file, not only the device model name.

[Website (xdremux.app)](https://xdremux.app) · [Latest Release](https://github.com/BeetMan/XDRemux-Flutter/releases/latest) · [Issues](https://github.com/BeetMan/XDRemux-Flutter/issues) · [Docs (Chinese)](docs/README.md) · [HarmonyOS Native](apps/harmony/README.md) · [Apple Native](apps/apple/README.md)

> [!IMPORTANT]
> Current releases: Flutter cross-platform **[v0.4.8 (0.4.8+42)](https://github.com/BeetMan/XDRemux-Flutter/releases/tag/v0.4.8)** ([release notes, Chinese](tools/installer/RELEASE_NOTES_v0.4.8.md)), HarmonyOS ArkUI Native **[0.5.5](https://github.com/BeetMan/XDRemux-Flutter/releases/tag/harmony-v0.5.5)**, and Apple SwiftUI Native **[0.1.2 (pre-release)](https://github.com/BeetMan/XDRemux-Flutter/releases/tag/apple-v0.1.2)** ([release notes, Chinese](tools/installer/RELEASE_NOTES_apple-v0.1.2.md)).
> Apple Photographic Styles, Portrait, and Live Photo features include experimental implementations; real-world behavior depends on the original photo structure, OS version, and target device. Always keep your originals and test on a small batch first.

**Version 1.5 is in development.** It adds a ColorOS 17-style photo library in Flutter, per-photo conversion settings and three-tab navigation in ArkUI. See the [development status](docs/operations/current-status.md) (in Chinese).

## Supported tasks

| Task | Result or capability |
| --- | --- |
| Convert ProXDR stills | Converts supported OPPO / OnePlus / realme LHDR and UHDR photos into ISO/TS 21496-1 HDR HEIC with canonical `tmap` metadata, in **OPPO Compatible** or **Apple Standard** mode. |
| Detect Huawei native HDR | Verified Mate 70 series native HDR photos are detected as already compatible and skipped by default; Photographic Styles, Portrait, or Motion Photo processing can still be applied on demand. |
| Convert Motion Photos | Detects supported Android / OPPO / HarmonyOS Motion Photos and exports still-only, split still + video, or matched Apple Live Photo pairs (`HEIC + MOV` or `.pvt`). |
| Add Apple Photographic Styles | Writes Photographic Styles (Styles 2) or Styles 3 (texture + film grain) in Apple Standard mode, including appending Styles to existing ISO HDR HEIC files and upgrading Styles 2 to Styles 3. |
| Convert Portrait depth | Builds Apple Portrait structures from real, readable OPPO rear/front depth data or verified Huawei Mate 70 portrait resources; never fabricates depth on ordinary photos. |
| OPPO ↔ Apple round-trip | Exports an Apple-editable copy, pairs the photo edited in Apple Photos back with the OPPO original, and restores vendor watermarks, camera metadata, and private tails as needed. |
| Batch processing & LAN transfer | Queue-based batch conversion with transactional publishing, checkpoint recovery, categorized output, detailed photo inspection, and built-in LAN transfer powered by LocalSend core. |

On macOS and iOS, the Rust core supports VideoToolbox hardware HEVC encoding with automatic fallback to software encoding on error; Android uses MediaCodec tile encoding, and Windows / Linux use statically linked x265. Before using editing features, see the [device compatibility matrix](docs/validation/device-compat-matrix.md) and [platform behavior matrix](docs/validation/platform-behavior-matrix.md) (Chinese).

## Download and install

Download official installers from GitHub Releases. Full sideloading, signing, and macOS authorization steps are documented in the [installation guide (Chinese)](docs/operations/installing.md):

| Platform / Edition | Package | Notes and requirements |
| --- | --- | --- |
| Windows x64 · Flutter | [0.4.8 Setup.exe](https://github.com/BeetMan/XDRemux-Flutter/releases/download/v0.4.8/XDRemux-Windows-0.4.8-Setup.exe) | Run the installer; no separate ffmpeg required. Windows ARM64 is not currently provided. |
| macOS · Apple Silicon · Flutter | [0.4.8 DMG](https://github.com/BeetMan/XDRemux-Flutter/releases/download/v0.4.8/XDRemux-macOS-0.4.8.dmg) | Drag `XDRemux Flutter.app` to Applications (coexists with native `XDRemux.app`). Intel Mac conversion is not supported in this build. |
| Linux x64 · Flutter (Preview) | [0.4.8 AppImage](https://github.com/BeetMan/XDRemux-Flutter/releases/download/v0.4.8/XDRemux-Linux-0.4.8-x64.AppImage) · [tar.gz](https://github.com/BeetMan/XDRemux-Flutter/releases/download/v0.4.8/XDRemux-Linux-0.4.8-x64.tar.gz) | Make the AppImage executable and run it, or extract the tarball and run `./run.sh` / `./install.sh`. Requires GTK3 and glibc ≥ 2.35 (Ubuntu 22.04+). |
| Android ARM64 · Flutter | [0.4.8 APK](https://github.com/BeetMan/XDRemux-Flutter/releases/download/v0.4.8/XDRemux-Android-0.4.8.apk) | Android API 24+. Over-installable with the same signature; 32-bit and x86_64 devices are not supported. |
| iOS · Flutter | [0.4.8 unsigned IPA](https://github.com/BeetMan/XDRemux-Flutter/releases/download/v0.4.8/XDRemux-iOS-0.4.8-unsigned.ipa) | iOS 15+, display name `XDRemux Flutter` (keeps `io.github.beetman.xdremux`). Requires self-signing and sideloading. |
| HarmonyOS · Flutter | [0.4.8 unsigned HAP](https://github.com/BeetMan/XDRemux-Flutter/releases/download/v0.4.8/XDRemux-HarmonyOS-0.4.8-unsigned.hap) | Profile / AOT (`debug:true`), display name `XDRemux Flutter`. Requires development signing; see export limitations below. |
| HarmonyOS · ArkUI Native | [0.5.5 unsigned HAP](https://github.com/BeetMan/XDRemux-Flutter/releases/download/harmony-v0.5.5/XDRemux-HarmonyOS-Native-0.5.5-unsigned.hap) | Debug (`debug:true`) with Release-optimized Rust core. Requires HarmonyOS 7 / API 26+ and development signing. |
| macOS · Apple Silicon · SwiftUI Native (Pre-release) | [0.1.2 DMG](https://github.com/BeetMan/XDRemux-Flutter/releases/download/apple-v0.1.2/XDRemux-Apple-macOS-0.1.2.dmg) | macOS 14+, signed with Developer ID (`W94G5B6VGC`) and Apple-notarized. Drag to Applications and open directly. |
| iOS / iPadOS · SwiftUI Native (Pre-release) | [0.1.2 unsigned IPA](https://github.com/BeetMan/XDRemux-Flutter/releases/download/apple-v0.1.2/XDRemux-Apple-iOS-0.1.2-unsigned.ipa) | iOS 17+, available via [TestFlight](https://testflight.apple.com/join/hPrW1UWn) or self-signed sideloading. Share Extension requires App Group entitlement when re-signing. |

- **macOS Gatekeeper & quarantine**: The Apple SwiftUI native DMG (`XDRemux.app`) is Developer ID signed and notarized. The Flutter macOS build (`XDRemux Flutter.app`) is unsigned/unnotarized. After dragging it to Applications and verifying the download source, use the "Open Privacy & Security" shortcut in the DMG to click "Open Anyway", or run:

```bash
sudo xattr -rd com.apple.quarantine "/Applications/XDRemux Flutter.app"
```

This only clears the quarantine attribute on the app bundle; Photos and file permissions are still granted separately through macOS prompts.

- **Sideloading and coexistence**: The iOS and HarmonyOS packages are unsigned and cannot be installed like regular store apps. Both HarmonyOS HAP files require development signing with a certificate and profile matching the bundle ID and target device. Flutter and native editions use distinct bundle IDs (`.arkui` on HarmonyOS, `.swiftui` on Apple), so they can coexist on the same device but cannot share signing profiles.
- **Linux preview status**: Linux x64 packages are built and verified in release workflows, but remain preview builds and are not fully validated across all distributions and desktop environments.

## Output modes and workflow

### Two output modes

The two output modes target different photo ecosystems rather than different image quality tiers:

| Output mode | Intended use |
| --- | --- |
| **OPPO Compatible** | Keep managing photos in OPPO / OnePlus / realme Gallery; optionally preserves camera metadata, vendor private tails, and re-editing data. |
| **Apple Standard** | Targeted at Apple Photos and standard ISO HDR workflows; omits OPPO private tails and optionally writes Photographic Styles or Portrait editing data when supported. |

ProXDR conversion supports both LHDR and UHDR containers and writes canonical `62/142`-byte ISO/TS 21496-1 `tmap` items. Whether HDR triggers and whether re-editing remains available still depends on the receiving OS and gallery app.

### Queue workflow

The Flutter app centers on a conversion queue with checkpoint recovery, categorized output, completion notifications, and Chinese / English UI:

1. **Import photos**: Pick HEIC, HEIF, or JPEG files via system pickers, drag-and-drop on desktop, or system Share Sheet where supported.
2. **Inspect details**: Review format, dimensions, EXIF, HDR type, capture mode, OPPO private metadata, and detected Motion Photo tracks.
3. **Choose options**: Pick the output mode and enable Photographic Styles, Portrait, or Motion Photo options as needed.
4. **Convert**: Track progress in the queue, retry failed items individually, or re-run with updated settings.
5. **Export or transfer**: Write to an output folder on desktop, save to the photo library or share originals on Android / iOS, or send directly over LAN with built-in LocalSend transfer.

### Screenshots

| Windows | macOS | Linux (Preview) |
| --- | --- | --- |
| ![Windows main UI](screenshots/windows.png) | ![macOS main UI](screenshots/macos.png) | ![Linux main UI](screenshots/linux.png) |

| Android | iOS |
| --- | --- |
| ![Android main UI](screenshots/android.jpg) | ![iOS main UI](screenshots/ios.jpg) |

<details>
<summary>iPhone Duo layout adaptation</summary>

On iPhone Duo (`iPhone19,4`, iOS 27.1), the system reserves an 84pt vertical bar along the side edge (`UITraitCollection.verticalBarEdge == trailing`). XDRemux places tool actions inside this bar while keeping the main content laid out at 382pt, adapting primary action placement to queue length and fold state. When unfolded, the queue switches to a multi-column grid (2 columns in portrait, 3 in landscape) and follows the vertical bar if it moves to the leading edge in landscape.

| Folded · Empty queue | Folded · Queue ≥ 4 |
| --- | --- |
| ![Folded portrait](screenshots/duo-folded.png) | ![Folded portrait with floating action](screenshots/duo-folded-queue.png) |

| Unfolded · Portrait (669×951) | Unfolded · Landscape (951×669) |
| --- | --- |
| ![Unfolded portrait](screenshots/duo-unfolded-portrait.png) | ![Unfolded landscape](screenshots/duo-unfolded-landscape.png) |

</details>

## Apple editing features

All product conversions run through the shared Rust engine; the legacy Swift conversion backend switch is no longer offered.

### Photographic Styles

Under **Apple Standard** output, XDRemux can write Photographic Styles editing structures so supported Apple Photos versions and devices can continue adjusting the photo:

- **Photographic Styles (Styles 2)**: Writes full style editing metadata rather than baking in a static filter.
- **Photographic Styles 3 (Texture + Film Grain)**: Adds texture, film grain, and halation editing structures on top of base Photographic Styles.
- **Incremental upgrades & standard photos**: Existing ISO HDR HEIC files can have Styles 2 or 3 appended, and existing Styles 2 files can be upgraded to Styles 3 while preserving their HDR gain map. Ordinary HEIC / HEIF / JPEG files can also be re-encoded into a full Styles container.

Known limits:

- OPPO ProXDR uses the HDR conversion path and verified Huawei native HDR uses a dedicated preservation path; other ordinary photos rebuilt for Styles output SDR + Styles without guaranteed HDR gain map preservation.
- Semantic segmentation mattes for ordinary photos still include placeholder data and skin-smoothing effects are incomplete; this does not match Apple's native subject segmentation.
- Some non-Standard style tuning parameters are not yet supported, and results are not claimed to be pixel-identical to native Apple captures.

### Portrait depth conversion

Portrait conversion relies strictly on real, readable depth data embedded in the original file and never synthesizes depth from plain photos.

- **OPPO Portrait**: Supports rear-camera portraits with `rear.depth` and front-camera portraits with supported `front.depth` / calibration data (HEIC and JPEG), including ColorOS 17.24 landscape layout, front-camera mirroring, and master watermark border restoration. Rear portrait conversion prefers the unblurred, uncropped `src.image` base combined with per-photo depth calibration to build Apple Portrait structures. **Portrait blur usually needs to be toggled on manually in Apple Photos.** If `src.image` is unavailable, conversion falls back to the primary image; without supported depth data, portrait conversion is skipped.
- **Huawei Portrait**: Supports the verified **Mate 70 portrait HEIC → Apple Portrait** path (disparity, focus region, portrait lighting, and subject matte) with optional Photographic Styles. Support is based on tested Mate 70 original samples and does not claim coverage of every Huawei model or mode. See the [portrait pipeline doc (Chinese)](docs/modules/portrait-pipeline.md).

## Motion Photos and Live Photos

XDRemux detects supported OPPO / Android Motion Photos (Android V1 / legacy MicroVideo, HEIF `mpvd`, OPPO LPEX) and verified Huawei OpenHarmony appended-video Motion Photos, inspects video specs, duration, and audio tracks, and offers these output modes.

- **Android Motion Photo** saves the still and main video in one file. Choose **Keep original** to avoid re-encoding. With **JPEG**, HEIC stills with a supported gain map become dual-layer HDR JPEGs. Ordinary HEIC stills become SDR JPEGs. Review each photo’s format and quality before exporting. [Gallery targets and examples](docs/validation/v1.5.0-b11-android-motion.md)
- **Still only**: Extracts and converts only the still image.
- **Still + Video**: Splits the still and video into separate files (including trimming vendor tail bytes on ColorOS 17.24 MP4 streams) without Apple pairing metadata.
- **Live Photo pair**: Uses transactional publish/rollback to generate a paired `HEIC + MOV` (with matching content identifier and still-image timestamp) or a `.pvt` bundle for Apple Photos import.

**A Live Photo pair consists of two files (`HEIC + MOV`), not a single HEIC.** Platform saving and transfer behavior:

| Platform | Saving and transfer behavior |
| --- | --- |
| iOS · Flutter / SwiftUI Native | Saves the still and paired video as a single Live Photo asset via PhotoKit (requires Photos add permission). |
| Android · Flutter | Saves separate HEIF + MOV files or shares both originals together; Android galleries are not guaranteed to play them as native Motion Photos. |
| Windows / macOS · Flutter & macOS Native | Keeps the paired files in the output directory for import into macOS Photos; file presence does not guarantee every receiver recognizes the pair. |
| HarmonyOS · Flutter | Unified gallery saving (including plain stills) and two-file sharing are not yet wired up; use the HarmonyOS Native app for paired exports. |
| HarmonyOS · ArkUI Native | Exports paired `HEIC + MOV` documents from the queue; this uses document export rather than iOS PhotoKit. |

When transferring to an iPhone, do not send only the still image, and avoid messengers or channels that re-encode or strip metadata. Selecting both files in the iOS Files app does not guarantee automatic Live Photo assembly; a verified path is importing the pair into macOS Photos and AirDropping to iPhone.

## Huawei HDR and round-trip workflow

### Huawei native HDR

Verified Mate 70 series native HDR photos already carry standard gain maps and are flagged as "No conversion needed" by default to keep the original untouched. Enable Photographic Styles, Portrait, or Motion Photo processing only when you need those transformations. XMAGE `xtstyle` is currently read-only diagnostics and is not semantically mapped to Apple Photographic Styles. See the [Huawei support plan (Chinese)](docs/plans/huawei-to-apple-plan.md).

### OPPO ↔ Apple round-trip workflow

If you shoot on OPPO, want to edit on iPhone, and bring the result back to OPPO Gallery:

1. Keep the original OPPO photo and generate an Apple-editable copy.
2. Send the copy to iPhone and adjust Photographic Styles or Portrait effects in Apple Photos.
3. Bring the edited photo back to XDRemux and pair it with the original OPPO photo.
4. Restore the original watermark, OPPO metadata, and private tail as needed, then export in **OPPO Compatible** or **Apple Standard** mode.

![OPPO to Apple round-trip workflow](https://github.com/user-attachments/assets/bc4cda3d-16b7-4776-a848-c6e1081429c6)

Keep the original photo as the source of truth until your round-trip is complete. Re-editing and saving a compatible file inside OPPO Gallery can still drop the HDR gain map.

## Platforms and native apps

All apps share the `xdremux/rust/` conversion core and the `crates/xdremux-transfer/` LAN transfer core (based on LocalSend), while integrating import, preview, library export, and background execution natively per platform:

- **Flutter cross-platform (`apps/flutter/`, v0.4.8)**:
  - **Windows**: Native drag-and-drop; thumbnails use Windows WIC alongside Rust primary preview and codec diagnostics (a system preview failure does not mean Rust conversion will fail).
  - **macOS**: Rust core with VideoToolbox hardware encoding and ImageIO preview; current release DMG targets Apple Silicon only.
  - **Linux (Preview)**: GTK drag-and-drop, CLI file arguments, XDG Desktop Portal pickers, and statically linked x265; system tray and desktop notifications are not yet integrated.
  - **Android**: System document picker, Share Sheet intake, gallery saving, and foreground-service background conversion (still subject to OEM battery policies).
  - **iOS**: Photos, Files, and Share Extension import, VideoToolbox encoding, and PhotoKit Live Photo saving; distributed as an unsigned IPA for sideloading.
  - **HarmonyOS (Flutter)**: Uses the adapted HarmonyOS Flutter SDK for pickers and single-file sharing; unified gallery saving and paired sharing remain unimplemented.
- **HarmonyOS ArkUI Native ([`apps/harmony/`](apps/harmony/README.md), 0.5.5)**: Targets HarmonyOS 7 / API 26+ with a native four-tab UI (Gallery, Queue, Transfer, Settings), hold-to-compare SDR preview, and paired document export. Uses independent bundle ID `io.github.beetman.xdremux.arkui`.
- **Apple SwiftUI Native ([`apps/apple/`](apps/apple/README.md), 0.1.2 pre-release)**: Single multiplatform SwiftUI project for iOS / iPadOS 17+ and macOS 14+ (plus the `xdremux` macOS CLI), featuring a full-screen viewer, press-to-compare SDR, auto-save to Photos, macOS Flutter checkpoint compatibility, and LAN transfer. Uses independent bundle ID `io.github.beetman.xdremux.swiftui`, with a notarized macOS DMG, TestFlight beta, and unsigned iOS IPA.

> [!NOTE]
> Each front-end publishes on its own release tag and version track (`harmony-v0.5.5` and `apple-v0.1.2` do not mean the cross-platform Flutter line is at those versions). Sharing the Rust core does not mean on-device verification on one front-end covers the others.

## Limitations and notes

- **Keep original files**: Always import originals that have not been compressed or re-encoded by messaging apps or gallery exports, as private tails, depth maps, and motion videos are easily stripped.
- **Structure-dependent support**: Accepting HEIC / HEIF / JPEG in the picker does not mean every file with those extensions supports every conversion path.
- **HEVC decode coverage**: The pure-Rust decode path does not yet support 4:2:2 or 4:4:4 HEVC; some iPhone HEIC screenshots may fail. See the [SDR decode coverage plan (Chinese)](docs/plans/sdr-decode-platform-coverage.md).
- **Sample-based verification**: Passing verified samples is not a blanket guarantee for every device, firmware version, or gallery update from that vendor.

When reporting an issue, please include your platform, device model, OS and app version, selected options, error message, and a reproducible original sample (review location/privacy metadata before sharing).

## Code and documentation

Standard Flutter builds are pinned to **Flutter 3.50.3 / Dart 3.14.3** (see `apps/flutter/.fvmrc`); HarmonyOS Flutter uses its dedicated adapted SDK. Linux desktop builds require clang, cmake, ninja, pkg-config, GTK3, libayatana-appindicator, libnotify, and statically linked x265 4.2 against a glibc 2.35 baseline (see [tools/linux/README.md](tools/linux/README.md)).

### Documentation index

Technical documentation under `docs/` is primarily written in Chinese (`apps/apple/README.md` is in English):

| Document | Use it for |
| --- | --- |
| [Documentation index](docs/README.md) | Architecture, data flow, FFI contract, format reverse engineering, and Rust modules. |
| [Current status](docs/operations/current-status.md) | Published release audit, recent main-branch changes, branch map, and active priorities. |
| [Installation guide](docs/operations/installing.md) | Platform authorization, development signing, and sideloading instructions. |
| [Building guide](docs/operations/building.md) | Building Rust, x265, Flutter, Linux desktop, and HarmonyOS targets. |
| [Releasing guide](docs/operations/releasing.md) | Packaging workflows, signing boundaries, and release verification. |
| [Conformance suite](docs/testing/conformance-suite.md) | Structural validation, golden corpus, and sample regression tests. |
| [Device compatibility matrix](docs/validation/device-compat-matrix.md) | Verified device samples, platform evidence, and known issues. |
| [HarmonyOS native README](apps/harmony/README.md) | ArkUI native build, local signing, installation, and release notes. |
| [Apple native README](apps/apple/README.md) | SwiftUI project layout, XCFramework build, macOS CLI, and packaging. |

### Repository layout

| Path | Purpose |
| --- | --- |
| `xdremux/rust/` | Shared Rust imaging core, container parsing, Styles / Portrait / Motion Photo, and C FFI |
| `crates/` | Shared Rust support crates (including the LocalSend-based LAN transfer core) |
| `apps/flutter/` | Cross-platform Flutter app and six-platform integrations |
| `apps/apple/` | Native Apple SwiftUI app (iOS / iPadOS / macOS), `XDRemuxKit`, and macOS CLI |
| `apps/harmony/` | Native HarmonyOS ArkUI app |
| `tests/conformance/` | Conformance and structural regression tests |
| `docs/` | Technical docs, format research, roadmaps, and validation reports |
| `tools/` | Multi-platform build, signing, installer, and release scripts |

## Acknowledgments and license

This project is a cross-platform port and multi-client evolution built upon the research and original implementation of [21Z121Z1/XDRemux](https://github.com/21Z121Z1/XDRemux). Thanks to the upstream author and everyone who contributed real-device samples, testing, and feedback.

Source code in this repository is licensed under **[GPL-3.0-only](LICENSE)**. Details on historical releases, upstream-derived modules, third-party licenses (including GPL-2.0-or-later x265 and Apache-2.0 LocalSend core), and binary redistribution terms are documented in [LICENSING.md](LICENSING.md). Paths involving Apple private frameworks are intended for macOS / iOS sideloading research only and are not for App Store distribution.

## Star History

<a href="https://www.star-history.com/?repos=beetman%2Fxdremux-flutter&type=date&legend=top-left">
 <picture>
   <source media="(prefers-color-scheme: dark)" srcset="https://api.star-history.com/chart?repos=beetman/xdremux-flutter&type=date&theme=dark&legend=top-left" />
   <source media="(prefers-color-scheme: light)" srcset="https://api.star-history.com/chart?repos=beetman/xdremux-flutter&type=date&legend=top-left" />
   <img alt="Star History Chart" src="https://api.star-history.com/chart?repos=beetman/xdremux-flutter&type=date&legend=top-left" />
 </picture>
</a>
