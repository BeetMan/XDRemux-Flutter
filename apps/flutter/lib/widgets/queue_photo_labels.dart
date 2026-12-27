import 'package:flutter/material.dart';

import '../ui/primitives/coloros_chip.dart';
import '../ui/theme/coloros_theme.dart';
import '../ui/primitives/coloros_dropdown.dart';
import '../l10n/l10n.dart';
import '../models/app_models.dart';
import '../services/photo_execution.dart';

Color photoStatusColor(ThemeData theme, QueueItemStatus status) {
  return switch (status) {
    QueueItemStatus.running => theme.colorScheme.primary,
    QueueItemStatus.converted => ColorOsTokens.of(theme).success,
    QueueItemStatus.failed => theme.colorScheme.error,
    _ => theme.colorScheme.onSurfaceVariant,
  };
}

/// The badges describe the input even after the user changes the output.
class QueueSourceLabels extends StatelessWidget {
  const QueueSourceLabels({super.key, required this.item});

  final QueueItem item;

  static String _format(QueueItem item) {
    final format = _sourceFormat(item);
    if (item.status == QueueItemStatus.converted || item.hasRedoResult) {
      return t('原片 · $format', 'Source · $format');
    }
    return format;
  }

  static String _sourceFormat(QueueItem item) {
    if (item.huaweiHdr) return 'Huawei HDR';
    final jpeg = RegExp(
      r'\.jpe?g$',
      caseSensitive: false,
    ).hasMatch(item.inputPath);
    return switch (item.hdrKind) {
      'iso' => 'ISO HDR HEIC',
      'apple' => 'Apple HDR',
      'uhdr-jpeg' => 'Ultra HDR JPEG',
      'uhdr' => jpeg ? 'Ultra HDR JPEG' : 'ProXDR UHDR',
      'lhdr' => 'ProXDR LHDR',
      'sdr' => jpeg ? 'SDR JPEG' : 'SDR HEIC',
      _ => jpeg ? 'JPEG' : 'HEIC',
    };
  }

  static bool _portrait(QueueItem item) =>
      item.captureModeKey == 'portrait' || item.captureModeLabel == '人像';

  static bool _hasPortrait(QueueItem item) =>
      _portrait(item) ||
      item.sourcePortrait ||
      item.huaweiPortrait?['safeToTransform'] == true;

  static String summary(QueueItem item) {
    final type = switch (item) {
      _ when item.motionPhoto?.isDualStream == true => t('双码流', 'Dual stream'),
      _ when item.hasAppleLivePair => t('Apple 实况', 'Apple Live Photo'),
      _ when item.motionPhoto != null => t('动态照片', 'Motion Photo'),
      _ when _hasPortrait(item) => t('人像', 'Portrait'),
      _ => item.captureModeLabel,
    };
    return [
      _format(item),
      if (type != null && type.isNotEmpty) type,
    ].join(' · ');
  }

  @override
  Widget build(BuildContext context) {
    final lightInk = Theme.of(context).brightness == Brightness.dark;
    final neutral = Theme.of(context).colorScheme.onSurfaceVariant;
    final hdr = lightInk
        ? Colors.deepPurple.shade100
        : Colors.deepPurple.shade700;
    final live = lightInk ? Colors.blue.shade100 : Colors.blue.shade800;
    final edit = lightInk ? Colors.orange.shade200 : Colors.orange.shade900;
    final hasHdr =
        item.huaweiHdr || ![null, 'sdr', 'unknown'].contains(item.hdrKind);

    Widget chip(String text, Color color) => ColorOsChip(text, color: color);

    return Wrap(
      spacing: 5,
      runSpacing: 4,
      children: [
        chip(_format(item), hasHdr ? hdr : neutral),
        if (item.hasAppleLivePair)
          chip(t('Apple 实况', 'Apple Live Photo'), live)
        else if (item.motionPhoto != null)
          chip(t('动态照片', 'Motion Photo'), live),
        if (item.motionPhoto?.isDualStream == true)
          chip(t('双码流', 'Dual stream'), live),
        if (_hasPortrait(item)) chip(t('人像', 'Portrait'), edit),
        if (item.sourceStyles > 0)
          chip(
            t(
              '摄影风格 ${item.sourceStyles}',
              'Photographic Styles ${item.sourceStyles}',
            ),
            edit,
          ),
        if (!_portrait(item) && (item.captureModeLabel?.isNotEmpty ?? false))
          chip(item.captureModeLabel!, neutral),
      ],
    );
  }
}

