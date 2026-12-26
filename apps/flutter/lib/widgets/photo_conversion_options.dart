import 'package:flutter/material.dart';

import '../l10n/l10n.dart';
import '../models/app_models.dart';
import '../ui/theme/coloros_text.dart';
import 'photo_settings_motion.dart';

Text _selectedDropdownLabel(String label) =>
    Text(label, maxLines: 1, overflow: TextOverflow.ellipsis, softWrap: false);

class PhotoOutputTargetField extends StatelessWidget {
  final OutputTarget value;
  final bool enabled;
  final ValueChanged<OutputTarget>? onChanged;

  const PhotoOutputTargetField({
    super.key,
    required this.value,
    this.enabled = true,
    this.onChanged,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scaler = MediaQuery.textScalerOf(context);
    return LayoutBuilder(
      builder: (context, constraints) {
        final useDropdown = constraints.maxWidth < 560 || scaler.scale(16) > 24;
        if (useDropdown) {
          return DropdownButtonFormField<OutputTarget>(
            initialValue: value,
            style: theme.textTheme.titleSmall,
            itemHeight: null,
            isExpanded: true,
            isDense: false,
            selectedItemBuilder: (_) => [
              for (final target in OutputTarget.values)
                _selectedDropdownLabel(target.appTitle),
            ],
            decoration: InputDecoration(
              labelText: t('输出目标', 'Output target'),
              border: const OutlineInputBorder(),
            ),
            items: [
              for (final target in OutputTarget.values)
                DropdownMenuItem(value: target, child: Text(target.appTitle)),
            ],
            onChanged: !enabled || onChanged == null
                ? null
                : (target) {
                    if (target != null) onChanged!(target);
                  },
          );
        }
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(t('输出目标', 'Output target'), style: theme.textTheme.titleSmall),
            const SizedBox(height: 4),
            SizedBox(
              width: double.infinity,
              child: SegmentedButton<OutputTarget>(
                showSelectedIcon: false,
                segments: [
                  for (final target in OutputTarget.values)
                    ButtonSegment<OutputTarget>(
                      value: target,
                      label: Text(target.appTitle, textAlign: TextAlign.center),
                    ),
                ],
                selected: {value},
                onSelectionChanged: !enabled || onChanged == null
                    ? null
                    : (selection) => onChanged!(selection.first),
              ),
            ),
          ],
        );
      },
    );
  }
}

/// Give long policy names the full row at large text scales.
class PhotoPolicyField<T extends Enum> extends StatelessWidget {
  const PhotoPolicyField({
    super.key,
    required this.title,
    required this.description,
    required this.value,
    required this.options,
    required this.label,
    required this.onChanged,
  });

  final String title;
  final String description;
  final T value;
  final List<T> options;
  final String Function(T) label;
  final ValueChanged<T> onChanged;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(title, style: theme.textTheme.titleSmall),
        DropdownButton<T>(
          value: value,
          isExpanded: true,
          itemHeight: null,
          items: [
            for (final option in options)
              DropdownMenuItem(value: option, child: Text(label(option))),
          ],
          onChanged: (next) {
            if (next != null) onChanged(next);
          },
        ),
        Text(
          description,
          style: theme.textTheme.bodySmall?.copyWith(
            color: theme.colorScheme.onSurfaceVariant,
          ),
        ),
      ],
    );
  }
}

class PhotoQualitySlider extends StatefulWidget {
  final int value;
  final bool enabled;
  final bool commitContinuously;
  final ValueChanged<int>? onChanged;

  const PhotoQualitySlider({
    super.key,
    required this.value,
    this.enabled = true,
    this.commitContinuously = false,
    this.onChanged,
  });

  @override
  State<PhotoQualitySlider> createState() => _PhotoQualitySliderState();
}

class _PhotoQualitySliderState extends State<PhotoQualitySlider> {
  double? _previewValue;
  bool _dragging = false;

