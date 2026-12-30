/// Dart model equivalents of the macOS SwiftUI data types for XDRemux.
library;

import 'dart:io';

import '../l10n/l10n.dart';
import 'android_motion.dart';
import 'oppo_tail_details.dart';
import 'xiaomi_private_details.dart';
import 'styles3_options.dart';

export 'android_motion.dart';
export 'styles3_options.dart';

// ---------------------------------------------------------------------------
// Enums (mirror Swift Family / OppoCompatibility / InputProcessingBranch)
// ---------------------------------------------------------------------------

enum Family {
  auto,
  x6,
  x7;

  String get appTitle {
    switch (this) {
      case Family.auto:
        return t('自动', 'Auto');
      case Family.x6:
        return 'X6';
      case Family.x7:
        return 'X7';
    }
  }
}

/// Conversion implementation.
///
/// Product conversions use Rust. [ConversionBackend.swift] remains for the
/// in-process research lab and is not offered as a user-selectable engine.
enum ConversionBackend {
  rust,
  swift;

  String get appTitle {
    switch (this) {
      case ConversionBackend.rust:
        return t('Rust（推荐）', 'Rust (recommended)');
      case ConversionBackend.swift:
        return 'Swift';
    }
  }
}

/// High-level output target. Independent from the conversion engine: Rust
/// produces both the OPPO-compatible file and the Apple-standard file.
enum OutputMode {
  oppo,
  apple;

  String get appTitle {
    switch (this) {
      case OutputMode.oppo:
        return t('OPPO 兼容', 'OPPO Compatible');
      case OutputMode.apple:
        return t('Apple 标准', 'Apple Standard');
    }
  }

  String get appHelp {
    switch (this) {
      case OutputMode.oppo:
        return t(
          '兼容 OPPO/一加相册的标准文件格式，保留兼容信息和相机附加信息，便于继续编辑。',
          'Standard format compatible with OPPO/OnePlus Gallery. Keeps compatibility metadata and camera extras for further editing.',
        );
      case OutputMode.apple:
        return t(
          '面向 Apple 照片的兼容文件格式，支持继续调节摄影风格。',
          'Apple Photos-compatible format that supports further Photographic Styles adjustments.',
        );
    }
  }
}

/// Output image container format. Independent of target platform; HEIC stays
/// default and preserves existing configs. Dual-layer HDR JPEG re-encodes
/// primary and gain map as 8-bit quality-95 JPEGs (lossy).
enum OutputContainer {
  heic,
  jpeg;

  String get wire => name;

  String get extension => this == OutputContainer.jpeg ? 'jpg' : 'heic';

  String get appTitle {
    switch (this) {
      case OutputContainer.heic:
        return t('HEIC（默认）', 'HEIC (Default)');
      case OutputContainer.jpeg:
        return t('HDR JPEG（有损）', 'HDR JPEG (Lossy)');
    }
  }

  String get appHelp {
    switch (this) {
      case OutputContainer.heic:
        return t(
          '保留原图 HEVC 主图与完整 HDR / 摄影风格 / 人像兼容能力。',
          'Preserves original HEVC primary and full HDR / Photographic Styles / Portrait compatibility.',
        );
      case OutputContainer.jpeg:
        return t(
          '输出 8 位双层 ISO 21496-1 HDR JPEG（质量 95，有损），便于跨平台分享；不支持摄影风格、人像图层与 OPPO 私有尾部。',
          'Exports an 8-bit dual-layer ISO 21496-1 HDR JPEG (quality 95, lossy) for sharing; incompatible with Styles, Portrait layers, and OPPO private tails.',
        );
    }
  }
}

/// Unified 3-way output target shown in Settings, mapping cleanly to the
/// underlying `(OutputMode, OutputContainer)` pair without breaking legacy
/// saved configs or the Rust pipeline JSON schema.
enum OutputTarget {
  oppoHeic,
  appleHeic,
  hdrJpeg;

  String get appTitle {
    switch (this) {
      case OutputTarget.oppoHeic:
        return t('OPPO 兼容 HEIC', 'OPPO Compatible HEIC');
      case OutputTarget.appleHeic:
        return t('Apple 标准 HEIC', 'Apple Standard HEIC');
      case OutputTarget.hdrJpeg:
        return 'ISO HDR JPEG';
    }
  }

  String get appHelp {
    switch (this) {
      case OutputTarget.oppoHeic:
        return t(
          'HEIC 输出：兼容 OPPO/一加相册，保留兼容标记与相机附加信息以便继续编辑。',
          'HEIC output: compatible with OPPO/OnePlus Gallery, keeping compatibility metadata and camera extras.',
        );
      case OutputTarget.appleHeic:
        return t(
          'HEIC 输出：面向 Apple 照片的标准格式，支持继续调节摄影风格与人像模式。',
          'HEIC output: standard Apple Photos format supporting Photographic Styles and Portrait mode.',
        );
      case OutputTarget.hdrJpeg:
        return t(
          '双层 ISO 21496-1 HDR JPEG（8 位有损，质量可调）：跨平台通用，同时兼容 Apple 与 Android/OPPO 相册；不支持摄影风格、人像图层与 OPPO 私有尾部。',
          'Dual-layer ISO 21496-1 HDR JPEG (8-bit lossy, adjustable quality): universal across Apple and Android/OPPO; does not carry Styles, Portrait layers, or OPPO private tails.',
        );
    }
  }
}

/// Per-card handling for Apple Live Photo pairs (HEIC + MOV) in the main
/// conversion queue.
enum AppleLivePhotoMode {
  /// Preserve as Apple Live Photo (`HEIC + MOV` or `.pvt`): the still runs
  /// through the normal HEIC pipeline (including Photographic Styles 2/3 when
  /// enabled), and the paired MOV gets matching style companion tracks when
  /// needed.
  appleLivePhoto,

  /// Export one Android-readable Google Motion Photo HEIC (`*_MP.heic`),
  /// preserving compressed HEVC still and original MOV losslessly.
  googleHeic,

  /// Export one Android-readable Google Motion Photo dual-layer HDR JPEG
  /// (`*_MP.jpg`, lossy JPEG + original MOV) for Google Photos HDR playback.
  googleJpeg,

  /// Ignore the paired MOV and treat the HEIC as an ordinary still photo.
  stillOnly;

  String? get rustTarget {
    switch (this) {
      case AppleLivePhotoMode.googleHeic:
        return 'google-heic';
      case AppleLivePhotoMode.googleJpeg:
        return 'google-jpeg';
      case AppleLivePhotoMode.appleLivePhoto:
      case AppleLivePhotoMode.stillOnly:
        return null;
    }
  }

  String get displayName {
    switch (this) {
      case AppleLivePhotoMode.appleLivePhoto:
        return t('Apple 实况（保留）', 'Apple Live Photo');
      case AppleLivePhotoMode.googleHeic:
        return t('Google HEIC（无损）', 'Google HEIC (Lossless)');
      case AppleLivePhotoMode.googleJpeg:
        return t('Google JPEG（HDR 有损）', 'Google JPEG (HDR Lossy)');
      case AppleLivePhotoMode.stillOnly:
        return t('仅静帧', 'Still only');
    }
  }
}

/// Default policy for Apple Live Photo pairs (`HEIC + MOV`) in Settings.
enum AppleLivePhotoDefaultPolicy {
  /// Automatically follow the active [OutputTarget]:
  /// - Apple HEIC → [AppleLivePhotoMode.appleLivePhoto]
  /// - OPPO HEIC → [AppleLivePhotoMode.googleHeic]
  /// - Universal HDR JPEG → [AppleLivePhotoMode.googleJpeg]
  auto,
  appleLivePhoto,
  googleHeic,
  googleJpeg,
  stillOnly;

  String get displayName {
    switch (this) {
      case AppleLivePhotoDefaultPolicy.auto:
        return t('自动（跟随输出目标）', 'Auto (follow output target)');
      case AppleLivePhotoDefaultPolicy.appleLivePhoto:
        return AppleLivePhotoMode.appleLivePhoto.displayName;
      case AppleLivePhotoDefaultPolicy.googleHeic:
        return AppleLivePhotoMode.googleHeic.displayName;
      case AppleLivePhotoDefaultPolicy.googleJpeg:
        return AppleLivePhotoMode.googleJpeg.displayName;
      case AppleLivePhotoDefaultPolicy.stillOnly:
        return AppleLivePhotoMode.stillOnly.displayName;
    }
  }
}

/// Per-photo Apple Live Photo handling choice.
///
/// A null override on a queue item means "inherit the global default policy".
/// This enum is intentionally tri-state at the selection level: unlike a null
/// override, [followOutputTarget] is an explicit per-photo choice and keeps
/// following this photo's output target even when the global policy is pinned
/// to one concrete mode.
enum AppleLivePhotoModeSelection {
  followOutputTarget,
  appleLivePhoto,
  googleHeic,
  googleJpeg,
  stillOnly;

  /// Resolve this selection against the photo's edited output target.
  AppleLivePhotoMode resolve(OutputTarget target) {
    switch (this) {
      case AppleLivePhotoModeSelection.followOutputTarget:
        return switch (target) {
          OutputTarget.appleHeic => AppleLivePhotoMode.appleLivePhoto,
          OutputTarget.oppoHeic => AppleLivePhotoMode.googleHeic,
          OutputTarget.hdrJpeg => AppleLivePhotoMode.googleJpeg,
        };
      case AppleLivePhotoModeSelection.appleLivePhoto:
        return AppleLivePhotoMode.appleLivePhoto;
      case AppleLivePhotoModeSelection.googleHeic:
        return AppleLivePhotoMode.googleHeic;
      case AppleLivePhotoModeSelection.googleJpeg:
        return AppleLivePhotoMode.googleJpeg;
      case AppleLivePhotoModeSelection.stillOnly:
        return AppleLivePhotoMode.stillOnly;
    }
  }

  /// The equivalent selection for a global default policy.
  static AppleLivePhotoModeSelection fromDefaultPolicy(
    AppleLivePhotoDefaultPolicy policy,
  ) {
    switch (policy) {
      case AppleLivePhotoDefaultPolicy.auto:
        return AppleLivePhotoModeSelection.followOutputTarget;
      case AppleLivePhotoDefaultPolicy.appleLivePhoto:
        return AppleLivePhotoModeSelection.appleLivePhoto;
      case AppleLivePhotoDefaultPolicy.googleHeic:
        return AppleLivePhotoModeSelection.googleHeic;
      case AppleLivePhotoDefaultPolicy.googleJpeg:
        return AppleLivePhotoModeSelection.googleJpeg;
      case AppleLivePhotoDefaultPolicy.stillOnly:
        return AppleLivePhotoModeSelection.stillOnly;
    }
  }

