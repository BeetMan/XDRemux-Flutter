import '../l10n/l10n.dart';

enum AndroidMotionTarget {
  standard('android-standard'),
  oppo('oppo'),
  xiaomi('xiaomi');

  const AndroidMotionTarget(this.wire);
  final String wire;

  String get label => switch (this) {
    standard => t('Android 通用', 'Android standard'),
    oppo => 'OPPO',
    xiaomi => t('小米', 'Xiaomi'),
  };
}

enum MotionFormat {
  source,
  jpeg,
  heic;

  String get label => switch (this) {
    source => t('沿用原格式', 'Keep original'),
    jpeg => 'JPEG',
    heic => 'HEIC',
  };
}

/// The album and still container are one per-photo motion policy. Permission
/// to re-encode an HEIC still belongs to the confirmed round, never to prefs.
class AndroidMotionOptions {
  final AndroidMotionTarget target;
  final MotionFormat format;

  const AndroidMotionOptions({
    this.target = AndroidMotionTarget.standard,
    this.format = MotionFormat.source,
  });

  Map<String, String> toJson() => {
    'androidMotionTarget': target.wire,
    'motionFormat': format.name,
  };

  factory AndroidMotionOptions.fromJson(Map<String, dynamic> json) =>
      AndroidMotionOptions(
        target: AndroidMotionTarget.values.firstWhere(
          (v) => v.wire == json['androidMotionTarget'],
          orElse: () => AndroidMotionTarget.standard,
        ),
        format: MotionFormat.values.firstWhere(
          (v) => v.name == json['motionFormat'],
          orElse: () => MotionFormat.source,
        ),
      );
}

/// The core reports the actual album independently of the request: HEIC
/// always uses the public Android layout, including for OPPO and Xiaomi.
class AndroidMotionReceipt {
  final AndroidMotionOptions request;
  final AndroidMotionTarget effectiveTarget;
  final MotionFormat container;
  final bool lossy;
  final List<String> omittedResources;
  final int? jpegQuality;

  const AndroidMotionReceipt({
    required this.request,
    required this.effectiveTarget,
    required this.container,
    required this.lossy,
    required this.omittedResources,
    this.jpegQuality,
  });

  bool matches(AndroidMotionOptions options) =>
      request.target == options.target && request.format == options.format;

  static AndroidMotionReceipt? read(
    Map<String, dynamic> report,
    AndroidMotionOptions options,
  ) {
    final motion = report['motion'];
    final output = report['output'] ?? report;
    if (report['success'] != true ||
        motion is! Map ||
        motion['target'] != options.target.wire ||
        output is! Map ||
        output['lossy'] is! bool) {
      return null;
    }
    final container = switch (output['container']) {
      'jpeg' => MotionFormat.jpeg,
      'heic' => MotionFormat.heic,
      _ => null,
    };
    final target = AndroidMotionTarget.values
        .where((v) => v.wire == motion['effectiveTarget'])
        .firstOrNull;
    if (container == null || target == null) return null;
    return AndroidMotionReceipt(
      request: options,
      effectiveTarget: target,
      container: container,
      lossy: output['lossy'] as bool,
      omittedResources: List<String>.unmodifiable(
        motion['omittedResources'] ?? const [],
      ),
      jpegQuality: report['jpegQuality'] as int?,
    );
  }

  Map<String, dynamic> toJson() => {
    ...request.toJson(),
    'effectiveTarget': effectiveTarget.wire,
    'container': container.name,
    'lossy': lossy,
    'omittedResources': omittedResources,
    if (jpegQuality != null) 'jpegQuality': jpegQuality,
  };

  factory AndroidMotionReceipt.fromJson(Map<String, dynamic> json) =>
      AndroidMotionReceipt(
        request: AndroidMotionOptions.fromJson(json),
        effectiveTarget: AndroidMotionTarget.values.firstWhere(
          (v) => v.wire == json['effectiveTarget'],
        ),
        container: MotionFormat.values.byName(json['container']),
        lossy: json['lossy'],
        omittedResources: List<String>.unmodifiable(json['omittedResources']),
        jpegQuality: json['jpegQuality'] as int?,
      );

  String summary({int? plannedQuality}) {
    final quality = plannedQuality ?? jpegQuality;
    final name =
        '${effectiveTarget.label} ${t("动态照片", "Motion Photo")} ${container.label}';
    if (!lossy) return name;
    if (quality == null) return '$name · SDR';
    return '$name · SDR · ${t("质量 $quality", "Quality $quality")}';
  }

  String get detail {
    final omissions = omittedResources
        .map(
          (code) => switch (code) {
            'oppoPrivateTrailer' => t('OPPO 私有尾部', 'OPPO private trailer'),
            'oppoPreviewVideo' => t('OPPO 预览视频', 'OPPO preview video'),
            'samsungSEF' => 'Samsung SEF',
            'samsungAutoPlayVideo' => t('三星自动播放视频', 'Samsung autoplay video'),
            'heifAuxiliaryImages' => t('HEIF 辅助图', 'HEIF auxiliary images'),
            _ => code,
          },
        )
        .join(t('、', ', '));
    return [
      t('单文件，保留主视频。', 'Single file with the original main video.'),
      if (effectiveTarget != request.target)
        t('HEIC 使用 Android 通用格式。', 'HEIC uses the standard Android layout.'),
      if (lossy)
        t(
          '静帧转为 8 位 SDR，移除 HDR 增益图。',
          'The still is re-encoded as 8-bit SDR without the HDR gain map.',
        ),
      if (omissions.isNotEmpty) t('不含$omissions。', 'Excludes $omissions.'),
    ].join(t('', ' '));
  }
}
