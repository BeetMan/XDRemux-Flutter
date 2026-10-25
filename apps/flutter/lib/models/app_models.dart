/// Dart model equivalents of the macOS SwiftUI data types for XDRemux.
library;

import 'dart:io';

import '../l10n/l10n.dart';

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
          : t('Swift 后端仅支持 macOS/iOS。', 'The Swift backend is only available on macOS/iOS.'),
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
        return t('根据原图标记自动选择；适合大多数照片。', 'Chosen automatically from source markers; suits most photos.');
      case OppoCompatMode.on:
        return t('写入 OPPO 兼容标记，优先保证 OPPO 相册识别。', 'Writes OPPO-compatible markers to prioritize OPPO Gallery recognition.');
      case OppoCompatMode.tail:
        return t('写入 OPPO 兼容标记，并完整保留相机附加信息。', 'Writes OPPO-compatible markers and keeps the full camera extras.');
      case OppoCompatMode.iso:
        return t('移除 OPPO 标记，写入标准 ISO HDR 标记。', 'Removes OPPO markers and writes standard ISO HDR markers.');
      case OppoCompatMode.isoNoLocal:
        return t('标准 ISO HDR，并移除本地 HDR 标记。', 'Standard ISO HDR, and removes the local HDR marker.');
      case OppoCompatMode.isoGraph:
        return t('清除路由标记，但保留原始元数据关系图。', 'Clears routing markers but keeps the original metadata relationship graph.');
      case OppoCompatMode.off:
        return t('不修改路由标记；适合 Apple 照片/纯 ISO 输出。', 'Does not modify routing markers; suits Apple Photos / pure ISO output.');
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
        return t('兼容模式开启时完整保留；纯 ISO 输出时移除私有 HDR。', 'Fully preserved when compatibility mode is on; private HDR removed for pure ISO output.');
      case OppoCameraTailMode.off:
        return t('不复制 OPPO 相机尾部元数据。', 'Does not copy OPPO camera tail metadata.');
      case OppoCameraTailMode.watermark:
        return t('仅保留水印及其辅助元数据。', 'Keeps only the watermark and its auxiliary metadata.');
      case OppoCameraTailMode.compact:
        return t('保留水印、人像编辑及必要的 HDR 变换条目。', 'Keeps watermark, portrait edits and required HDR transform entries.');
      case OppoCameraTailMode.preserve:
        return t('原样保留完整相机尾部。', 'Keeps the full camera tail unchanged.');
      case OppoCameraTailMode.preserveWithoutPortrait:
        return t('删除景深、分割和人像编辑条目。', 'Removes depth, segmentation and portrait edit entries.');
      case OppoCameraTailMode.preserveWithoutPortraitOrPrivateHdr:
        return t('同时删除人像编辑和私有 HDR 条目。', 'Removes portrait edits and private HDR entries.');
      case OppoCameraTailMode.preserveWithoutPrivateUhdr:
        return t('仅删除私有 UHDR gain map 条目。', 'Removes only private UHDR gain-map entries.');
      case OppoCameraTailMode.preserveWithoutPrivateHdr:
        return t('删除所有私有 HDR 条目。', 'Removes all private HDR entries.');
      case OppoCameraTailMode.preserveNoUhdr:
        return t('保留结构，但中和私有 UHDR 条目名。', 'Keeps structure but neutralizes private UHDR entry names.');
      case OppoCameraTailMode.preserveNoHdr:
        return t('保留结构，但中和所有私有 HDR 条目名。', 'Keeps structure but neutralizes all private HDR entry names.');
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

enum OutputPlanStatus {
  ready,
  willOverwriteExisting,
  skipsExistingValidOutput,
  duplicateOutput,
  inputMissing,
  outputParentIsFile;

  bool get blocksConversion =>
      this == OutputPlanStatus.duplicateOutput ||
      this == OutputPlanStatus.inputMissing ||
      this == OutputPlanStatus.outputParentIsFile;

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
    }
  }
}

// ---------------------------------------------------------------------------
// ConversionConfig
// ---------------------------------------------------------------------------