  /// The equivalent fixed-mode selection, or null when [mode] is null.
  static AppleLivePhotoModeSelection? fromMode(AppleLivePhotoMode? mode) {
    if (mode == null) return null;
    return switch (mode) {
      AppleLivePhotoMode.appleLivePhoto =>
        AppleLivePhotoModeSelection.appleLivePhoto,
      AppleLivePhotoMode.googleHeic => AppleLivePhotoModeSelection.googleHeic,
      AppleLivePhotoMode.googleJpeg => AppleLivePhotoModeSelection.googleJpeg,
      AppleLivePhotoMode.stillOnly => AppleLivePhotoModeSelection.stillOnly,
    };
  }

  /// Parse a checkpoint wire value. `auto` is accepted as the legacy synonym
  /// for an explicit follow-target choice.
  static AppleLivePhotoModeSelection? tryParse(String? value) {
    if (value == null || value.isEmpty) return null;
    if (value == 'auto') return AppleLivePhotoModeSelection.followOutputTarget;
    for (final selection in values) {
      if (selection.name == value) return selection;
    }
    return null;
  }

  String get displayName {
    switch (this) {
      case AppleLivePhotoModeSelection.followOutputTarget:
        return t('跟随输出目标', 'Follow output target');
      case AppleLivePhotoModeSelection.appleLivePhoto:
        return AppleLivePhotoMode.appleLivePhoto.displayName;
      case AppleLivePhotoModeSelection.googleHeic:
        return AppleLivePhotoMode.googleHeic.displayName;
      case AppleLivePhotoModeSelection.googleJpeg:
        return AppleLivePhotoMode.googleJpeg.displayName;
      case AppleLivePhotoModeSelection.stillOnly:
        return AppleLivePhotoMode.stillOnly.displayName;
    }
  }
}

/// Watermark handling for the Apple/OPPO round-trip workflow.
///
/// `isolate` currently keeps the visible raster watermark but prevents the
/// recognized OPPO watermark metadata from entering the Apple Styles path.
/// Full raster removal remains an experimental follow-up.
enum AppleWatermarkPolicy {
  preserve,
  isolate;

  String get appTitle {
    switch (this) {
      case AppleWatermarkPolicy.preserve:
        return t('保留水印', 'Preserve watermark');
      case AppleWatermarkPolicy.isolate:
        return t('隔离水印元数据（实验性）', 'Isolate watermark metadata (experimental)');
    }
  }

  String get appHelp {
    switch (this) {
      case AppleWatermarkPolicy.preserve:
        return t(
          'Apple 照片编辑副本保留当前水印；回传后仍可按设置恢复 OPPO 原始照片中的原机水印。',
          'The Apple Photos edit copy keeps the current watermark; after round-trip the original watermark can still be restored from the OPPO source.',
        );
      case AppleWatermarkPolicy.isolate:
        return t(
          '不把 OPPO 水印私有元数据写入 Apple 照片摄影风格；已经烘焙进画面的水印暂不会被擦除。',
          'Do not write OPPO private watermark metadata into Apple Photographic Styles; watermarks already baked into pixels are not removed yet.',
        );
    }
  }
}

/// Runtime capability snapshot for the conversion backends.
///
/// Swift capability flags remain for the in-process research lab. Product
/// conversion does not offer a Swift engine.
class BackendCapabilities {
  final bool rustAvailable;
  final bool swiftVisible;
  final bool swiftAvailable;
  final bool swiftStandardHdr;
  final bool swiftAppleFeatures;
  final bool swiftPhotographicStyles;
  final bool swiftPortrait;
  final bool swiftPortraitResearch;
  final String swiftUnavailableReason;
  final String swiftAppleFeaturesUnavailableReason;

  const BackendCapabilities({
    required this.rustAvailable,
    required this.swiftVisible,
    required this.swiftAvailable,
    required this.swiftStandardHdr,
    required this.swiftAppleFeatures,
    this.swiftPhotographicStyles = false,
    this.swiftPortrait = false,
    this.swiftPortraitResearch = false,
    required this.swiftUnavailableReason,
    this.swiftAppleFeaturesUnavailableReason = '',
  });

  factory BackendCapabilities.forCurrentPlatform() {
    final apple = Platform.isMacOS || Platform.isIOS;
    return BackendCapabilities(
      rustAvailable: true,
      swiftVisible: apple,
      swiftAvailable: false,
      swiftStandardHdr: false,
      swiftAppleFeatures: false,
      swiftPhotographicStyles: false,
      swiftPortrait: false,
      swiftPortraitResearch: false,
      swiftUnavailableReason: apple
          ? t(
              '当前构建未通过 Swift Core capability 验证；当前版本不会启动 Swift CLI。',
              'This build did not pass the Swift Core capability probe; the Swift CLI is not launched in this version.',
            )
          : t(
              'Swift 后端仅支持 macOS/iOS。',
              'The Swift backend is only available on macOS/iOS.',
            ),
      swiftAppleFeaturesUnavailableReason: t(
        'Apple 功能仍需 macOS 原生工具链和样例验证；当前版本保持关闭。',
        'Apple features still need the macOS native toolchain and sample validation; disabled in this version.',
      ),
    );
  }

  bool isVisible(ConversionBackend backend) {
    return backend == ConversionBackend.rust || swiftVisible;
  }

  bool isAvailable(ConversionBackend backend) {
    return backend == ConversionBackend.rust ? rustAvailable : swiftAvailable;
  }

  String statusFor(ConversionBackend backend) {
    if (isAvailable(backend)) return t('可用', 'Available');
    return backend == ConversionBackend.swift
        ? swiftUnavailableReason
        : t('Rust 核心不可用', 'Rust core unavailable');
  }

  BackendCapabilities copyWith({
    bool? rustAvailable,
    bool? swiftVisible,
    bool? swiftAvailable,
    bool? swiftStandardHdr,
    bool? swiftAppleFeatures,
    bool? swiftPhotographicStyles,
    bool? swiftPortrait,
    bool? swiftPortraitResearch,
    String? swiftUnavailableReason,
    String? swiftAppleFeaturesUnavailableReason,
  }) {
    return BackendCapabilities(
      rustAvailable: rustAvailable ?? this.rustAvailable,
      swiftVisible: swiftVisible ?? this.swiftVisible,
      swiftAvailable: swiftAvailable ?? this.swiftAvailable,
      swiftStandardHdr: swiftStandardHdr ?? this.swiftStandardHdr,
      swiftAppleFeatures: swiftAppleFeatures ?? this.swiftAppleFeatures,
      swiftPhotographicStyles:
          swiftPhotographicStyles ?? this.swiftPhotographicStyles,
      swiftPortrait: swiftPortrait ?? this.swiftPortrait,
      swiftPortraitResearch:
          swiftPortraitResearch ?? this.swiftPortraitResearch,
      swiftUnavailableReason:
          swiftUnavailableReason ?? this.swiftUnavailableReason,
      swiftAppleFeaturesUnavailableReason:
          swiftAppleFeaturesUnavailableReason ??
          this.swiftAppleFeaturesUnavailableReason,
    );
  }
}

enum OppoCompatMode {
  auto,
  on,
  tail,
  iso,
  isoNoLocal,
  isoGraph,
  off;

  String get appTitle {
    switch (this) {
      case OppoCompatMode.auto:
        return t('自动', 'Auto');
      case OppoCompatMode.on:
        return t('OPPO 兼容', 'OPPO Compatible');
      case OppoCompatMode.tail:
        return t('OPPO 兼容 + 完整附加信息', 'OPPO Compatible + full extras');
      case OppoCompatMode.iso:
        return t('标准 ISO', 'Standard ISO');
      case OppoCompatMode.isoNoLocal:
        return t('标准 ISO（无本地标记）', 'Standard ISO (no local marker)');
      case OppoCompatMode.isoGraph:
        return t('标准 ISO（保留元数据图）', 'Standard ISO (keep metadata graph)');
      case OppoCompatMode.off:
        return t('关闭', 'Off');
    }
  }

  String get appHelp {
    switch (this) {
      case OppoCompatMode.auto:
        return t(
          '根据原图标记自动选择；适合大多数照片。',
          'Chosen automatically from source markers; suits most photos.',
        );
      case OppoCompatMode.on:
        return t(
          '写入 OPPO 兼容标记，优先保证 OPPO 相册识别。',
          'Writes OPPO-compatible markers to prioritize OPPO Gallery recognition.',
        );
      case OppoCompatMode.tail:
        return t(
          '写入 OPPO 兼容标记，并完整保留相机附加信息。',
          'Writes OPPO-compatible markers and keeps the full camera extras.',
        );
      case OppoCompatMode.iso:
        return t(
          '移除 OPPO 标记，写入标准 ISO HDR 标记。',
          'Removes OPPO markers and writes standard ISO HDR markers.',
        );
      case OppoCompatMode.isoNoLocal:
        return t(
          '标准 ISO HDR，并移除本地 HDR 标记。',
          'Standard ISO HDR, and removes the local HDR marker.',
        );
      case OppoCompatMode.isoGraph:
        return t(
          '清除路由标记，但保留原始元数据关系图。',
          'Clears routing markers but keeps the original metadata relationship graph.',
        );
      case OppoCompatMode.off:
        return t(
          '不修改路由标记；适合 Apple 照片/纯 ISO 输出。',
          'Does not modify routing markers; suits Apple Photos / pure ISO output.',
        );
    }
  }

  /// Maps to Rust: 0=off, 1=auto, 2=on, 3=tail, 4=iso,
  /// 5=iso-no-local, 6=iso-graph.
  int get rustValue {
    switch (this) {
      case OppoCompatMode.auto:
        return 1;
      case OppoCompatMode.on:
        return 2;
      case OppoCompatMode.tail:
        return 3;
      case OppoCompatMode.iso:
        return 4;
      case OppoCompatMode.isoNoLocal:
        return 5;
      case OppoCompatMode.isoGraph:
        return 6;
      case OppoCompatMode.off:
        return 0;
    }
  }
}

/// Controls how much OPPO camera metadata is retained after conversion.
enum OppoCameraTailMode {
  automatic,
  off,
  watermark,
  compact,
  preserve,
  preserveWithoutPortrait,
  preserveWithoutPortraitOrPrivateHdr,
  preserveWithoutPrivateUhdr,
  preserveWithoutPrivateHdr,
  preserveNoUhdr,
  preserveNoHdr;

