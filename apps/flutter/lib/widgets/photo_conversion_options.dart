import 'package:flutter/material.dart';

import '../l10n/l10n.dart';
import '../models/app_models.dart';
import '../ui/primitives/coloros_chip.dart';
import '../ui/primitives/coloros_dropdown.dart';
import '../ui/primitives/coloros_switch.dart';
import '../ui/theme/coloros_text.dart';
import 'photo_settings_motion.dart';
import 'styles3_options_field.dart';
import '../platform_x.dart';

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
        // The detail sidebar has room for two chips per row at normal size.
        final useDropdown = constraints.maxWidth < 340 || scaler.scale(16) > 24;
        if (useDropdown) {
          return ColorOsDropdown<OutputTarget>(
            title: t('输出目标', 'Output target'),
            value: value,
            options: {
              for (final target in OutputTarget.values) target: target.appTitle,
            },
            onChanged: enabled ? onChanged : null,
          );
        }
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(t('输出目标', 'Output target'), style: theme.textTheme.titleSmall),
            const SizedBox(height: 4),
            ColorOsChoiceGroup<OutputTarget>(
              key: const Key('photo-output-targets'),
              values: OutputTarget.values,
              label: (target) => target.appTitle,
              value: value,
              onChanged: enabled ? onChanged : null,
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
        ColorOsDropdown<T>(
          title: title,
          value: value,
          options: {for (final option in options) option: label(option)},
          onChanged: onChanged,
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
  final String? description;
  final ValueChanged<int>? onChanged;

  const PhotoQualitySlider({
    super.key,
    required this.value,
    this.enabled = true,
    this.commitContinuously = false,
    this.description,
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
          widget.description ??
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
  final Styles3Options styles3Options;
  final ValueChanged<Styles3Options>? onStyles3OptionsChanged;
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
    this.styles3Options = const Styles3Options(),
    this.onStyles3OptionsChanged,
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
          ColorOsSwitchRow(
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
          ColorOsSwitchRow(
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
          ColorOsSwitchRow(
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
          if (PlatformX.isDesktop &&
              applePhotographicStyles3 &&
              onStyles3OptionsChanged != null)
            Styles3OptionsField(
              value: styles3Options,
              onChanged: appleEnabled ? onStyles3OptionsChanged : null,
            ),
          ColorOsSwitchRow(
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
        ColorOsDropdown<String>(
          title: t('实况处理', 'Live Photo handling'),
          value: value,
          options: {for (final (key, title, _) in entries) key: title},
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

class AndroidMotionFields extends StatelessWidget {
  final AndroidMotionOptions options;
  final AndroidMotionReceipt? plan;
  final ValueChanged<AndroidMotionOptions>? onChanged;

  const AndroidMotionFields({
    super.key,
    required this.options,
    this.plan,
    required this.onChanged,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ColorOsDropdown<AndroidMotionTarget>(
          title: t('目标相册', 'Target gallery'),
          value: options.target,
          options: {
            for (final target in AndroidMotionTarget.values)
              target: target.label,
          },
          description: (target) => switch (target) {
            AndroidMotionTarget.vivo => t(
              '原片或组合 JPEG',
              'Original or combined JPEG',
            ),
            AndroidMotionTarget.samsung => t(
              '通用 JPEG 或 HEIC',
              'Standard JPEG or HEIC',
            ),
            AndroidMotionTarget.huawei => t(
              '原生 HEIC 或通用格式',
              'Native HEIC or standard',
            ),
            AndroidMotionTarget.honor => t(
              '确认后使用通用格式',
              'Confirm standard format',
            ),
            _ => null,
          },
          onChanged: onChanged == null
              ? null
              : (value) => onChanged!(
                  AndroidMotionOptions(target: value, format: options.format),
                ),
        ),
        ColorOsDropdown<MotionFormat>(
          title: t('动态照片格式', 'Motion Photo format'),
          value: options.format,
          options: {
            for (final format in MotionFormat.values) format: format.label,
          },
          onChanged: onChanged == null
              ? null
              : (value) => onChanged!(
                  AndroidMotionOptions(target: options.target, format: value),
                ),
        ),
        if (plan == null)
          if (options.target.galleryNote case final note?)
            Padding(
              padding: const EdgeInsets.only(bottom: 4),
              child: Text(
                note,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
            ),
        Text(
          switch (options.format) {
            MotionFormat.jpeg when plan?.lossy == true => t(
              '保留主视频，重编码 HEIC 静帧前需确认。',
              'Keeps the main video. Confirm before re-encoding the HEIC still.',
            ),
            _ when plan?.container == MotionFormat.jpeg => t(
              '保留原 JPEG 和主视频，无需重编码。重名时自动编号。',
              'Keeps the original JPEG and main video without re-encoding. Duplicate names get a number.',
            ),
            MotionFormat.source => t(
              '静帧和主视频原样封装为一个文件，重名时自动编号。',
              'Keep the still and main video in one file without re-encoding. Duplicate names get a number.',
            ),
            MotionFormat.jpeg => t(
              '保留主视频和原有 JPEG。HEIC 有可用增益图时转为双层 HDR JPEG，否则转为 SDR。重编码前需确认。',
              'Keeps the main video and existing JPEGs. HEIC stills with a supported gain map become dual-layer HDR JPEGs. Other stills use SDR. Re-encoding requires confirmation.',
            ),
            MotionFormat.heic => t(
              '仅支持 HEIC 原片。JPEG 原片请选择「沿用原格式」。',
              'HEIC originals only. For JPEGs, choose Keep original.',
            ),
          },
          style: theme.textTheme.bodySmall?.copyWith(
            color: theme.colorScheme.onSurfaceVariant,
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
            MotionPhotoMode.android => mode.displayName,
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
        ColorOsDropdown<String>(
          title: t('动态照片处理', 'Motion Photo handling'),
          value: value,
          options: {for (final (key, title, _) in entries) key: title},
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