  void _commit(double value) {
    widget.onChanged?.call(value.round().clamp(50, 100));
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final shown = (_previewValue ?? widget.value.toDouble()).round();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Wrap(
          spacing: 8,
          runSpacing: 2,
          alignment: WrapAlignment.spaceBetween,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            Text(
              t('主图质量', 'Primary image quality'),
              style: theme.textTheme.titleSmall,
            ),
            Text(
              '$shown',
              style: theme.textTheme.titleSmall?.copyWith(
                fontFeatures: ColorOsText.counterFeatures,
                color: theme.colorScheme.primary,
              ),
            ),
          ],
        ),
        Slider(
          value: (_previewValue ?? widget.value.toDouble()).clamp(50, 100),
          min: 50,
          max: 100,
          divisions: 50,
          label: '$shown',
          onChanged: !widget.enabled || widget.onChanged == null
              ? null
              : (value) {
                  setState(() => _previewValue = value);
                  if (!_dragging || widget.commitContinuously) _commit(value);
                },
          onChangeStart: !widget.enabled || widget.onChanged == null
              ? null
              : (value) {
                  setState(() {
                    _dragging = true;
                    _previewValue = value;
                  });
                },
          onChangeEnd: !widget.enabled || widget.onChanged == null
              ? null
              : (value) {
                  setState(() {
                    _dragging = false;
                    _previewValue = null;
                  });
                  _commit(value);
                },
        ),
        Text(
          t(
            '控制主图 JPEG 压缩质量（默认 95）；主图是有损压缩，增益映射保持高质量以防高光色带。',
            'Controls primary JPEG quality (default 95). The primary image is lossy; the gain map stays high quality to prevent highlight banding.',
          ),
          style: theme.textTheme.bodySmall?.copyWith(
            color: theme.colorScheme.onSurfaceVariant,
          ),
        ),
      ],
    );
  }
}

class PhotoConversionOptionsEditor extends StatelessWidget {
  final OutputTarget outputTarget;
  final int jpegQuality;
  final bool applePhotographicStyles;
  final bool applePhotographicStyles3;
  final bool applePortrait;
  final bool gainMap444;
  final bool enabled;
  final bool showOutputTarget;
  final bool showQuality;
  final bool commitQualityContinuously;
  final bool showAppleEditing;
  final bool appleEditingEnabled;
  final bool showGainMap444;
  final bool sourceHasIsoGainMap;
  final String? portraitRejection;
  final ValueChanged<OutputTarget>? onOutputTargetChanged;
  final ValueChanged<int>? onQualityChanged;
  final ValueChanged<bool>? onStyles2Changed;
  final ValueChanged<bool>? onStyles3Changed;
  final ValueChanged<bool>? onPortraitChanged;
  final ValueChanged<bool>? onGainMap444Changed;