  String get appTitle {
    switch (this) {
      case OppoCameraTailMode.automatic:
        return t('自动', 'Auto');
      case OppoCameraTailMode.off:
        return t('不保留', 'None');
      case OppoCameraTailMode.watermark:
        return t('仅水印', 'Watermark only');
      case OppoCameraTailMode.compact:
        return t('紧凑（含人像编辑）', 'Compact (incl. portrait edits)');
      case OppoCameraTailMode.preserve:
        return t('完整保留', 'Preserve all');
      case OppoCameraTailMode.preserveWithoutPortrait:
        return t('保留（移除人像编辑）', 'Preserve (drop portrait edits)');
      case OppoCameraTailMode.preserveWithoutPortraitOrPrivateHdr:
        return t('保留（移除人像/私有 HDR）', 'Preserve (drop portrait/private HDR)');
      case OppoCameraTailMode.preserveWithoutPrivateUhdr:
        return t('保留（移除私有 UHDR）', 'Preserve (drop private UHDR)');
      case OppoCameraTailMode.preserveWithoutPrivateHdr:
        return t('保留（移除私有 HDR）', 'Preserve (drop private HDR)');
      case OppoCameraTailMode.preserveNoUhdr:
        return t('保留并中和 UHDR', 'Preserve & neutralize UHDR');
      case OppoCameraTailMode.preserveNoHdr:
        return t('保留并中和 HDR', 'Preserve & neutralize HDR');
    }
  }

  String get appHelp {
    switch (this) {
      case OppoCameraTailMode.automatic:
        return t(
          '兼容模式开启时完整保留；纯 ISO 输出时移除私有 HDR。',
          'Fully preserved when compatibility mode is on; private HDR removed for pure ISO output.',
        );
      case OppoCameraTailMode.off:
        return t(
          '不复制 OPPO 相机尾部元数据。',
          'Does not copy OPPO camera tail metadata.',
        );
      case OppoCameraTailMode.watermark:
        return t(
          '仅保留水印及其辅助元数据。',
          'Keeps only the watermark and its auxiliary metadata.',
        );
      case OppoCameraTailMode.compact:
        return t(
          '保留水印、人像编辑及必要的 HDR 变换条目。',
          'Keeps watermark, portrait edits and required HDR transform entries.',
        );
      case OppoCameraTailMode.preserve:
        return t('原样保留完整相机尾部。', 'Keeps the full camera tail unchanged.');
      case OppoCameraTailMode.preserveWithoutPortrait:
        return t(
          '删除景深、分割和人像编辑条目。',
          'Removes depth, segmentation and portrait edit entries.',
        );
      case OppoCameraTailMode.preserveWithoutPortraitOrPrivateHdr:
        return t(
          '同时删除人像编辑和私有 HDR 条目。',
          'Removes portrait edits and private HDR entries.',
        );
      case OppoCameraTailMode.preserveWithoutPrivateUhdr:
        return t(
          '仅删除私有 UHDR gain map 条目。',
          'Removes only private UHDR gain-map entries.',
        );
      case OppoCameraTailMode.preserveWithoutPrivateHdr:
        return t('删除所有私有 HDR 条目。', 'Removes all private HDR entries.');
      case OppoCameraTailMode.preserveNoUhdr:
        return t(
          '保留结构，但中和私有 UHDR 条目名。',
          'Keeps structure but neutralizes private UHDR entry names.',
        );
      case OppoCameraTailMode.preserveNoHdr:
        return t(
          '保留结构，但中和所有私有 HDR 条目名。',
          'Keeps structure but neutralizes all private HDR entry names.',
        );
    }
  }

  /// Rust values 0..9 mirror upstream; 255 asks Rust to choose automatically.
  int get rustValue {
    switch (this) {
      case OppoCameraTailMode.automatic:
        return 255;
      case OppoCameraTailMode.off:
        return 0;
      case OppoCameraTailMode.watermark:
        return 1;
      case OppoCameraTailMode.compact:
        return 2;
      case OppoCameraTailMode.preserve:
        return 3;
      case OppoCameraTailMode.preserveWithoutPortrait:
        return 4;
      case OppoCameraTailMode.preserveWithoutPortraitOrPrivateHdr:
        return 5;
      case OppoCameraTailMode.preserveWithoutPrivateUhdr:
        return 6;
      case OppoCameraTailMode.preserveWithoutPrivateHdr:
        return 7;
      case OppoCameraTailMode.preserveNoUhdr:
        return 8;
      case OppoCameraTailMode.preserveNoHdr:
        return 9;
    }
  }
}

enum QueueItemStatus {
  pending,
  running,
  converted,
  skippedExisting,
  skippedPolicy,
  failed,
  cancelled;

  bool get isRunnable => this == QueueItemStatus.pending;

  bool get isTerminal =>
      this == QueueItemStatus.converted ||
      this == QueueItemStatus.skippedExisting ||
      this == QueueItemStatus.skippedPolicy ||
      this == QueueItemStatus.failed ||
      this == QueueItemStatus.cancelled;

  bool get isSuccessful =>
      this == QueueItemStatus.converted ||
      this == QueueItemStatus.skippedExisting ||
      this == QueueItemStatus.skippedPolicy;

  String get displayName {
    switch (this) {
      case QueueItemStatus.pending:
        return t('待处理', 'Pending');
      case QueueItemStatus.running:
        return t('转换中', 'Converting');
      case QueueItemStatus.converted:
        return t('已转换', 'Converted');
      case QueueItemStatus.skippedExisting:
        return t('已跳过', 'Skipped');
      case QueueItemStatus.skippedPolicy:
        return t('按策略跳过', 'Skipped by policy');
      case QueueItemStatus.failed:
        return t('失败', 'Failed');
      case QueueItemStatus.cancelled:
        return t('已取消', 'Cancelled');
    }
  }
}

/// Why admission/planning currently refuses a photo before execution.
///
/// This is intentionally separate from a previous execution failure: a
/// request-specific issue can disappear after the photo settings change,
/// while source damage and missing source data describe the input itself.
enum PhotoAdmissionIssueKind {
  unusableSource,
  sourceCapability,
  requestUnsupported,
}

class PhotoAdmissionIssue {
  final PhotoAdmissionIssueKind kind;
  final String message;

  const PhotoAdmissionIssue(this.kind, this.message);

  Map<String, dynamic> toJson() => {'kind': kind.name, 'message': message};

  factory PhotoAdmissionIssue.fromJson(Map<String, dynamic> json) {
    return PhotoAdmissionIssue(
      PhotoAdmissionIssueKind.values.firstWhere(
        (kind) => kind.name == json['kind'],
        orElse: () => PhotoAdmissionIssueKind.requestUnsupported,
      ),
      json['message'] as String? ?? '',
    );
  }
}

enum OutputPlanStatus {
  ready,
  willOverwriteExisting,
  skipsExistingValidOutput,
  duplicateOutput,
  inputMissing,
  outputParentIsFile,

  /// The output path is the input file itself (same path, another letter
  /// case on a case-insensitive volume, or through a link).
  outputIsInput;

  bool get blocksConversion =>
      this == OutputPlanStatus.duplicateOutput ||
      this == OutputPlanStatus.inputMissing ||
      this == OutputPlanStatus.outputParentIsFile ||
      this == OutputPlanStatus.outputIsInput;

  String get displayName {
    switch (this) {
      case OutputPlanStatus.ready:
        return t('就绪', 'Ready');
      case OutputPlanStatus.willOverwriteExisting:
        return t('将覆盖', 'Will overwrite');
      case OutputPlanStatus.skipsExistingValidOutput:
        return t('跳过(有效)', 'Skip (valid)');
      case OutputPlanStatus.duplicateOutput:
        return t('重复输出', 'Duplicate output');
      case OutputPlanStatus.inputMissing:
        return t('输入缺失', 'Input missing');
      case OutputPlanStatus.outputParentIsFile:
        return t('输出路径冲突', 'Output path conflict');
      case OutputPlanStatus.outputIsInput:
        return t('输出会覆盖原图', 'Output would overwrite the original');
    }
  }
}

// ---------------------------------------------------------------------------
// ConversionConfig
// ---------------------------------------------------------------------------

class ConversionConfig {
  AppLanguage language;
  Family family;
  ConversionBackend backend;
  OutputMode outputMode;
  OutputContainer outputContainer;

  /// Primary image JPEG quality (`50..=100` in UI, default `95`) for HDR JPEG
  /// and Google JPEG Motion Photo output. Gain map stays at least 95.
  int jpegQuality;
  String? outputDirectory;
  OppoCompatMode oppoCompatibility;
  OppoCameraTailMode oppoCameraTail;
  bool applePhotographicStyles;
  bool applePortrait;
  String heifDecoder;
  bool gainMap444;

  /// Photographic Styles 3 (texture + grain): when enabled, Apple output
  /// carries a Standard `texture_styles` item so Photos offers the
  /// texture/grain editing controls on it.
  bool applePhotographicStyles3;
  Styles3Options styles3Options;
  bool skipExisting;
  int maxConcurrentJobs;
  String fileNameSuffix;
  bool categorizeOutputByMode;
  bool autoSaveToGallery;
  bool hardwareEncode;

  /// Default per-card handling for Motion Photos (per-card choice overrides).
  MotionPhotoMode motionPhotoDefaultMode;
  AndroidMotionOptions androidMotion;

  /// Default policy for Apple Live Photo pairs (HEIC + MOV).
  AppleLivePhotoDefaultPolicy appleLivePhotoDefaultPolicy;

  /// Unified 3-way output target view of `(outputMode, outputContainer)`.
  OutputTarget get outputTarget {
    if (outputContainer == OutputContainer.jpeg) return OutputTarget.hdrJpeg;
    return outputMode == OutputMode.apple
        ? OutputTarget.appleHeic
        : OutputTarget.oppoHeic;
  }

  /// Set only the target pair. Unlike the settings UI, this low-level setter
  /// deliberately does not clear Apple editing preferences: per-photo editing
  /// keeps hidden preferences as edit state while the resolver removes them
  /// from the effective conversion config.
  set outputTarget(OutputTarget target) {
    switch (target) {
      case OutputTarget.oppoHeic:
        outputMode = OutputMode.oppo;
        outputContainer = OutputContainer.heic;
      case OutputTarget.appleHeic:
        outputMode = OutputMode.apple;
        outputContainer = OutputContainer.heic;
      case OutputTarget.hdrJpeg:
        outputContainer = OutputContainer.jpeg;
    }
  }