/// Xiaomi 17 Ultra "Leica Moment M9" (徕卡一瞬 · M9) offline rendering mode.
enum M9MomentMode {
  off,
  fastLut,
  fullNeural;

  String get appTitle {
    switch (this) {
      case M9MomentMode.off:
        return t('关闭', 'Off');
      case M9MomentMode.fastLut:
        return t('M9 一瞬 · 快速 LUT（推荐，<0.1秒极速）', 'M9 Moment · Fast LUT (Recommended, <0.1s)');
      case M9MomentMode.fullNeural:
        return t('M9 一瞬 · 完整神经网络（离线神经超清）', 'M9 Moment · Full Neural (Offline Super-Res)');
    }
  }

  String get appHelp {
    switch (this) {
      case M9MomentMode.off:
        return t('保持原图色彩与原机增益图，不应用徕卡 M9 CCD 影调。', 'Keep original colors and gain map without Leica M9 CCD rendering.');
      case M9MomentMode.fastLut:
        return t(
          '【推荐，<0.1秒极速】应用小米 17 Ultra 传奇版 M9 AE 重测光 + B2Y IPE（TMC202/CC15/TDL13/Gamma152/CV122）+ LeicaFilter 17³ 3D LUT/暗角颗粒 + 单帧 Ultra HDR 增益图合成。',
          '[Recommended, <0.1s] Applies Xiaomi 17U Legend M9 AE re-metering + B2Y IPE + LeicaFilter 17³ 3D LUT/vignette/grain + single-frame Ultra HDR GainMap synthesis.',
        );
      case M9MomentMode.fullNeural:
        return t(
          '【高精画质，约需十数秒】在 B2Y 基础上完整运行 StyleTransNet（20 层 RDB 神经影调）+ ColorFixNet 纹理高频超分 + LeicaFilter snapshot LUT + Ultra HDR 增益图合成。',
          '[High Precision, ~10-15s] Runs full B2Y IPE + StyleTransNet (20-block RDB neural tone) + ColorFixNet detail super-res + LeicaFilter snapshot LUT + Ultra HDR GainMap.',
        );
    }
  }

  int get rustValue {
    switch (this) {
      case M9MomentMode.off:
        return 0;
      case M9MomentMode.fastLut:
        return 1;
      case M9MomentMode.fullNeural:
        return 2;
    }
  }
}

class ConversionConfig {
  AppLanguage language;
  Family family;
  ConversionBackend backend;
  OutputMode outputMode;
  String? outputDirectory;
  OppoCompatMode oppoCompatibility;
  OppoCameraTailMode oppoCameraTail;
  bool strictTmap;
  bool applePhotographicStyles;
  bool applePortrait;

  /// Photographic Styles 3 (texture + grain): when enabled, Apple output
  /// carries a Standard `texture_styles` item so Photos offers the
  /// texture/grain editing controls on it.
  bool applePhotographicStyles3;
  bool skipExisting;
  int maxConcurrentJobs;
  String fileNameSuffix;
  bool categorizeOutputByMode;
  bool autoSaveToGallery;
  bool hardwareEncode;

  /// Default per-card handling for Motion Photos (per-card choice overrides).
  MotionPhotoMode motionPhotoDefaultMode;

  /// Xiaomi 17 Ultra "Leica Moment M9" (徕卡一瞬 · M9) mode.
  M9MomentMode m9MomentMode;

  /// Leica Moment M9 effect intensity (`0.0 .. 1.0`, default `1.0` = 100%).
  double m9Intensity;

  ConversionConfig({
    this.language = AppLanguage.chinese,
    this.family = Family.auto,
    this.backend = ConversionBackend.rust,
    this.outputMode = OutputMode.oppo,
    this.outputDirectory,
    this.oppoCompatibility = OppoCompatMode.on,
    this.oppoCameraTail = OppoCameraTailMode.automatic,
    this.strictTmap = false,
    this.applePhotographicStyles = false,
    this.applePortrait = false,
    this.applePhotographicStyles3 = false,
    this.skipExisting = true,
    this.maxConcurrentJobs = 4,
    this.fileNameSuffix = '_iso',
    this.categorizeOutputByMode = false,
    this.autoSaveToGallery = false,
    this.hardwareEncode = false,
    this.motionPhotoDefaultMode = MotionPhotoMode.livePhotoPair,
    this.m9MomentMode = M9MomentMode.off,
    this.m9Intensity = 1.0,
  });

