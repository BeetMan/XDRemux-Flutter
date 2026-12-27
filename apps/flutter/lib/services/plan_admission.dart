import '../l10n/l10n.dart';

/// Why the core's plan refuses to convert a photo.
enum PlanRefusalKind {
  /// The photo is a standard HDR file but damaged: no settings can convert it.
  unusable,

  /// The photo is fine, but what the current settings ask for cannot be
  /// added to it. Changing the settings may make it convertible.
  request,
}

/// One photo the core's plan will not convert, with the core's reason.
class PlanRefusal {
  const PlanRefusal(this.kind, this.reason);

  final PlanRefusalKind kind;

  /// The core's own explanation, shown next to the title.
  final String reason;

  /// Short headline for the queue and the import dialog.
  String get title => switch (kind) {
        PlanRefusalKind.unusable => t('文件损坏，无法转换', 'File is damaged and cannot be converted'),
        PlanRefusalKind.request =>
          t('当前设置无法应用于这张照片', 'The current settings cannot be applied to this photo'),
      };

  /// Text stored on the queue item.
  String get message => '$title：$reason';
}

/// Both the profile verifier and the output planner use these model errors.
String? portableModelError(String? reason) {
  if (reason == null) return null;
  final profile = RegExp(
    r"^Profile '(.+)' not found in models\.json$",
  ).firstMatch(reason)?[1];
  if (profile != null) {
    return t(
      '当前模型目录没有「$profile」档位。请切换模型档位，或选择包含该档位的目录。',
      'This model folder has no “$profile” profile. Choose another profile or a folder that provides it.',
    );
  }
  if (reason ==
          'Select a Portable folder containing models.json or set XDREMUX_MODELS_DIR' ||
      reason ==
          'Set --models-dir or XDREMUX_MODELS_DIR to a folder containing models.json') {
    return t(
      '请选择包含 models.json 的模型目录，或设置 XDREMUX_MODELS_DIR。',
      'Choose a model folder containing models.json or set XDREMUX_MODELS_DIR.',
    );
  }
  return reason;
}

/// Admission shared by every intake path (picker, share, drop, restored queue).
///
/// [plan] is the report of `xdremux_plan_output` for the input under the
/// settings in force. The core checks standard ISO sources and all requests
/// for dual-layer JPEG. Other input families keep their own HEIC policies.
PlanRefusal? planRefusal(Map<String, dynamic>? plan) {
  if (plan == null || plan['success'] != true) return null;
  if (plan['convertible'] == true) return null;
  final classification = plan['classification'];
  final output = plan['output'];
  final isIso = classification is Map && classification['hdrKind'] == 'iso';
  final isJpegContainer = output is Map && output['container'] == 'jpeg';
  if (!isIso && !isJpegContainer) return null;
  final reason = switch (plan['convertError']?.toString()) {
    'source HEIC meta box must precede mdat for OPPO-compatible remux' =>
      plan['isMotionPhoto'] == true
          ? t(
              '这张照片的文件结构不支持「OPPO 兼容 HEIC」。请在队列中改选「Android 动态照片」，或将输出改为「Apple 标准 HEIC」。',
              'This file layout is incompatible with OPPO HEIC. Choose Android Motion Photo in the queue or switch to Apple HEIC.',
            )
          : t(
              '这张照片的文件结构不支持「OPPO 兼容 HEIC」。请改用「Apple 标准 HEIC」。',
              'This file layout is incompatible with OPPO HEIC. Choose Apple HEIC.',
            ),
    'ISO HDR JPEG export requires a HEIC source with an HDR gain map' => t(
      '请用带 HDR 增益图的 HEIC 原片导出 ISO HDR JPEG，或更改输出格式。',
      'To export ISO HDR JPEG, select a HEIC original with an HDR gain map or change the output format.',
    ),
    'The 1×1 identity gain map contains no HDR detail' => t(
      '这张照片的增益图没有 HDR 亮度信息，无法导出 ISO HDR JPEG。请改用 HEIC。',
      'This photo’s gain map contains no HDR detail. Choose HEIC instead of ISO HDR JPEG.',
    ),
    final message => portableModelError(message),
  };
  return PlanRefusal(
    plan['refusalKind'] == 'unusable'
        ? PlanRefusalKind.unusable
        : PlanRefusalKind.request,
    reason == null || reason.isEmpty
        ? t('核心未给出原因', 'The core gave no reason')
        : reason,
  );
}