  /// Effective default per-card mode for newly imported Apple Live Photos.
  AppleLivePhotoMode get effectiveAppleLivePhotoMode {
    switch (appleLivePhotoDefaultPolicy) {
      case AppleLivePhotoDefaultPolicy.auto:
        return switch (outputTarget) {
          OutputTarget.appleHeic => AppleLivePhotoMode.appleLivePhoto,
          OutputTarget.oppoHeic => AppleLivePhotoMode.googleHeic,
          OutputTarget.hdrJpeg => AppleLivePhotoMode.googleJpeg,
        };
      case AppleLivePhotoDefaultPolicy.appleLivePhoto:
        return AppleLivePhotoMode.appleLivePhoto;
      case AppleLivePhotoDefaultPolicy.googleHeic:
        return AppleLivePhotoMode.googleHeic;
      case AppleLivePhotoDefaultPolicy.googleJpeg:
        return AppleLivePhotoMode.googleJpeg;
      case AppleLivePhotoDefaultPolicy.stillOnly:
        return AppleLivePhotoMode.stillOnly;
    }
  }

  /// Package Live Photo pairs as Apple `.pvt` bundles (`<stem>.pvt/` holding
  /// the HEIC, MOV and metadata.plist) instead of loose sibling files. On by
  /// default; settings saved without the key (0.4.5 and earlier) get it too.
  bool livePhotoBundle;

  ConversionConfig({
    this.language = AppLanguage.chinese,
    this.family = Family.auto,
    this.backend = ConversionBackend.rust,
    this.outputMode = OutputMode.oppo,
    this.outputContainer = OutputContainer.heic,
    this.jpegQuality = 95,
    this.outputDirectory,
    this.oppoCompatibility = OppoCompatMode.on,
    this.oppoCameraTail = OppoCameraTailMode.automatic,
    this.applePhotographicStyles = false,
    this.applePortrait = false,
    this.heifDecoder = 'libheif',
    this.gainMap444 = false,
    this.applePhotographicStyles3 = false,
    this.styles3Options = const Styles3Options(),
    this.skipExisting = true,
    this.maxConcurrentJobs = 4,
    this.fileNameSuffix = '_iso',
    this.categorizeOutputByMode = false,
    this.autoSaveToGallery = false,
    this.hardwareEncode = false,
    this.motionPhotoDefaultMode = MotionPhotoMode.livePhotoPair,
    this.androidMotion = const AndroidMotionOptions(),
    this.appleLivePhotoDefaultPolicy = AppleLivePhotoDefaultPolicy.auto,
    this.livePhotoBundle = true,
  });

  /// Persist to SharedPreferences.
  Map<String, dynamic> toJson() => {
    'language': language.name,
    'family': family.name,
    'backend': backend.name,
    'outputMode': outputMode.name,
    'outputContainer': outputContainer.name,
    'jpegQuality': jpegQuality,
    'outputDirectory': outputDirectory,
    'oppoCompatibility': oppoCompatibility.name,
    'oppoCameraTail': oppoCameraTail.name,
    'applePhotographicStyles': applePhotographicStyles,
    'applePortrait': applePortrait,
    'heifDecoder': heifDecoder,
    'gainMap444': gainMap444,
    'applePhotographicStyles3': applePhotographicStyles3,
    ...styles3Options.toJson(),
    'skipExisting': skipExisting,
    'maxConcurrentJobs': maxConcurrentJobs,
    'fileNameSuffix': fileNameSuffix,
    'categorizeOutputByMode': categorizeOutputByMode,
    'autoSaveToGallery': autoSaveToGallery,
    'hardwareEncode': hardwareEncode,
    'motionPhotoDefaultMode': motionPhotoDefaultMode.name,
    ...androidMotion.toJson(),
    'appleLivePhotoDefaultPolicy': appleLivePhotoDefaultPolicy.name,
    'livePhotoBundle': livePhotoBundle,
  };

  factory ConversionConfig.fromJson(Map<String, dynamic> json) {
    final policyRaw =
        (json['appleLivePhotoDefaultPolicy'] ??
                json['appleLivePhotoDefaultMode'])
            as String?;
    return ConversionConfig(
      language: AppLanguage.values.firstWhere(
        (e) => e.name == json['language'],
        orElse: () => AppLanguage.chinese,
      ),
      family: Family.values.firstWhere(
        (e) => e.name == json['family'],
        orElse: () => Family.auto,
      ),
      backend: ConversionBackend.rust,
      outputMode: OutputMode.values.firstWhere(
        (e) => e.name == json['outputMode'],
        orElse: () => OutputMode.oppo,
      ),
      outputContainer: OutputContainer.values.firstWhere(
        (e) => e.name == json['outputContainer'],
        orElse: () => OutputContainer.heic,
      ),
      jpegQuality: ((json['jpegQuality'] as num?)?.toInt() ?? 95).clamp(
        50,
        100,
      ),
      outputDirectory: json['outputDirectory'] as String?,
      oppoCompatibility: OppoCompatMode.values.firstWhere(
        (e) => e.name == json['oppoCompatibility'],
        orElse: () => OppoCompatMode.on,
      ),
      oppoCameraTail: OppoCameraTailMode.values.firstWhere(
        (e) => e.name == json['oppoCameraTail'],
        orElse: () => OppoCameraTailMode.automatic,
      ),
      applePhotographicStyles:
          json['applePhotographicStyles'] as bool? ?? false,
      applePortrait: json['applePortrait'] as bool? ?? false,
      heifDecoder: json['heifDecoder'] as String? ?? 'libheif',
      gainMap444: json['gainMap444'] as bool? ?? false,
      applePhotographicStyles3:
          json['applePhotographicStyles3'] as bool? ?? false,
      styles3Options: Styles3Options.fromJson(json),
      skipExisting: json['skipExisting'] as bool? ?? true,
      maxConcurrentJobs: json['maxConcurrentJobs'] as int? ?? 4,
      fileNameSuffix: json['fileNameSuffix'] as String? ?? '_iso',
      categorizeOutputByMode: json['categorizeOutputByMode'] as bool? ?? false,
      autoSaveToGallery: json['autoSaveToGallery'] as bool? ?? false,
      hardwareEncode: json['hardwareEncode'] as bool? ?? false,
      androidMotion: AndroidMotionOptions.fromJson(json),
      motionPhotoDefaultMode: MotionPhotoMode.values.firstWhere(
        (e) => e.name == json['motionPhotoDefaultMode'],
        orElse: () => MotionPhotoMode.livePhotoPair,
      ),
      appleLivePhotoDefaultPolicy: AppleLivePhotoDefaultPolicy.values
          .firstWhere(
            (e) => e.name == policyRaw,
            orElse: () => AppleLivePhotoDefaultPolicy.auto,
          ),
      livePhotoBundle: json['livePhotoBundle'] as bool? ?? true,
    );
  }

  ConversionConfig copy() => ConversionConfig(
    language: language,
    family: family,
    backend: backend,
    outputMode: outputMode,
    outputContainer: outputContainer,
    jpegQuality: jpegQuality,
    outputDirectory: outputDirectory,
    oppoCompatibility: oppoCompatibility,
    oppoCameraTail: oppoCameraTail,
    applePhotographicStyles: applePhotographicStyles,
    applePortrait: applePortrait,
    heifDecoder: heifDecoder,
    gainMap444: gainMap444,
    applePhotographicStyles3: applePhotographicStyles3,
    styles3Options: styles3Options,
    skipExisting: skipExisting,
    maxConcurrentJobs: maxConcurrentJobs,
    fileNameSuffix: fileNameSuffix,
    categorizeOutputByMode: categorizeOutputByMode,
    autoSaveToGallery: autoSaveToGallery,
    hardwareEncode: hardwareEncode,
    motionPhotoDefaultMode: motionPhotoDefaultMode,
    androidMotion: androidMotion,
    appleLivePhotoDefaultPolicy: appleLivePhotoDefaultPolicy,
    livePhotoBundle: livePhotoBundle,
  );

  /// Compute output path for a given input file.
  ///
  /// [fallbackDir] is used when [outputDirectory] is null and the platform
  /// requires an app-specific writable directory (e.g. Android scoped storage).
  /// Transfer receipts keep their isolated output directory ahead of that
  /// platform fallback; an explicit [outputDirectory] still takes precedence.
  String outputPathFor(
    String inputPath, {
    String? fallbackDir,
    String? captureModeFolderName,
    OutputContainer? container,
    AppleLivePhotoMode? appleLivePhotoMode,
    bool hasAppleLiveMovie = false,
    bool managedTransferLivePhoto = false,
    MotionFormat? androidMotionFormat,
  }) {
    final input = File(inputPath);
    final receiptId = transferReceiptIdForInput(inputPath);
    final managedLive = managedTransferLivePhoto && receiptId != null;
    final sep = Platform.pathSeparator;
    final transferOutput = receiptId == null
        ? null
        : '${input.parent.parent.parent.path}${sep}xdremux_transfer_outputs$sep$receiptId';
    final picked = pickedInputBucket(inputPath);
    final sharedOutput = outputDirectory ?? fallbackDir;
    final baseDirectory = managedLive
        ? (outputDirectory == null
              ? transferOutput!
              : '$outputDirectory$sep$receiptId')
        : picked != null && sharedOutput != null
        ? '$sharedOutput$sep$picked'
        : (outputDirectory ??
              transferOutput ??
              fallbackDir ??
              input.parent.path);
    // Android: capture-mode subdirectories are handled by the gallery album
    // (Pictures/<mode>), not the file system. Desktop: use subdirectories.
    final useSubdir =
        categorizeOutputByMode &&
        captureModeFolderName != null &&
        captureModeFolderName.isNotEmpty &&
        !Platform.isAndroid;
    final dir = useSubdir
        ? '$baseDirectory${Platform.pathSeparator}$captureModeFolderName'
        : baseDirectory;
    final stem = input.uri.pathSegments.last.replaceAll(
      RegExp(r'\.(heic|heif|jpg|jpeg)$', caseSensitive: false),
      '',
    );
    if (androidMotionFormat != null) {
      final jpeg =
          androidMotionFormat == MotionFormat.jpeg ||
          (androidMotionFormat == MotionFormat.source &&
              RegExp(r'\.jpe?g$', caseSensitive: false).hasMatch(inputPath));
      final base = stem.endsWith('_MP')
          ? stem.substring(0, stem.length - 3)
          : stem;
      final ext = jpeg ? 'jpg' : 'heic';
      // The core only publishes a new *_MP file. Keep the suffix in its
      // required position when the original or an earlier result occupies it.
      for (var n = 1; ; n++) {
        final suffix = n == 1 ? '' : ' ($n)';
        final path = '$dir$sep$base${suffix}_MP.$ext';
        if (FileSystemEntity.typeSync(path, followLinks: false) ==
            FileSystemEntityType.notFound) {
          return path;
        }
      }
    }
    if (hasAppleLiveMovie &&
        (appleLivePhotoMode == AppleLivePhotoMode.googleHeic ||
            appleLivePhotoMode == AppleLivePhotoMode.googleJpeg)) {
      final ext = appleLivePhotoMode == AppleLivePhotoMode.googleJpeg
          ? 'jpg'
          : 'heic';
      return '$dir${Platform.pathSeparator}${stem}_MP.$ext';
    }
    if (hasAppleLiveMovie &&
        appleLivePhotoMode == AppleLivePhotoMode.appleLivePhoto) {
      // Apple Live Photo pairs always keep a HEIC still (never JPEG).
      return '$dir${Platform.pathSeparator}$stem$fileNameSuffix.heic';
    }
    final effectiveContainer = container ?? outputContainer;
    return '$dir${Platform.pathSeparator}$stem$fileNameSuffix.${effectiveContainer.extension}';
  }
}