  /// Persist to SharedPreferences.
  Map<String, dynamic> toJson() => {
    'language': language.name,
    'family': family.name,
    'backend': backend.name,
    'outputMode': outputMode.name,
    'outputDirectory': outputDirectory,
    'oppoCompatibility': oppoCompatibility.name,
    'oppoCameraTail': oppoCameraTail.name,
    'strictTmap': strictTmap,
    'applePhotographicStyles': applePhotographicStyles,
    'applePortrait': applePortrait,
    'applePhotographicStyles3': applePhotographicStyles3,
    'skipExisting': skipExisting,
    'maxConcurrentJobs': maxConcurrentJobs,
    'fileNameSuffix': fileNameSuffix,
    'categorizeOutputByMode': categorizeOutputByMode,
    'autoSaveToGallery': autoSaveToGallery,
    'hardwareEncode': hardwareEncode,
    'motionPhotoDefaultMode': motionPhotoDefaultMode.name,
    'm9MomentMode': m9MomentMode.name,
    'm9Intensity': m9Intensity,
  };

  factory ConversionConfig.fromJson(Map<String, dynamic> json) {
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
      outputDirectory: json['outputDirectory'] as String?,
      oppoCompatibility: OppoCompatMode.values.firstWhere(
        (e) => e.name == json['oppoCompatibility'],
        orElse: () => OppoCompatMode.on,
      ),
      oppoCameraTail: OppoCameraTailMode.values.firstWhere(
        (e) => e.name == json['oppoCameraTail'],
        orElse: () => OppoCameraTailMode.automatic,
      ),
      strictTmap: json['strictTmap'] as bool? ?? false,
      applePhotographicStyles:
          json['applePhotographicStyles'] as bool? ?? false,
      applePortrait: json['applePortrait'] as bool? ?? false,
      applePhotographicStyles3:
          json['applePhotographicStyles3'] as bool? ?? false,
      skipExisting: json['skipExisting'] as bool? ?? true,
      maxConcurrentJobs: json['maxConcurrentJobs'] as int? ?? 4,
      fileNameSuffix: json['fileNameSuffix'] as String? ?? '_iso',
      categorizeOutputByMode: json['categorizeOutputByMode'] as bool? ?? false,
      autoSaveToGallery: json['autoSaveToGallery'] as bool? ?? false,
      hardwareEncode: json['hardwareEncode'] as bool? ?? false,
      m9MomentMode: M9MomentMode.values.firstWhere(
        (e) => e.name == json['m9MomentMode'],
        orElse: () => M9MomentMode.off,
      ),
      m9Intensity: (json['m9Intensity'] as num?)?.toDouble() ?? 1.0,
      motionPhotoDefaultMode: MotionPhotoMode.values.firstWhere(
        (e) => e.name == json['motionPhotoDefaultMode'],
        orElse: () => MotionPhotoMode.livePhotoPair,
      ),
    );
  }

  ConversionConfig copy() => ConversionConfig(
    language: language,
    family: family,
    backend: backend,
    outputMode: outputMode,
    outputDirectory: outputDirectory,
    oppoCompatibility: oppoCompatibility,
    oppoCameraTail: oppoCameraTail,
    strictTmap: strictTmap,
    applePhotographicStyles: applePhotographicStyles,
    applePortrait: applePortrait,
    applePhotographicStyles3: applePhotographicStyles3,
    skipExisting: skipExisting,
    maxConcurrentJobs: maxConcurrentJobs,
    fileNameSuffix: fileNameSuffix,
    categorizeOutputByMode: categorizeOutputByMode,
    autoSaveToGallery: autoSaveToGallery,
    hardwareEncode: hardwareEncode,
    motionPhotoDefaultMode: motionPhotoDefaultMode,
    m9MomentMode: m9MomentMode,
    m9Intensity: m9Intensity,
  );

  /// Compute output path for a given input file.
  ///
  /// [fallbackDir] is used when [outputDirectory] is null and the platform
  /// requires an app-specific writable directory (e.g. Android scoped storage).
  String outputPathFor(
    String inputPath, {
    String? fallbackDir,
    String? captureModeFolderName,
  }) {
    final input = File(inputPath);
    final baseDirectory = outputDirectory ?? fallbackDir ?? input.parent.path;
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
      RegExp(r'\.(heic|heif|jpg|jpeg|png)$', caseSensitive: false),
      '',
    );
    return '$dir${Platform.pathSeparator}$stem$fileNameSuffix.heic';
  }
}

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
  stillAndVideo;

  String get displayName {
    switch (this) {
      case MotionPhotoMode.livePhotoPair:
        return t('Live Photo 合成', 'Live Photo');
      case MotionPhotoMode.still:
        return t('仅静帧', 'Still only');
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
    return mb >= 1 ? '${mb.toStringAsFixed(1)}MB' : '${(bytes / 1024).round()}KB';
  }

  String get resolutionLabel {
    if (videoWidth != null && videoHeight != null && videoWidth! > 0 && videoHeight! > 0) {
      final is4k = (videoWidth! >= 3840 || videoHeight! >= 3840);
      final tag = is4k ? ' (4K)' : (videoWidth! >= 1920 || videoHeight! >= 1920 ? ' (1080P)' : '');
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
    final ch = audioChannels == 1 ? t('单声道', 'Mono') : (audioChannels == 2 ? t('立体声', 'Stereo') : '');
    return [codec, if (rate.isNotEmpty) rate.trim(), if (ch.isNotEmpty) ch].join(' · ');
  }

  String get dualStreamSummary {
    if (!isDualStream) return t('单码流', 'Single stream');
    final pMb = primaryBytes != null ? (primaryBytes! / (1024 * 1024)).toStringAsFixed(1) : null;
    final sMb = secondaryBytes != null ? (secondaryBytes! / (1024 * 1024)).toStringAsFixed(1) : null;
    if (pMb != null && sMb != null) {
      return t('双码流 (高清主流 ${pMb}MB + 预览代理 ${sMb}MB)', 'Dual stream (Primary ${pMb}MB + Proxy ${sMb}MB)');
    }
    return t('双码流 (高清流 + 预览流)', 'Dual stream (High-res + Preview)');
  }

  Map<String, dynamic> toJson() => {
    'kind': kind,
    'stillBytes': stillBytes,
    'videoBytes': videoBytes,
    'streamCount': streamCount,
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

  factory MotionPhotoSummary.fromJson(Map<String, dynamic> json) => MotionPhotoSummary(
    kind: json['kind'] as String? ?? 'unknown',
    stillBytes: (json['stillBytes'] as num?)?.toInt() ?? 0,
    videoBytes: (json['videoBytes'] as num?)?.toInt() ?? 0,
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
    presentationTimestampUs: (json['presentationTimestampUs'] as num?)?.toInt(),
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
  String? captureModeKey;
  String? captureModeFolderName;
  String? classificationStatus;

  /// "lhdr" or "uhdr" (from the source container), null when not ProXDR.
  String? hdrKind;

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

  /// Per-card handling for Motion Photos. Defaults from the configured
  /// default policy (skip) at ingest time.
  MotionPhotoMode motionPhotoMode;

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
      3 => t('编码 HEVC ${p.current}/${p.total}', 'Encoding HEVC ${p.current}/${p.total}'),
      4 => t('组装输出…', 'Assembling output…'),
      10 => t('M9 场景还原与 AE 测光…', 'M9 AE metering…'),
      11 => t('M9 B2Y 减法美学调色…', 'M9 B2Y tone curve…'),
      12 => t('M9 神经影调推断 (${p.current}/${p.total})…', 'M9 StyleTrans neural (${p.current}/${p.total})…'),
      13 => t('M9 边缘纹理超分 (${p.current}/${p.total})…', 'M9 ColorFix super-res (${p.current}/${p.total})…'),
      14 => t('M9 徕卡 17³ 滤镜与胶片颗粒…', 'M9 Leica 3D LUT & grain…'),
      15 => t('M9 合成 17U 增益图…', 'M9 Ultra HDR GainMap synthesis…'),
      16 => t('M9 组装写入输出…', 'M9 Assembling output…'),
      _ => '',
    };
  }

  /// Whether this item is currently running or processed by the Leica Moment M9 offline engine.
  bool get isM9Active => (progress?.stage != null && progress!.stage >= 10);

  /// Monotonic completion fraction in [0.0, 1.0] across all pipeline stages.
  double get fractionalProgress {
    final p = progress;
    if (p == null || p.stage == 0) return 0.0;
    final subRatio = p.total > 0 ? (p.current / p.total).clamp(0.0, 1.0) : 0.0;
    if (p.stage >= 10) {
      // Leica Moment M9 offline rendering pipeline:
      // Stage 10: 场景还原与 17U AE 测光 (0% ~ 4%)
      // Stage 11: B2Y 减法美学调色 (4% ~ 8%)
      // Stage 12: 神经影调推断 StyleTransNet (8% ~ 54%)
      // Stage 13: 边缘纹理超分修复 ColorFixNet (54% ~ 90%)
      // Stage 14: 徕卡 17³ 滤镜与胶片颗粒 (90% ~ 94%)
      // Stage 15: 合成 17U Ultra HDR 增益图 (94% ~ 97%)
      // Stage 16: 组装写入输出 (97% ~ 100%)
      return switch (p.stage) {
        10 => 0.01 + 0.03 * subRatio,
        11 => 0.04 + 0.04 * subRatio,
        12 => 0.08 + 0.46 * subRatio,
        13 => 0.54 + 0.36 * subRatio,
        14 => 0.90 + 0.04 * subRatio,
        15 => 0.94 + 0.03 * subRatio,
        16 => 0.97 + 0.03 * subRatio,
        _ => subRatio,
      };
    }
    // Standard HDR Remux pipeline:
    // Stage 1: 解析元数据 (0% ~ 10%)
    // Stage 2: 解码JPEG (10% ~ 25%)
    // Stage 3: 编码 HEVC (25% ~ 90%)
    // Stage 4: 组装输出 (90% ~ 100%)
    return switch (p.stage) {
      1 => 0.02 + 0.08 * subRatio,
      2 => 0.10 + 0.15 * subRatio,
      3 => 0.25 + 0.65 * subRatio,
      4 => 0.90 + 0.10 * subRatio,
      _ => subRatio,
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
    this.captureModeKey,
    this.captureModeFolderName,
    this.classificationStatus,
    this.hdrKind,
    this.family,
    this.huaweiHdr = false,
    this.huaweiHasXtstyle = false,
    this.huaweiPortrait,
    this.motionPhoto,
    this.motionPhotoMode = MotionPhotoMode.livePhotoPair,
    this.backend = ConversionBackend.rust,
    this.startedAt,
    this.finishedAt,
    this.progress,
  });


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
      (huaweiHdr && status == QueueItemStatus.skippedPolicy) ||
      (motionPhoto != null && status == QueueItemStatus.skippedPolicy);

  Duration? get duration {
    if (startedAt == null || finishedAt == null) return null;
    return finishedAt!.difference(startedAt!);
  }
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
    );
  }

  String hdrFormatLabel({String? fallbackKind}) {
    if (hdrParseError != null) return t('HDR 解析失败', 'HDR parse failed');
    if (!success) return t('无法读取', 'Unable to read');
    final kind = hdrKind ?? fallbackKind;
    return kind == null ? t('无 (SDR)', 'None (SDR)') : 'ProXDR (${kind.toUpperCase()})';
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