class QueueOutputRow extends StatelessWidget {
  static bool showsSelector(QueueItem item) =>
      (item.hasAppleLivePair || item.motionPhoto != null) &&
      (item.status == QueueItemStatus.pending ||
          item.status == QueueItemStatus.failed);

  const QueueOutputRow({
    super.key,
    required this.item,
    required this.target,
    this.plan,
    required this.onMotionModeChanged,
    this.onAppleLiveModeChanged,
  });

  final QueueItem item;
  final OutputTarget target;
  final PhotoItemPlan? plan;
  final ValueChanged<MotionPhotoMode?> onMotionModeChanged;
  final ValueChanged<AppleLivePhotoMode?>? onAppleLiveModeChanged;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final editedTarget = plan?.resolution.outputTarget ?? target;
    final output = item.status == QueueItemStatus.pending
        ? editedTarget
        : item.completedTarget ?? editedTarget;
    final editable = showsSelector(item);
    final color = theme.colorScheme.primary;
    final style = theme.textTheme.labelSmall?.copyWith(
      color: color,
      fontWeight: FontWeight.w600,
    );
    Widget label(String text) =>
        Text(text, style: style, maxLines: 2, overflow: TextOverflow.ellipsis);

    Widget menu<T extends Enum>(
      T value,
      List<T> modes,
      String Function(T) title,
      ValueChanged<T?>? change,
    ) {
      if (!editable || change == null) return label(title(value));
      return ColorOsDropdown<T>(
        title: t('选择输出方式', 'Choose output'),
        value: value,
        options: {for (final mode in modes) mode: title(mode)},
        description: (mode) => mode == MotionPhotoMode.stillAndVideo
            ? t(
                '提取视频，不生成 Apple 配对 ID',
                'Extract video without an Apple pairing ID',
              )
            : null,
        onChanged: change,
        child: Container(
          constraints: const BoxConstraints(minHeight: 32),
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
          decoration: BoxDecoration(
            color: color.withAlpha(22),
            borderRadius: BorderRadius.circular(7),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Flexible(
                child: IndexedStack(
                  index: modes.indexOf(value),
                  alignment: AlignmentDirectional.centerStart,
                  children: [for (final mode in modes) label(title(mode))],
                ),
              ),
              Icon(Icons.unfold_more_rounded, size: 16, color: color),
            ],
          ),
        ),
      );
    }

    final jpeg = output == OutputTarget.hdrJpeg;
    final still = t('仅静帧', 'Still only');
    Widget destination;
    if (item.hasAppleLivePair) {
      destination = menu(
        item.appleLivePhotoMode,
        AppleLivePhotoMode.values,
        (mode) => switch (mode) {
          AppleLivePhotoMode.appleLivePhoto => t(
            'Apple 实况 · HEIC',
            'Apple Live Photo · HEIC',
          ),
          AppleLivePhotoMode.googleHeic => t(
            'Google 动态照片 · HEIC',
            'Google Motion Photo · HEIC',
          ),
          AppleLivePhotoMode.googleJpeg => t(
            'Google 动态照片 · JPEG',
            'Google Motion Photo · JPEG',
          ),
          AppleLivePhotoMode.stillOnly => '$still · ${output.appTitle}',
        },
        onAppleLiveModeChanged,
      );
    } else if (item.motionPhoto != null) {
      final modes = MotionPhotoMode.values
          .where((m) => !jpeg || m != MotionPhotoMode.livePhotoPair)
          .toList();
      destination = menu(
        modes.contains(item.motionPhotoMode)
            ? item.motionPhotoMode
            : MotionPhotoMode.still,
        modes,
        (mode) => switch (mode) {
          MotionPhotoMode.livePhotoPair => t(
            'Apple 实况 · HEIC',
            'Apple Live Photo · HEIC',
          ),
          MotionPhotoMode.android =>
            (item.status.isSuccessful
                        ? item.completedAndroidMotion
                        : plan?.resolution.androidMotionPlan)
                    ?.summary(
                      plannedQuality: item.status.isSuccessful
                          ? null
                          : plan?.resolution.editConfig.jpegQuality,
                    ) ??
                mode.displayName,
          MotionPhotoMode.still => '$still · ${output.appTitle}',
          MotionPhotoMode.stillAndVideo =>
            '${output.appTitle} + ${t('视频', 'Video')}',
        },
        onMotionModeChanged,
      );
    } else {
      destination = label(output.appTitle);
    }
    return Row(
      children: [
        Icon(Icons.arrow_forward_rounded, size: 15, color: color),
        const SizedBox(width: 5),
        Flexible(child: destination),
      ],
    );
  }
}