/// Per-photo override of the conversion options that form one editing group.
///
/// A null [QueueItem.photoOptions] means the photo follows the global values.
/// The first edit to target, JPEG quality, Photographic Styles or Portrait
/// copies the whole group from the then-current defaults; later global changes
/// no longer mutate that snapshot. Editing values are preserved even when the
/// selected target temporarily hides Apple-specific controls; the resolver
/// decides which values participate in one conversion.
class PhotoOptions {
  final OutputTarget outputTarget;
  final int jpegQuality;
  final bool applePhotographicStyles;
  final bool applePhotographicStyles3;
  final Styles3Options styles3Options;
  final bool applePortrait;
  final bool? gainMap444;

  const PhotoOptions({
    this.outputTarget = OutputTarget.oppoHeic,
    this.jpegQuality = 95,
    this.applePhotographicStyles = false,
    this.applePhotographicStyles3 = false,
    this.styles3Options = const Styles3Options(),
    this.applePortrait = false,
    this.gainMap444,
  });

  factory PhotoOptions.fromConfig(ConversionConfig config) => PhotoOptions(
    outputTarget: config.outputTarget,
    jpegQuality: config.jpegQuality.clamp(50, 100).toInt(),
    applePhotographicStyles: config.applePhotographicStyles,
    applePhotographicStyles3: config.applePhotographicStyles3,
    styles3Options: config.styles3Options,
    applePortrait: config.applePortrait,
    gainMap444: config.gainMap444,
  );

  PhotoOptions copyWith({
    OutputTarget? outputTarget,
    int? jpegQuality,
    bool? applePhotographicStyles,
    bool? applePhotographicStyles3,
    Styles3Options? styles3Options,
    bool? applePortrait,
    bool? gainMap444,
  }) => PhotoOptions(
    outputTarget: outputTarget ?? this.outputTarget,
    jpegQuality: (jpegQuality ?? this.jpegQuality).clamp(50, 100).toInt(),
    applePhotographicStyles:
        applePhotographicStyles ?? this.applePhotographicStyles,
    applePhotographicStyles3:
        applePhotographicStyles3 ?? this.applePhotographicStyles3,
    styles3Options: styles3Options ?? this.styles3Options,
    applePortrait: applePortrait ?? this.applePortrait,
    gainMap444: gainMap444 ?? this.gainMap444,
  );

  /// Apply this snapshot to [config] without touching global-only policy such
  /// as output directory, naming, skip-existing, concurrency or Live Photo
  /// packaging.
  void applyTo(ConversionConfig config) {
    config.outputTarget = outputTarget;
    config.jpegQuality = jpegQuality.clamp(50, 100).toInt();
    config.applePhotographicStyles = applePhotographicStyles;
    config.applePhotographicStyles3 = applePhotographicStyles3;
    config.styles3Options = styles3Options;
    config.applePortrait = applePortrait;
    final gainMap = gainMap444;
    if (gainMap != null) config.gainMap444 = gainMap;
  }

  Map<String, dynamic> toJson() => {
    'outputTarget': outputTarget.name,
    'jpegQuality': jpegQuality,
    'applePhotographicStyles': applePhotographicStyles,
    'applePhotographicStyles3': applePhotographicStyles3,
    ...styles3Options.toJson(),
    'applePortrait': applePortrait,
    if (gainMap444 != null) 'gainMap444': gainMap444,
  };

