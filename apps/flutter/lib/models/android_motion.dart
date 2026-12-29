import '../l10n/l10n.dart';

enum AndroidMotionTarget {
  standard('android-standard'),
  oppo('oppo'),
  xiaomi('xiaomi'),
  vivo('vivo'),
  samsung('samsung'),
  huawei('huawei'),
  honor('honor');

  const AndroidMotionTarget(this.wire);
  final String wire;

  String get label => switch (this) {
    standard => t('Android 通用', 'Android standard'),
    oppo => 'OPPO',
    xiaomi => t('小米', 'Xiaomi'),
    vivo => 'vivo',
    samsung => t('三星', 'Samsung'),
    huawei => t('华为', 'Huawei'),
    honor => t('荣耀', 'HONOR'),
  };

  String? get galleryNote => switch (this) {
    oppo || xiaomi => t(
      'HEIC 使用 Android 通用格式。',
      'HEIC uses the standard Android layout.',
    ),
    vivo => t(
      '完整的 vivo 动态 JPEG 原样保留。其他 JPEG 写入 vivo 封面信息，HEIC 使用 Android 通用格式。',
      'Keeps complete vivo originals. Other JPEGs get vivo cover data. HEIC uses the standard Android layout.',
    ),
    samsung => t(
      '使用 Android 通用格式，保留主视频，省略三星 SEF 和自动播放副流。',
      'Uses the standard Android layout. Keeps the main video and omits Samsung SEF and the autoplay stream.',
    ),
    huawei => t(
      '仅原生 OpenHarmony 动态照片可原样保留为 HEIC。其他情况需确认使用 Android 通用格式。',
      'Only native OpenHarmony HEIC Motion Photos can be kept intact. Other outputs require confirmation to use the standard Android layout.',
    ),
    honor => t(
      '暂不支持荣耀专用格式，转换前需确认使用 Android 通用格式。',
      'The native HONOR format is unavailable. Confirm before using the standard Android layout.',
    ),
    _ => null,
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

String motionJpegConfirmation({required int hdr, required int sdr}) => [
  t(
    '确认后将有损转换 ${hdr + sdr} 张动态照片。原片和主视频保留。',
    'Re-encode ${hdr + sdr} Motion Photo still(s) with lossy compression. Originals and main videos are kept.',
  ),
  if (hdr > 0)
    t(
      '$hdr 张转为双层 HDR JPEG，保留增益图。',
      '$hdr will use dual-layer HDR JPEG with a gain map.',
    ),
  if (sdr > 0)
    t(
      '$sdr 张转为 8 位 SDR JPEG，不含 HDR 增益图。',
      '$sdr will use 8-bit SDR JPEG without a gain map.',
    ),
].join(t('', ' '));

/// Only the album and still container persist. Fallback and re-encoding
/// permissions belong to the confirmed round.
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

/// The actual gallery and on-disk layout come from the core. Older queue
/// records only have the effective gallery and container.
class AndroidMotionReceipt {
  final AndroidMotionOptions request;
  final AndroidMotionTarget effectiveTarget;
  final String? layout;
  final int? vivoImageTime;
  final bool requiresFallbackConfirmation;
  final MotionFormat container;
  final bool lossy;
  final bool? jpegGainMap;
  final List<String> omittedResources;
  final int? jpegQuality;

  const AndroidMotionReceipt({
    required this.request,
    required this.effectiveTarget,
    this.layout,
    this.vivoImageTime,
    this.requiresFallbackConfirmation = false,
    required this.container,
    required this.lossy,
    this.jpegGainMap,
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
      layout: motion['layout'] as String?,
      vivoImageTime: motion['vivoImageTime'] as int?,
      requiresFallbackConfirmation:
          motion['requiresFallbackConfirmation'] == true,
      container: container,
      lossy: output['lossy'] as bool,
      jpegGainMap: motion['jpegGainMap'] as bool?,
      omittedResources: List<String>.unmodifiable(
        motion['omittedResources'] ?? const [],
      ),
      jpegQuality: report['jpegQuality'] as int?,
    );
  }

  Map<String, dynamic> toJson() => {
    ...request.toJson(),
    'effectiveTarget': effectiveTarget.wire,
    if (layout != null) 'layout': layout,
    if (vivoImageTime != null) 'vivoImageTime': vivoImageTime,
    if (requiresFallbackConfirmation) 'requiresFallbackConfirmation': true,
    'container': container.name,
    'lossy': lossy,
    if (jpegGainMap != null) 'jpegGainMap': jpegGainMap,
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
        layout: json['layout'] as String?,
        vivoImageTime: json['vivoImageTime'] as int?,
        requiresFallbackConfirmation:
            json['requiresFallbackConfirmation'] == true,
        lossy: json['lossy'],
        jpegGainMap: json['jpegGainMap'] as bool?,
        omittedResources: List<String>.unmodifiable(json['omittedResources']),
        jpegQuality: json['jpegQuality'] as int?,
      );

  String summary({int? plannedQuality}) {
    final quality = plannedQuality ?? jpegQuality;
    final name = requiresFallbackConfirmation
        ? '${request.target.label} → ${effectiveTarget.label} ${container.label}'
        : '${effectiveTarget.label} ${t("动态照片", "Motion Photo")} ${container.label}';
    if (!lossy) return name;
    final range = jpegGainMap == true ? 'HDR' : 'SDR';
    if (quality == null) return '$name · $range';
    return '$name · $range · ${t("质量 $quality", "Quality $quality")}';
  }

  String get fallbackReason => request.target == AndroidMotionTarget.huawei
      ? t(
          '华为原生格式需要保留原始 OpenHarmony HEIC',
          'Huawei requires the original OpenHarmony HEIC',
        )
      : t('暂不支持荣耀专用格式', 'The native HONOR layout is unavailable');

  String get detail {
    final omissions = omittedResources
        .map(
          (code) => switch (code) {
            'oppoPrivateTrailer' => t('OPPO 私有尾部', 'OPPO private trailer'),
            'oppoPreviewVideo' => t('OPPO 预览视频', 'OPPO preview video'),
            'samsungSEF' => 'Samsung SEF',
            'samsungAutoPlayVideo' => t('三星自动播放视频', 'Samsung autoplay video'),
            'vivoExtInfo' => t('vivo 封面信息', 'vivo cover metadata'),
            'huaweiTrailer' => t('华为私有尾部', 'Huawei private trailer'),
            'heifAuxiliaryImages' => t('HEIF 辅助图', 'HEIF auxiliary images'),
            _ => code,
          },
        )
        .join(t('、', ', '));
    return [
      t('单文件，保留主视频。', 'Single file with the original main video.'),
      if (requiresFallbackConfirmation)
        t(
          '$fallbackReason，使用 Android 通用格式。',
          '$fallbackReason. Uses the standard Android layout.',
        )
      else if (effectiveTarget != request.target)
        t('HEIC 使用 Android 通用格式。', 'HEIC uses the standard Android layout.'),
      if (layout == 'vivo-original')
        t('原样保留 vivo 动态照片。', 'The original vivo Motion Photo is kept intact.'),
      if (layout == 'vivo-combined' && vivoImageTime != null)
        t(
          'vivo 组合照片，封面帧号 $vivoImageTime（30 fps）。',
          'Combined vivo Motion Photo, cover frame $vivoImageTime at 30 fps.',
        ),
      if (layout == 'openharmony-original')
        t(
          '原样保留华为 OpenHarmony HEIC。',
          'The original Huawei OpenHarmony HEIC is kept intact.',
        ),
      if (effectiveTarget == AndroidMotionTarget.samsung)
        t('三星使用 Android 通用格式。', 'Samsung uses the standard Android layout.'),
      if (lossy && jpegGainMap == true)
        t(
          '静帧重编码为双层 HDR JPEG，保留增益图。',
          'The still is re-encoded as a dual-layer HDR JPEG with its gain map.',
        )
      else if (lossy)
        t(
          '静帧转为 8 位 SDR JPEG，不含 HDR 增益图。',
          'The still is re-encoded as an 8-bit SDR JPEG without an HDR gain map.',
        ),
      if (omissions.isNotEmpty) t('不含$omissions。', 'Excludes $omissions.'),
    ].join(t('', ' '));
  }
}