  const PhotoConversionOptionsEditor({
    super.key,
    required this.outputTarget,
    required this.jpegQuality,
    required this.applePhotographicStyles,
    required this.applePhotographicStyles3,
    required this.applePortrait,
    required this.gainMap444,
    this.enabled = true,
    this.showOutputTarget = true,
    this.showQuality = false,
    this.commitQualityContinuously = false,
    this.showAppleEditing = true,
    this.appleEditingEnabled = true,
    this.showGainMap444 = false,
    this.sourceHasIsoGainMap = false,
    this.portraitRejection,
    this.onOutputTargetChanged,
    this.onQualityChanged,
    this.onStyles2Changed,
    this.onStyles3Changed,
    this.onPortraitChanged,
    this.onGainMap444Changed,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final controlsEnabled = enabled;
    final appleEnabled = enabled && appleEditingEnabled;
    final fields = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (showOutputTarget) ...[
          PhotoOutputTargetField(
            value: outputTarget,
            enabled: controlsEnabled,
            onChanged: onOutputTargetChanged,
          ),
          const SizedBox(height: 4),
          PhotoSettingsFade(
            value: outputTarget,
            child: Text(
              outputTarget.appHelp,
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ),
        ],
        if (showQuality) ...[
          const SizedBox(height: 12),
          PhotoQualitySlider(
            value: jpegQuality,
            enabled: controlsEnabled,
            commitContinuously: commitQualityContinuously,
            onChanged: onQualityChanged,
          ),
        ],
        if (showGainMap444) ...[
          const SizedBox(height: 8),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: Text(
              t(
                '新建三通道增益图时使用 4:4:4',
                'Use 4:4:4 for new three-channel gain maps',
              ),
            ),
            subtitle: Text(
              sourceHasIsoGainMap
                  ? t(
                      '已有 ISO HEIC 增益图会按原采样透传；只有新建三通道增益图才使用此选项。',
                      'Existing ISO HEIC gain maps pass through with their original sampling; this option only affects newly created three-channel gain maps.',
                    )
                  : t(
                      '默认使用兼容性更好的 4:2:0。开启后使用软件编码保留完整色度，部分设备可能只能显示 SDR。',
                      'The default 4:2:0 works on more devices. Software encoding preserves full chroma in 4:4:4, but some devices may display only SDR.',
                    ),
            ),
            value: gainMap444,
            onChanged: !appleEnabled || onGainMap444Changed == null
                ? null
                : onGainMap444Changed,
          ),
        ],
        if (showAppleEditing) ...[
          const SizedBox(height: 12),
          Text(
            t('Apple 照片功能（实验性）', 'Apple Photos features (Experimental)'),
            style: theme.textTheme.titleSmall,
          ),
          const SizedBox(height: 4),
          if (!appleEditingEnabled)
            Text(
              t(
                '选择「Apple 标准 HEIC」后可启用以下功能。',
                'Select Apple Standard HEIC to enable these features.',
              ),
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            )
          else
            Text(
              t(
                '转换后可在 Apple“照片”中继续调整以下效果。',
                'You can adjust these effects in Apple Photos after conversion.',
              ),
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: Text(t('摄影风格 2', 'Photographic Styles 2')),
            subtitle: Text(
              applePhotographicStyles3
                  ? t(
                      '摄影风格 3 已包含摄影风格 2。如需单独调整，请先关闭摄影风格 3。',
                      'Photographic Styles 3 includes Styles 2. Turn off Styles 3 to change this setting.',
                    )
                  : t(
                      '可在 Apple“照片”中调整色调、颜色和强度。',
                      'Adjust tone, color and intensity in Apple Photos.',
                    ),
            ),
            value: applePhotographicStyles || applePhotographicStyles3,
            onChanged: !appleEnabled || applePhotographicStyles3
                ? null
                : onStyles2Changed,
          ),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: Text(t('摄影风格 3', 'Photographic Styles 3')),
            subtitle: Text(
              t(
                '包含摄影风格 2，还可调整质感（如柔肤、光晕、胶片）和颗粒。需要 iOS 27 或更高版本。',
                'Includes Styles 2 and adds texture (Soft Skin, Glow or Film) and grain. Requires iOS 27 or later.',
              ),
            ),
            value: applePhotographicStyles3,
            onChanged: !appleEnabled ? null : onStyles3Changed,
          ),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: Text(t('人像模式', 'Portrait Mode')),
            subtitle: Text(
              t(
                '保留原片的景深数据，可在 Apple“照片”中调整背景虚化强度。需要带景深数据的人像原图。',
                'Use the original depth data to adjust background blur in Apple Photos. Requires a portrait with depth data.',
              ),
            ),
            value: applePortrait,
            onChanged: !appleEnabled ? null : onPortraitChanged,
          ),
          if (portraitRejection != null && portraitRejection!.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: Text(
                portraitRejection!,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.error,
                ),
              ),
            ),
        ],
      ],
    );
    return PhotoSettingsSize(child: fields);
  }
}

class PhotoAppleLiveModeField extends StatelessWidget {
  final AppleLivePhotoModeSelection? overrideSelection;
  final AppleLivePhotoModeSelection inheritedSelection;
  final AppleLivePhotoMode concreteMode;
  final OutputTarget editTarget;
  final bool enabled;
  final ValueChanged<AppleLivePhotoModeSelection?> onChanged;

  const PhotoAppleLiveModeField({
    super.key,
    required this.overrideSelection,
    required this.inheritedSelection,
    required this.concreteMode,
    required this.editTarget,
    required this.onChanged,
    this.enabled = true,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final value = overrideSelection == null
        ? 'inherit'
        : overrideSelection!.name;
    final entries = <(String, String, AppleLivePhotoModeSelection?)>[
      (
        'inherit',
        t(
          '使用默认（${inheritedSelection.displayName}）',
          'Use default (${inheritedSelection.displayName})',
        ),
        null,
      ),
      (
        AppleLivePhotoModeSelection.followOutputTarget.name,
        t('跟随输出目标', 'Follow output target'),
        AppleLivePhotoModeSelection.followOutputTarget,
      ),
      for (final selection in AppleLivePhotoModeSelection.values.where(
        (selection) =>
            selection != AppleLivePhotoModeSelection.followOutputTarget,
      ))
        (
          selection.name,
          switch (selection) {
            AppleLivePhotoModeSelection.appleLivePhoto => t(
              '保留 Apple 实况',
              'Keep Apple Live Photo',
            ),
            AppleLivePhotoModeSelection.googleHeic => t(
              'Google 动态照片 HEIC',
              'Google Motion Photo HEIC',
            ),
            AppleLivePhotoModeSelection.googleJpeg => t(
              'Google 动态照片 JPEG',
              'Google Motion Photo JPEG',
            ),
            AppleLivePhotoModeSelection.stillOnly => t('仅静帧', 'Still only'),
            AppleLivePhotoModeSelection.followOutputTarget =>
              selection.displayName,
          },
          selection,
        ),
    ];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        DropdownButtonFormField<String>(
          initialValue: value,
          isExpanded: true,
          isDense: false,
          selectedItemBuilder: (_) => [
            for (final (_, label, _) in entries) _selectedDropdownLabel(label),
          ],
          decoration: InputDecoration(
            labelText: t('实况处理', 'Live Photo handling'),
            border: const OutlineInputBorder(),
          ),
          items: [
            for (final (entryValue, label, _) in entries)
              DropdownMenuItem(value: entryValue, child: Text(label)),
          ],
          onChanged: !enabled
              ? null
              : (selection) {
                  for (final (entryValue, _, mode) in entries) {
                    if (entryValue == selection) {
                      onChanged(mode);
                      return;
                    }
                  }
                },
        ),
        const SizedBox(height: 4),
        PhotoSettingsSize(
          child: PhotoSettingsFade(
            value: concreteMode,
            child: Text(
              t(
                '本次输出：${concreteMode.displayName}',
                'This output: ${concreteMode.displayName}',
              ),
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ),
        ),
      ],
    );
  }
}

