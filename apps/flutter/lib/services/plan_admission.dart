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
    'ISO HDR JPEG export requires a HEIC source with an HDR gain map' => t(
      '请用带 HDR 增益图的 HEIC 原片导出 ISO HDR JPEG，或更改输出格式。',
      'To export ISO HDR JPEG, select a HEIC original with an HDR gain map or change the output format.',
    ),
    'The 1×1 identity gain map contains no HDR detail' => t(
      '这张照片的增益图没有 HDR 亮度信息，无法导出 ISO HDR JPEG。请改用 HEIC。',
      'This photo’s gain map contains no HDR detail. Choose HEIC instead of ISO HDR JPEG.',
    ),
    final message => message,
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