  factory PhotoOptions.fromJson(Map<String, dynamic> json) {
    final targetWire = json['outputTarget'] as String?;
    final target = OutputTarget.values.firstWhere(
      (target) => target.name == targetWire,
      orElse: () {
        if (json['outputContainer'] == 'jpeg') return OutputTarget.hdrJpeg;
        return json['outputMode'] == 'apple'
            ? OutputTarget.appleHeic
            : OutputTarget.oppoHeic;
      },
    );
    return PhotoOptions(
      outputTarget: target,
      jpegQuality: ((json['jpegQuality'] as num?)?.toInt() ?? 95)
          .clamp(50, 100)
          .toInt(),
      applePhotographicStyles: json['applePhotographicStyles'] == true,
      applePhotographicStyles3: json['applePhotographicStyles3'] == true,
      styles3Options: Styles3Options.fromJson(json),
      applePortrait: json['applePortrait'] == true,
      gainMap444: json.containsKey('gainMap444')
          ? json['gainMap444'] == true
          : null,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is PhotoOptions &&
      other.outputTarget == outputTarget &&
      other.jpegQuality == jpegQuality &&
      other.applePhotographicStyles == applePhotographicStyles &&
      other.applePhotographicStyles3 == applePhotographicStyles3 &&
      other.styles3Options == styles3Options &&
      other.applePortrait == applePortrait &&
      other.gainMap444 == gainMap444;

  @override
  int get hashCode => Object.hash(
    outputTarget,
    jpegQuality,
    applePhotographicStyles,
    applePhotographicStyles3,
    applePortrait,
    styles3Options,
    gainMap444,
  );
}

/// Cache-backed picks keep the camera filename for Live Photo pairing.
/// Their private directory also separates same-name outputs after restore.
String? pickedInputBucket(String inputPath) {
  final parts = File(inputPath).uri.pathSegments;
  if (parts.length < 3) return null;
  final root = parts[parts.length - 3];
  final bucket = parts[parts.length - 2];
  if (!bucket.startsWith('pick-')) return null;
  if (root == 'picked_files') return bucket;
  if (root != 'xdremux_checkpoint_inputs') return null;
  // Only the input snapshot carries the per-pick suffix.
  return bucket.split('_').first;
}

String? transferReceiptIdForInput(String inputPath) {
  final parent = File(inputPath).parent;
  final bucket = parent.uri.pathSegments
      .where((part) => part.isNotEmpty)
      .lastOrNull;
  final inputs = parent.parent.uri.pathSegments
      .where((part) => part.isNotEmpty)
      .lastOrNull;
  if (inputs != 'xdremux_checkpoint_inputs' ||
      bucket == null ||
      !RegExp(r'^transfer-[0-9a-f-]{36}$').hasMatch(bucket)) {
    return null;
  }
  return bucket.substring('transfer-'.length);
}

bool isTransferLivePhotoInput(String still, String? movie) =>
    movie != null &&
    movie.isNotEmpty &&
    transferReceiptIdForInput(still) != null &&
    File(still).parent.path == File(movie).parent.path;

// ---------------------------------------------------------------------------
// QueueItem
// ---------------------------------------------------------------------------

/// How a Motion Photo queue item is handled at conversion time.
enum MotionPhotoMode {
  /// Compose an Apple Live Photo pair: the converted still gains the Apple
  /// MakerNote content identifier and the video is rewritten as a paired MOV
  /// (still-image-time marker). Both files land next to the output; import
  /// them together into Apple Photos to get the Live Photo.
  livePhotoPair,

  /// Convert the still image only (identical to a static photo).
  still,

  /// Convert the still image and also export the video stream(s) next to
  /// the converted output.
  stillAndVideo,

  /// Keep the main video embedded in a single Android Motion Photo.
  android;

  String get displayName {
    switch (this) {
      case MotionPhotoMode.livePhotoPair:
        return t('Live Photo 合成', 'Live Photo');
      case MotionPhotoMode.still:
        return t('仅静帧', 'Still only');
      case MotionPhotoMode.android:
        return t('Android 动态照片', 'Android Motion Photo');
      case MotionPhotoMode.stillAndVideo:
        return t('拆分静帧 + 视频', 'Split still + video');
    }
  }
}

/// Parsed Motion Photo summary attached to a queue item.
class MotionPhotoSummary {
  /// "androidMotionPhotoV1" | "androidHeifMotionPhotoV1" |
  /// "legacyMicroVideoV1b" | "oppoLivePhoto"
  final String kind;
  final int stillBytes;
  final int videoBytes;
  final int streamCount;
  final bool hasSeparatePrimaryVideo;

  // Rich stream & audio details
  final int? videoWidth;
  final int? videoHeight;
  final int? durationMs;
  final double? fps;
  final int? frameCount;
  final String? videoCodec;
  final bool hasAudio;
  final String? audioCodec;
  final int? audioChannels;
  final int? audioSampleRate;
  final int? audioDurationMs;
  final int? presentationTimestampUs;
  final String? presentationSource;
  final int? primaryBytes;
  final int? secondaryBytes;
  final int? secondaryWidth;
  final int? secondaryHeight;
  final double? secondaryFps;

  const MotionPhotoSummary({
    required this.kind,
    required this.stillBytes,
    required this.videoBytes,
    required this.streamCount,
    this.hasSeparatePrimaryVideo = false,
    this.videoWidth,
    this.videoHeight,
    this.durationMs,
    this.fps,
    this.frameCount,
    this.videoCodec,
    this.hasAudio = false,
    this.audioCodec,
    this.audioChannels,
    this.audioSampleRate,
    this.audioDurationMs,
    this.presentationTimestampUs,
    this.presentationSource,
    this.primaryBytes,
    this.secondaryBytes,
    this.secondaryWidth,
    this.secondaryHeight,
    this.secondaryFps,
  });

  bool get isDualStream => streamCount >= 2;

  String get videoSizeLabel {
    final bytes = primaryBytes ?? videoBytes;
    final mb = bytes / (1024 * 1024);
    return mb >= 1
        ? '${mb.toStringAsFixed(1)}MB'
        : '${(bytes / 1024).round()}KB';
  }

  String get resolutionLabel {
    if (videoWidth != null &&
        videoHeight != null &&
        videoWidth! > 0 &&
        videoHeight! > 0) {
      final is4k = (videoWidth! >= 3840 || videoHeight! >= 3840);
      final tag = is4k
          ? ' (4K)'
          : (videoWidth! >= 1920 || videoHeight! >= 1920 ? ' (1080P)' : '');
      return '$videoWidth×$videoHeight$tag';
    }
    return '';
  }

  String get durationLabel {
    if (durationMs != null && durationMs! > 0) {
      final s = durationMs! / 1000.0;
      return '${s.toStringAsFixed(2)}s';
    }
    return '';
  }

  String get fpsLabel {
    if (fps != null && fps! > 0) {
      return '${fps!.toStringAsFixed(fps! % 1 == 0 ? 0 : 1)} fps';
    }
    return '';
  }

  String get audioLabel {
    if (!hasAudio) {
      return t('无音频', 'No audio');
    }
    final codec = (audioCodec ?? 'AAC').toUpperCase();
    final rate = audioSampleRate != null && audioSampleRate! > 0
        ? ' ${(audioSampleRate! / 1000).toStringAsFixed(audioSampleRate! % 1000 == 0 ? 0 : 1)}kHz'
        : '';
    final ch = audioChannels == 1
        ? t('单声道', 'Mono')
        : (audioChannels == 2 ? t('立体声', 'Stereo') : '');
    return [
      codec,
      if (rate.isNotEmpty) rate.trim(),
      if (ch.isNotEmpty) ch,
    ].join(' · ');
  }

  String get dualStreamSummary {
    if (!isDualStream) return t('单码流', 'Single stream');
    final pMb = primaryBytes != null
        ? (primaryBytes! / (1024 * 1024)).toStringAsFixed(1)
        : null;
    final sMb = secondaryBytes != null
        ? (secondaryBytes! / (1024 * 1024)).toStringAsFixed(1)
        : null;
    if (pMb != null && sMb != null) {
      return t(
        '双码流 (高清主流 ${pMb}MB + 预览代理 ${sMb}MB)',
        'Dual stream (Primary ${pMb}MB + Proxy ${sMb}MB)',
      );
    }
    return t('双码流 (高清流 + 预览流)', 'Dual stream (High-res + Preview)');
  }

  Map<String, dynamic> toJson() => {
    'kind': kind,
    'stillBytes': stillBytes,
    'videoBytes': videoBytes,
    'streamCount': streamCount,
    'hasSeparatePrimaryVideo': hasSeparatePrimaryVideo,
    'videoWidth': videoWidth,
    'videoHeight': videoHeight,
    'durationMs': durationMs,
    'fps': fps,
    'frameCount': frameCount,
    'videoCodec': videoCodec,
    'hasAudio': hasAudio,
    'audioCodec': audioCodec,
    'audioChannels': audioChannels,
    'audioSampleRate': audioSampleRate,
    'audioDurationMs': audioDurationMs,
    'presentationTimestampUs': presentationTimestampUs,
    'presentationSource': presentationSource,
    'primaryBytes': primaryBytes,
    'secondaryBytes': secondaryBytes,
    'secondaryWidth': secondaryWidth,
    'secondaryHeight': secondaryHeight,
    'secondaryFps': secondaryFps,
  };

  factory MotionPhotoSummary.fromJson(Map<String, dynamic> json) =>
      MotionPhotoSummary(
        kind: json['kind'] as String? ?? 'unknown',
        stillBytes: (json['stillBytes'] as num?)?.toInt() ?? 0,
        videoBytes: (json['videoBytes'] as num?)?.toInt() ?? 0,
        hasSeparatePrimaryVideo: json['hasSeparatePrimaryVideo'] == true,
        streamCount: (json['streamCount'] as num?)?.toInt() ?? 1,
        videoWidth: (json['videoWidth'] as num?)?.toInt(),
        videoHeight: (json['videoHeight'] as num?)?.toInt(),
        durationMs: (json['durationMs'] as num?)?.toInt(),
        fps: (json['fps'] as num?)?.toDouble(),
        frameCount: (json['frameCount'] as num?)?.toInt(),
        videoCodec: json['videoCodec'] as String?,
        hasAudio: json['hasAudio'] as bool? ?? false,
        audioCodec: json['audioCodec'] as String?,
        audioChannels: (json['audioChannels'] as num?)?.toInt(),
        audioSampleRate: (json['audioSampleRate'] as num?)?.toInt(),
        audioDurationMs: (json['audioDurationMs'] as num?)?.toInt(),
        presentationTimestampUs: (json['presentationTimestampUs'] as num?)
            ?.toInt(),
        presentationSource: json['presentationSource'] as String?,
        primaryBytes: (json['primaryBytes'] as num?)?.toInt(),
        secondaryBytes: (json['secondaryBytes'] as num?)?.toInt(),
        secondaryWidth: (json['secondaryWidth'] as num?)?.toInt(),
        secondaryHeight: (json['secondaryHeight'] as num?)?.toInt(),
        secondaryFps: (json['secondaryFps'] as num?)?.toDouble(),
      );
}

class QueueItem {
  final String id; // UUID string
  final String inputPath;
  String outputPath;
  QueueItemStatus status;
  OutputPlanStatus outputPlanStatus;
  String? errorMessage;
  String? policyReason;

  /// Current admission/planning refusal, when the input or the selected
  /// request cannot run. Null means the last completed assessment admitted
  /// the item; execution failures are represented only by status/error.
  PhotoAdmissionIssue? admissionIssue;

  /// Runtime guards against stale asynchronous admission probes. They are
  /// deliberately not persisted: a restart plans afresh.
  bool admissionCheckInProgress;
  int admissionCheckRevision;
  String? admissionProbeFingerprint;

  /// An explicit re-conversion intent bypasses skip-existing until the item
  /// completes successfully. Keeping it after a failed/cancelled redo prevents
  /// an old JPEG from being reused merely because it still exists.
  bool redoPending;

  /// Primary file of the last successful result, captured when that terminal
  /// result is marked for redo. [outputPath] is immediately re-planned for the
  /// next run, so without this snapshot the UI and export inventory would
  /// confuse the future output with the artifact that already exists.
  String? redoResultPath;

  /// Whether [redoResultPath] refers to the original input rather than a
  /// converted output (policy/in-place skip outcomes).
  bool redoResultUsesInput;

  /// Concrete modes used by the last completed execution. The nullable
  /// override fields remain the source of truth for future planning; these
  /// values describe what produced the published artifact.
  AppleLivePhotoMode? completedAppleLivePhotoMode;
  MotionPhotoMode? completedMotionPhotoMode;
  AndroidMotionReceipt? completedAndroidMotion;

  /// Every path published by the last successful execution. Atomic pairs use
  /// their member files (and bundle directory where applicable); split Motion
  /// Photos include the exported videos. The list survives restarts so other
  /// queue entries never overwrite a published result.
  final List<String> publishedOutputPaths;

  /// Older results lack an exportable publication record. Reserve their
  /// paths for as long as this item stays in the queue, even after a redo.
  List<String> legacyOutputPaths = const [];

  String? captureModeKey;
  String? captureModeFolderName;
  String? classificationStatus;

  /// Source gain-map format, independent of the conversion target.
  String? hdrKind;
  final int sourceStyles;
  final bool sourcePortrait;
  OutputTarget? completedTarget;
  PhotoOptions? completedPhotoOptions;

  /// "x6" or "x7" family, null when unknown.
  String? family;

  /// Huawei Mate-series HDR HEIC recognized as already compatible with Apple
  /// Photos. Such originals are informational queue entries and are never
  /// sent through the OPPO conversion path. A Huawei Motion Photo is kept
  /// out of this native-HDR-only flag so its motion policy remains usable.
  bool huaweiHdr;
  bool huaweiHasXtstyle;

  /// Read-only Huawei portrait resource observations from the Rust HEIF
  /// inspector.
  Map<String, dynamic>? huaweiPortrait;

  /// Non-null when the input is a Motion Photo (Android V1 / MicroVideo /
  /// HEIF mpvd / OPPO Live Photo / Huawei OpenHarmony). Filled asynchronously after ingest.
  MotionPhotoSummary? motionPhoto;

  /// Per-card handling for Motion Photos. This is the cached edit-mode value
  /// resolved from [motionPhotoModeOverride] or the global default; the
  /// nullable override is the inheritance source of truth.
  MotionPhotoMode motionPhotoMode;

  /// Explicit per-photo Motion Photo mode override. Null means the item
  /// inherits [ConversionConfig.motionPhotoDefaultMode].
  MotionPhotoMode? motionPhotoModeOverride;
  AndroidMotionOptions? androidMotionOverride;
  AndroidMotionReceipt? androidMotionPlan;

  /// Verified Apple Live Photo companion video (`.mov`/`.mp4`) discovered next
  /// to or picked alongside [inputPath], matched by ContentIdentifier.
  String? appleLiveMoviePath;

  /// Non-null when a same-stem sibling video failed ContentIdentifier pairing
  /// or had multiple conflicting candidates.
  String? appleLivePairError;

  /// Cover timestamp extracted from [appleLiveMoviePath], when known.
  int? appleLiveTimestampUs;
  String? appleLiveTimestampSource;

  /// Per-card handling for Apple Live Photo pairs (`Google HEIC`, `Google JPEG`
  /// or `stillOnly`). This is the cached concrete edit-mode value resolved
  /// from [appleLivePhotoModeOverride] or the global default.
  AppleLivePhotoMode appleLivePhotoMode;

  /// Explicit per-photo Apple Live Photo selection. Null means the item
  /// inherits [ConversionConfig.appleLivePhotoDefaultPolicy]; the non-null
  /// [AppleLivePhotoModeSelection.followOutputTarget] value is itself an
  /// explicit choice and is not the same as inheritance.
  AppleLivePhotoModeSelection? appleLivePhotoModeOverride;

  /// Independent snapshot of target/quality/Apple editing options. Null means
  /// this whole group follows the current global defaults.
  PhotoOptions? photoOptions;

  bool get hasAppleLivePair =>
      appleLiveMoviePath != null && appleLiveMoviePath!.isNotEmpty;

  bool get exportsGoogleMotionPhoto =>
      hasAppleLivePair &&
      (appleLivePhotoMode == AppleLivePhotoMode.googleHeic ||
          appleLivePhotoMode == AppleLivePhotoMode.googleJpeg);

  bool get preservesAppleLivePhoto =>
      hasAppleLivePair &&
      appleLivePhotoMode == AppleLivePhotoMode.appleLivePhoto;

  /// Backend captured when this item starts, so progress/cancellation remain
  /// tied to the request even if settings change for a later batch.
  ConversionBackend backend;
  DateTime? startedAt;
  DateTime? finishedAt;

  /// Per-file progress within conversion, e.g. (stage: 3, current: 12, total: 48)
  /// meaning HEVC tile 12 / 48 is being encoded. Null when idle or done.
  ({int stage, int current, int total})? progress;

  /// Rust progress handle bound to this item's in-flight conversion (from
  /// `XdRemuxFFI.progressBegin`). Lets the poll loop read this item's real
  /// tile progress even while sibling conversions run concurrently.
  /// 0 when no conversion is running for this item.
  int progressHandle = 0;

  /// Human-readable progress label derived from [progress].
  String get progressLabel {
    final p = progress;
    if (p == null || p.stage == 0) return '';
    return switch (p.stage) {
      1 => t('解析元数据…', 'Parsing metadata…'),
      2 => t('解码JPEG…', 'Decoding JPEG…'),
      3 => t(
        '编码 HEVC ${p.current}/${p.total}',
        'Encoding HEVC ${p.current}/${p.total}',
      ),
      4 => t('组装输出…', 'Assembling output…'),
      _ => '',
    };
  }

  QueueItem({
    required this.id,
    required this.inputPath,
    required this.outputPath,
    this.status = QueueItemStatus.pending,
    this.outputPlanStatus = OutputPlanStatus.ready,
    this.errorMessage,
    this.policyReason,
    this.admissionIssue,
    this.admissionCheckInProgress = false,
    this.admissionCheckRevision = 0,
    this.admissionProbeFingerprint,
    this.redoPending = false,
    this.redoResultPath,
    this.redoResultUsesInput = false,
    this.completedAppleLivePhotoMode,
    this.completedMotionPhotoMode,
    this.completedAndroidMotion,
    List<String>? publishedOutputPaths,
    this.captureModeKey,
    this.captureModeFolderName,
    this.classificationStatus,
    this.hdrKind,
    this.sourceStyles = 0,
    this.sourcePortrait = false,
    this.completedTarget,
    this.completedPhotoOptions,
    this.family,
    this.huaweiHdr = false,
    this.huaweiHasXtstyle = false,
    this.huaweiPortrait,
    this.motionPhoto,
    this.motionPhotoMode = MotionPhotoMode.livePhotoPair,
    this.motionPhotoModeOverride,
    this.androidMotionOverride,
    this.appleLiveMoviePath,
    this.appleLivePairError,
    this.appleLiveTimestampUs,
    this.appleLiveTimestampSource,
    this.appleLivePhotoMode = AppleLivePhotoMode.appleLivePhoto,
    this.appleLivePhotoModeOverride,
    this.photoOptions,
    this.backend = ConversionBackend.rust,
    this.startedAt,
    this.finishedAt,
    this.progress,
  }) : publishedOutputPaths = publishedOutputPaths ?? <String>[];

  /// Whether any of the three independent per-photo override slots is set:
  /// the conversion-options snapshot, the Apple Live Photo selection, or the
  /// embedded Motion Photo mode.
  bool get hasCustomPhotoSettings =>
      photoOptions != null ||
      appleLivePhotoModeOverride != null ||
      motionPhotoModeOverride != null;

  /// Edit the conversion-options group, creating a snapshot of [defaults] the
  /// first time one of its values is changed.
  PhotoOptions updatePhotoOptions(
    ConversionConfig defaults,
    PhotoOptions Function(PhotoOptions options) update,
  ) {
    final current = photoOptions ?? PhotoOptions.fromConfig(defaults);
    return photoOptions = update(current);
  }

  /// Whether a previous successful result remains explicitly addressable
  /// while a redo is pending (including after a failed or cancelled redo).
  bool get hasRedoResult =>
      redoPending && redoResultPath != null && redoResultPath!.isNotEmpty;

  /// Capture the currently successful terminal result for a re-conversion.
  /// Unlike [markTerminalForRedo], this does not consume the terminal status;
  /// the execution round performs that reset only after user confirmation.
  void captureSuccessfulResultForRedo() {
    if (!status.isSuccessful || redoPending) return;
    redoResultUsesInput = actionUsesInput;
    redoResultPath = actionUsesInput ? inputPath : outputPath;
  }

  /// Mark a terminal item for re-conversion after an actual settings change.
  /// Successful terminal outcomes snapshot their result before the status is
  /// reset; failed/cancelled redoes keep the snapshot they already have.
  void markTerminalForRedo() {
    if (!status.isTerminal) return;
    captureSuccessfulResultForRedo();
    // Correcting a first import refusal must still respect skip-existing.
    redoPending = redoPending || status.isSuccessful;
    status = QueueItemStatus.pending;
    errorMessage = null;
    startedAt = null;
    finishedAt = null;
    progress = null;
  }

  /// A newly published result supersedes the artifact snapshot retained for
  /// the pending redo.
  void clearRedoResult() {
    redoPending = false;
    redoResultPath = null;
    redoResultUsesInput = false;
  }

  /// Pin Apple Live Photo handling to one concrete mode.
  void overrideAppleLivePhotoMode(AppleLivePhotoMode mode) {
    appleLivePhotoModeOverride = AppleLivePhotoModeSelection.fromMode(mode);
    appleLivePhotoMode = mode;
  }

  /// Explicitly make this photo's Apple Live Photo handling follow its own
  /// output target, independent of the global default policy.
  void followOutputTargetForAppleLivePhoto() {
    appleLivePhotoModeOverride = AppleLivePhotoModeSelection.followOutputTarget;
  }

  /// Pin embedded Motion Photo handling to one concrete mode.
  void overrideMotionPhotoMode(
    MotionPhotoMode mode, {
    AndroidMotionOptions? androidMotion,
  }) {
    androidMotionOverride = mode == MotionPhotoMode.android
        ? androidMotion
        : null;
    motionPhotoModeOverride = mode;
    motionPhotoMode = mode;
  }

  void clearAppleLivePhotoModeOverride() {
    appleLivePhotoModeOverride = null;
  }

  void clearMotionPhotoModeOverride() {
    motionPhotoModeOverride = null;
    androidMotionOverride = null;
  }

  /// Restore inheritance for all three per-photo override slots in one step.
  void resetPhotoSettings() {
    photoOptions = null;
    appleLivePhotoModeOverride = null;
    clearMotionPhotoModeOverride();
  }

  /// Mirror the resolved edit-mode values into the legacy cache fields used
  /// by the current queue UI and conversion path.
  void applyPhotoSettingsResolution(PhotoSettingsResolution resolution) {
    appleLivePhotoMode = resolution.appleLivePhotoMode;
    motionPhotoMode = resolution.motionPhotoMode;
  }

  String get fileName {
    final uri = Uri.parse(inputPath);
    return uri.pathSegments.isNotEmpty ? uri.pathSegments.last : inputPath;
  }

  String? get captureModeLabel => captureModeFolderName;

  String get classificationLabel {
    if (huaweiPortrait != null && huaweiPortrait!['safeToTransform'] == true) {
      return t('华为人像 → Apple 人像', 'Huawei Portrait → Apple Portrait');
    }
    if (huaweiHdr) {
      return t('华为 HDR', 'Huawei HDR');
    }
    switch (classificationStatus) {
      case 'missing-user-comment':
        return t('无拍摄模式', 'No capture mode');
      case 'malformed-user-comment':
        return t('拍摄模式格式异常', 'Malformed capture mode');
      case 'unknown-flags':
        return t('未知拍摄模式', 'Unknown capture mode');
      case 'unreadable-image':
        return t('无法读取拍摄模式', 'Unreadable capture mode');
      default:
        return captureModeFolderName ?? t('未分类', 'Uncategorized');
    }
  }

  bool get isSuccessful => status.isSuccessful;

  /// A native Huawei HDR skipped by policy has no converted output; file
  /// actions must target the original input. A Huawei portrait that was
  /// successfully converted has an output and should use it.
  bool get actionUsesInput =>
      (status == QueueItemStatus.skippedExisting && outputPath == inputPath) ||
      (huaweiHdr && status == QueueItemStatus.skippedPolicy) ||
      (motionPhoto != null && status == QueueItemStatus.skippedPolicy);

  Duration? get duration {
    if (startedAt == null || finishedAt == null) return null;
    return finishedAt!.difference(startedAt!);
  }
}

/// The result of resolving global defaults, per-photo overrides and the
/// capabilities already recognized for one source photo.
///
/// [editConfig] preserves the values the user edited (or inherited) before
/// source-capability constraints are applied. [effectiveConfig] is the copy
/// that planning, execution and verification may use for this conversion.
/// The two intentionally differ when, for example, Apple-specific requests are
/// hidden by an OPPO/JPEG/Google output or when an embedded Motion Photo's
/// preferred Live Photo composition degrades to still-only for JPEG.
class PhotoSettingsResolution {
  final ConversionConfig editConfig;
  final ConversionConfig effectiveConfig;
  final AppleLivePhotoModeSelection appleLivePhotoModeSelection;
  final AppleLivePhotoMode appleLivePhotoMode;
  final MotionPhotoMode motionPhotoMode;
  final MotionPhotoMode effectiveMotionPhotoMode;
  final bool hasAppleLivePair;
  final bool hasMotionPhoto;
  final AndroidMotionReceipt? androidMotionPlan;

  const PhotoSettingsResolution({
    required this.editConfig,
    required this.effectiveConfig,
    required this.appleLivePhotoModeSelection,
    required this.appleLivePhotoMode,
    required this.motionPhotoMode,
    required this.effectiveMotionPhotoMode,
    required this.hasAppleLivePair,
    required this.hasMotionPhoto,
    this.androidMotionPlan,
  });

  OutputTarget get outputTarget => editConfig.outputTarget;

  MotionFormat? get androidMotionFormat => exportsAndroidMotionPhoto
      ? androidMotionPlan?.container ?? editConfig.androidMotion.format
      : null;

  bool get exportsAndroidMotionPhoto =>
      !hasAppleLivePair &&
      hasMotionPhoto &&
      motionPhotoMode == MotionPhotoMode.android;

  bool get exportsGoogleMotionPhoto =>
      hasAppleLivePair &&
      (appleLivePhotoMode == AppleLivePhotoMode.googleHeic ||
          appleLivePhotoMode == AppleLivePhotoMode.googleJpeg);

  bool get preservesAppleLivePhoto =>
      hasAppleLivePair &&
      appleLivePhotoMode == AppleLivePhotoMode.appleLivePhoto;

  bool get allowsAppleEditing =>
      effectiveConfig.outputMode == OutputMode.apple &&
      effectiveConfig.outputContainer == OutputContainer.heic &&
      !exportsGoogleMotionPhoto;
}

/// Pure per-photo settings resolver shared by import, pairing, details,
/// checkpoint restore and (in later task-B steps) planning/execution.
class PhotoSettingsResolver {
  PhotoSettingsResolver._();

  static PhotoSettingsResolution resolve(
    ConversionConfig globalConfig, {
    PhotoOptions? photoOptions,
    AppleLivePhotoModeSelection? appleLivePhotoModeOverride,
    MotionPhotoMode? motionPhotoModeOverride,
    AndroidMotionOptions? androidMotionOverride,
    AndroidMotionReceipt? androidMotionPlan,
    bool hasAppleLivePair = false,
    bool hasMotionPhoto = false,
  }) {
    final editConfig = globalConfig.copy();
    photoOptions?.applyTo(editConfig);

    final appleSelection =
        appleLivePhotoModeOverride ??
        AppleLivePhotoModeSelection.fromDefaultPolicy(
          globalConfig.appleLivePhotoDefaultPolicy,
        );
    final appleLiveMode = appleSelection.resolve(editConfig.outputTarget);
    final motionMode =
        motionPhotoModeOverride ?? globalConfig.motionPhotoDefaultMode;

    if (androidMotionOverride != null) {
      editConfig.androidMotion = androidMotionOverride;
    }
    final android =
        hasMotionPhoto &&
        !hasAppleLivePair &&
        motionMode == MotionPhotoMode.android;
    final receipt =
        android && androidMotionPlan?.matches(editConfig.androidMotion) == true
        ? androidMotionPlan
        : null;
    var effectiveOutputMode = editConfig.outputMode;
    var effectiveOutputContainer = editConfig.outputContainer;
    if (android) {
      effectiveOutputMode = OutputMode.oppo;
      effectiveOutputContainer =
          (receipt?.container ?? editConfig.androidMotion.format) ==
              MotionFormat.jpeg
          ? OutputContainer.jpeg
          : OutputContainer.heic;
    } else if (hasAppleLivePair) {
      switch (appleLiveMode) {
        case AppleLivePhotoMode.appleLivePhoto:
          effectiveOutputMode = OutputMode.apple;
          effectiveOutputContainer = OutputContainer.heic;
        case AppleLivePhotoMode.googleHeic:
          // Google Motion Photo export is a dedicated non-Apple HEIC pipeline;
          // the coarse output mode only participates in feature gating here.
          effectiveOutputMode = OutputMode.oppo;
          effectiveOutputContainer = OutputContainer.heic;
        case AppleLivePhotoMode.googleJpeg:
          effectiveOutputMode = OutputMode.oppo;
          effectiveOutputContainer = OutputContainer.jpeg;
        case AppleLivePhotoMode.stillOnly:
          break;
      }
    }

    final effectiveConfig = editConfig.copy()
      ..outputMode = effectiveOutputMode
      ..outputContainer = effectiveOutputContainer;
    final googleMotion =
        hasAppleLivePair &&
        (appleLiveMode == AppleLivePhotoMode.googleHeic ||
            appleLiveMode == AppleLivePhotoMode.googleJpeg);
    final allowsAppleEditing =
        effectiveOutputMode == OutputMode.apple &&
        effectiveOutputContainer == OutputContainer.heic &&
        !googleMotion;
    if (!allowsAppleEditing) {
      effectiveConfig.applePhotographicStyles = false;
      effectiveConfig.applePhotographicStyles3 = false;
      effectiveConfig.applePortrait = false;
      effectiveConfig.gainMap444 = false;
    } else {
      // Styles 3 includes the Styles 2 editing layer for planning and
      // verification. The user's earlier Styles 2 edit remains untouched in
      // editConfig, so turning Styles 3 off restores that previous choice.
      effectiveConfig.applePhotographicStyles =
          effectiveConfig.applePhotographicStyles ||
          effectiveConfig.applePhotographicStyles3;
    }

    var effectiveMotionMode = motionMode;
    if (hasMotionPhoto &&
        motionMode == MotionPhotoMode.livePhotoPair &&
        effectiveOutputContainer == OutputContainer.jpeg) {
      effectiveMotionMode = MotionPhotoMode.still;
    }

    return PhotoSettingsResolution(
      editConfig: editConfig,
      effectiveConfig: effectiveConfig,
      appleLivePhotoModeSelection: appleSelection,
      appleLivePhotoMode: appleLiveMode,
      motionPhotoMode: motionMode,
      effectiveMotionPhotoMode: effectiveMotionMode,
      hasAppleLivePair: hasAppleLivePair,
      hasMotionPhoto: hasMotionPhoto,
      androidMotionPlan: receipt,
    );
  }

  static PhotoSettingsResolution resolveForItem(
    ConversionConfig globalConfig,
    QueueItem item,
  ) => resolve(
    globalConfig,
    photoOptions: item.photoOptions,
    appleLivePhotoModeOverride: item.appleLivePhotoModeOverride,
    motionPhotoModeOverride: item.motionPhotoModeOverride,
    androidMotionOverride: item.androidMotionOverride,
    androidMotionPlan: item.androidMotionPlan,
    hasAppleLivePair: item.hasAppleLivePair,
    hasMotionPhoto: item.motionPhoto != null,
  );
}

/// Resolve [item] against [globalConfig] and update its legacy concrete mode
/// caches. The nullable override fields remain the source of truth.
PhotoSettingsResolution resolveAndApplyPhotoSettings(
  ConversionConfig globalConfig,
  QueueItem item,
) {
  final resolution = PhotoSettingsResolver.resolveForItem(globalConfig, item);
  item.applyPhotoSettingsResolution(resolution);
  return resolution;
}

/// Parsed photo shooting parameters (EXIF) and HDR GainMap properties.
class PhotoDetailsModel {
  final bool success;
  final String? errorMessage;
  final String? make;
  final String? model;
  final String? dateTime;
  final String? exposureTime;
  final String? fNumber;
  final String? iso;
  final String? focalLength;
  final String? focalLength35mm;
  final String? exposureBias;
  final int? width;
  final int? height;
  final String? hdrKind;
  final String? hdrParseError;
  final double? edrScale;
  final double? gainMapMax;

  /// OPPO private tail data; `null` for a file without an OPPO tail.
  final OppoTailDetails? oppo;

  /// Xiaomi private photo data; `null` when none of the checked fields exist.
  final XiaomiPrivateDetails? xiaomi;
  final Map<String, dynamic>? apple;
  final bool applePhotographicStyles;
  final bool applePortrait;

  const PhotoDetailsModel({
    required this.success,
    this.errorMessage,
    this.make,
    this.model,
    this.dateTime,
    this.exposureTime,
    this.fNumber,
    this.iso,
    this.focalLength,
    this.focalLength35mm,
    this.exposureBias,
    this.width,
    this.height,
    this.hdrKind,
    this.hdrParseError,
    this.edrScale,
    this.gainMapMax,
    this.oppo,
    this.xiaomi,
    this.apple,
    this.applePhotographicStyles = false,
    this.applePortrait = false,
  });

  factory PhotoDetailsModel.fromJson(Map<String, dynamic> json) {
    return PhotoDetailsModel(
      success: json['success'] == true,
      errorMessage: json['errorMessage'] as String?,
      make: json['make'] as String?,
      model: json['model'] as String?,
      dateTime: json['dateTime'] as String?,
      exposureTime: json['exposureTime'] as String?,
      fNumber: json['fNumber'] as String?,
      iso: json['iso'] as String?,
      focalLength: json['focalLength'] as String?,
      focalLength35mm: json['focalLength35mm'] as String?,
      exposureBias: json['exposureBias'] as String?,
      width: json['width'] as int?,
      height: json['height'] as int?,
      hdrKind: json['hdrKind'] as String?,
      hdrParseError: json['hdrParseError'] as String?,
      edrScale: (json['edrScale'] as num?)?.toDouble(),
      gainMapMax: (json['gainMapMax'] as num?)?.toDouble(),
      oppo: OppoTailDetails.fromJson(json['oppo']),
      xiaomi: XiaomiPrivateDetails.fromJson(json['xiaomi']),
      apple: json['apple'] as Map<String, dynamic>?,
      applePhotographicStyles: json['applePhotographicStyles'] == true,
      applePortrait: json['applePortrait'] == true,
    );
  }

  List<({String label, String value, bool selectable})> get appleRows {
    final rows = <({String label, String value, bool selectable})>[];
    void add(String label, Object? value, {bool selectable = false}) {
      if (value == null) return;
      final text = switch (value) {
        true => t('是', 'Yes'),
        false => t('否', 'No'),
        double v => v.toStringAsFixed(3),
        _ => value.toString(),
      };
      rows.add((label: label, value: text, selectable: selectable));
    }

    final note = apple;
    if (note != null) {
      add(t('MakerNote 版本', 'MakerNote version'), note['version']);
      if (note['colorTemperature'] case final num kelvin) {
        add(t('色温', 'Color temperature'), '$kelvin K');
      }
      add(t('自动曝光稳定', 'AE stable'), note['aeStable']);
      add(t('自动对焦稳定', 'AF stable'), note['afStable']);
      add(t('对焦位置', 'Focus position'), note['focusPosition']);
      add(t('对焦置信度', 'AF confidence'), note['afConfidence']);
      add(t('信噪比', 'Signal-to-noise ratio'), note['signalToNoiseRatio']);
      add('HDRHeadroom (33)', note['hdrHeadroom']);
      add('HDRGain (48)', note['hdrGain']);
      add(t('照片标识', 'Photo ID'), note['photoIdentifier'], selectable: true);
      add(t('内容标识', 'Content ID'), note['contentIdentifier'], selectable: true);
    }
    if (applePhotographicStyles) {
      add(t('摄影风格数据', 'Photographic Styles data'), t('已检测到', 'Detected'));
    }
    if (applePortrait) {
      add(t('人像数据', 'Portrait data'), t('已检测到', 'Detected'));
    }
    return rows;
  }

  String hdrFormatLabel() {
    if (hdrParseError != null && hdrKind == null) {
      return t('HDR 解析失败', 'HDR parse failed');
    }
    if (!success) return t('无法读取', 'Unable to read');
    final kind = hdrKind;
    return switch (kind) {
      null => t('无 (SDR)', 'None (SDR)'),
      'iso' => 'ISO HDR (ISO 21496-1)',
      'apple' => 'Apple HDR Gain Map',
      'uhdr-jpeg' => 'Ultra HDR JPEG',
      'lhdr' || 'uhdr' => 'ProXDR (${kind.toUpperCase()})',
      _ => t('未知 HDR 格式', 'Unknown HDR format'),
    };
  }

  String get edrScaleLabel =>
      edrScale == null ? '-' : '${edrScale!.toStringAsFixed(2)}×';

  String get gainMapMaxLabel {
    final gain = gainMapMax;
    if (gain == null) return '-';
    return "${gain >= 0 ? '+' : ''}${gain.toStringAsFixed(2)} EV";
  }

  String get focalLengthSummary {
    if (focalLength != null && focalLength35mm != null) {
      return '$focalLength (${t('等效', 'equiv.')} $focalLength35mm)';
    }
    return focalLength ?? focalLength35mm ?? '';
  }

  String get dimensionsSummary {
    if (width != null && height != null) {
      final mp = (width! * height!) / 1000000.0;
      return '$width × $height (${mp.toStringAsFixed(1)} MP)';
    }
    return '';
  }
}
