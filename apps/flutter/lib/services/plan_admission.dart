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
/// settings in force. Only standard HDR (ISO) files are judged here: for
/// those the core's plan refuses exactly what a run would refuse. Other
/// families keep the queue's existing admission, because the core's
/// `convertible` flag does not describe every conversion they support.
PlanRefusal? planRefusal(Map<String, dynamic>? plan) {
  if (plan == null || plan['success'] != true) return null;
  if (plan['convertible'] == true) return null;
  final classification = plan['classification'];
  final output = plan['output'];
  final isIso = classification is Map && classification['hdrKind'] == 'iso';
  final isJpegContainer = output is Map && output['container'] == 'jpeg';
  if (!isIso && !isJpegContainer) return null;
  final reason = plan['convertError']?.toString();
  return PlanRefusal(
    plan['refusalKind'] == 'unusable'
        ? PlanRefusalKind.unusable
        : PlanRefusalKind.request,
    reason == null || reason.isEmpty
        ? t('核心未给出原因', 'The core gave no reason')
        : reason,
  );
}