class PhotoMotionModeField extends StatelessWidget {
  final MotionPhotoMode? overrideMode;
  final MotionPhotoMode inheritedMode;
  final MotionPhotoMode editMode;
  final MotionPhotoMode effectiveMode;
  final bool jpegOutput;
  final bool enabled;
  final ValueChanged<MotionPhotoMode?> onChanged;

  const PhotoMotionModeField({
    super.key,
    required this.overrideMode,
    required this.inheritedMode,
    required this.editMode,
    required this.effectiveMode,
    required this.jpegOutput,
    required this.onChanged,
    this.enabled = true,
  });

  @override
  Widget build(BuildContext context) {
    final jpegFallback =
        jpegOutput && editMode == MotionPhotoMode.livePhotoPair;
    final theme = Theme.of(context);
    final value = overrideMode == null ? 'inherit' : overrideMode!.name;
    final entries = <(String, String, MotionPhotoMode?)>[
      (
        'inherit',
        t(
          '使用默认（${inheritedMode.displayName}）',
          'Use default (${inheritedMode.displayName})',
        ),
        null,
      ),
      for (final mode in MotionPhotoMode.values)
        (
          mode.name,
          switch (mode) {
            MotionPhotoMode.livePhotoPair => t(
              '合成 Apple 实况',
              'Compose Apple Live Photo',
            ),
            MotionPhotoMode.still => t('仅静帧', 'Still only'),
            MotionPhotoMode.stillAndVideo => t(
              '拆分静帧和视频',
              'Split still and video',
            ),
          },
          mode,
        ),
    ];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        DropdownButtonFormField<String>(
          initialValue: value,
          isExpanded: true,
          isDense: false,
          selectedItemBuilder: (_) => [
            for (final (_, label, _) in entries) _selectedDropdownLabel(label),
          ],
          decoration: InputDecoration(
            labelText: t('动态照片处理', 'Motion Photo handling'),
            border: const OutlineInputBorder(),
          ),
          items: [
            for (final (entryValue, label, _) in entries)
              DropdownMenuItem(value: entryValue, child: Text(label)),
          ],
          onChanged: !enabled
              ? null
              : (selection) {
                  for (final (entryValue, _, mode) in entries) {
                    if (entryValue == selection) {
                      onChanged(mode);
                      return;
                    }
                  }
                },
        ),
        const SizedBox(height: 4),
        PhotoSettingsSize(
          child: PhotoSettingsFade(
            value: (effectiveMode, jpegFallback),
            child: Text(
              jpegFallback
                  ? t(
                      'JPEG 输出不能合成 Apple 实况，本次按仅静帧处理；切回 HEIC 后恢复该选择。',
                      'JPEG output cannot compose an Apple Live Photo, so this run is still-only; returning to HEIC restores the choice.',
                    )
                  : t(
                      '本次输出：${effectiveMode.displayName}',
                      'This output: ${effectiveMode.displayName}',
                    ),
              style: theme.textTheme.bodySmall?.copyWith(
                color: jpegFallback
                    ? theme.colorScheme.tertiary
                    : theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ),
        ),
      ],
    );
  }
}
