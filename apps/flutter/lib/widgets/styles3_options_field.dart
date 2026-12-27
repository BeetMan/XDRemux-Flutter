import 'dart:io';
import 'dart:isolate';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';

import '../ffi/xdremux_ffi.dart';
import '../l10n/l10n.dart';
import '../models/styles3_options.dart';
import '../services/plan_admission.dart';
import '../ui/primitives/coloros_button.dart';
import '../ui/primitives/coloros_dropdown.dart';

Future<Map<String, dynamic>> _verifyModels(Styles3Options options) =>
    Isolate.run(() => XdRemuxFFI.verifyStyles3Models(options));

class Styles3OptionsField extends StatefulWidget {
  final Styles3Options value;
  final ValueChanged<Styles3Options>? onChanged;

  const Styles3OptionsField({super.key, required this.value, this.onChanged});

  @override
  State<Styles3OptionsField> createState() => _Styles3OptionsFieldState();
}

class _Styles3OptionsFieldState extends State<Styles3OptionsField> {
  bool _busy = false;
  String? _message;
  bool _valid = false;

  @override
  void didUpdateWidget(Styles3OptionsField oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.value != oldWidget.value) _message = null;
  }

  Future<void> _chooseFolder() async {
    final options = widget.value;
    final dir = await FilePicker.getDirectoryPath();
    if (mounted && dir != null && widget.value == options) {
      widget.onChanged?.call(widget.value.copyWith(modelsDir: dir));
    }
  }

  Future<void> _verify() async {
    final options = widget.value;
    setState(() {
      _busy = true;
      _message = null;
    });
    try {
      final report = await _verifyModels(options);
      if (!mounted || options != widget.value) return;
      final missing = (report['missingStylesRoles'] as List?) ?? [];
      final valid = report['success'] == true && missing.isEmpty;
      final roles = missing.join(', ');
      final runtime = report['runtimeLibrary'];
      _valid = valid;
      _message = valid
          ? t('模型和运行库可用\n$runtime', 'Models and runtime ready\n$runtime')
          : missing.isNotEmpty
          ? t('缺少模型 $roles', 'Missing models $roles')
          : portableModelError(report['errorMessage']?.toString()) ??
                t('模型验证失败', 'Model verification failed');
    } catch (error) {
      if (!mounted || options != widget.value) return;
      _valid = false;
      _message = error.toString();
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final options = widget.value;
    final onChanged = widget.onChanged;
    final theme = Theme.of(context);
    final values = <Styles3Backend, String>{
      Styles3Backend.auto: t('自动', 'Auto'),
      if (Platform.isMacOS || options.backend == Styles3Backend.apple)
        Styles3Backend.apple: 'Apple Native',
      Styles3Backend.standard: t('Standard 基础版', 'Standard'),
      Styles3Backend.portable: 'Portable',
    };
    final hint = switch (options.backend) {
      Styles3Backend.auto => t(
        '支持的 Mac 使用 Apple Native，其他设备使用 Standard。',
        'Uses Apple Native on supported Macs and Standard elsewhere.',
      ),
      Styles3Backend.apple => t(
        '需要搭载 Apple 芯片的 Mac 和 macOS 27 或更高版本。',
        'Requires an Apple Silicon Mac with macOS 27 or later.',
      ),
      Styles3Backend.standard => t(
        '写入基础纹理和颗粒，不进行人物分割。',
        'Adds texture and grain without person segmentation.',
      ),
      Styles3Backend.portable => t(
        '仅用于静态照片。使用本地模型和 ONNX Runtime，已有风格 3 的照片会重做纹理。',
        'Stills only. Uses local models and ONNX Runtime. Existing Styles 3 textures will be regenerated.',
      ),
    };
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ColorOsDropdown<Styles3Backend>(
          key: const ValueKey('styles3-backend'),
          title: t('摄影风格 3 推理方式', 'Styles 3 inference'),
          value: options.backend,
          options: values,
          onChanged: onChanged == null
              ? null
              : (backend) => onChanged(options.copyWith(backend: backend)),
        ),
        Text(hint, style: theme.textTheme.bodySmall),
        if (options.portable) ...[
          ColorOsDropdown<String>(
            key: const ValueKey('styles3-profile'),
            title: t('模型档位', 'Model profile'),
            value: options.modelProfile,
            options: {
              for (final name in {
                'standard',
                'high-quality',
                options.modelProfile,
              })
                name: name,
            },
            onChanged: onChanged == null
                ? null
                : (profile) =>
                      onChanged(options.copyWith(modelProfile: profile)),
          ),
          SelectableText(
            options.modelsDir.isEmpty
                ? t(
                    '选择包含 models.json 的目录，或设置 XDREMUX_MODELS_DIR。',
                    'Choose a folder containing models.json or set XDREMUX_MODELS_DIR.',
                  )
                : options.modelsDir,
            style: theme.textTheme.bodySmall,
          ),
          const SizedBox(height: 8),
          ColorOsButtonGroup(
            children: [
              ColorOsButton(
                label: t('选择模型目录', 'Model folder'),
                tone: ColorOsButtonTone.secondary,
                onPressed: onChanged == null || _busy ? null : _chooseFolder,
              ),
              if (options.modelsDir.isNotEmpty)
                ColorOsButton(
                  key: const ValueKey('styles3-reset-dir'),
                  label: t('清除目录设置', 'Clear selection'),
                  tone: ColorOsButtonTone.secondary,
                  onPressed: onChanged == null || _busy
                      ? null
                      : () => onChanged(options.copyWith(modelsDir: '')),
                ),
              ColorOsButton(
                key: const ValueKey('styles3-verify'),
                label: _busy
                    ? t('正在验证…', 'Verifying…')
                    : t('验证模型', 'Verify models'),
                busy: _busy,
                onPressed: onChanged == null || _busy ? null : _verify,
              ),
            ],
          ),
          if (_message != null)
            SelectableText(
              _message!,
              style: theme.textTheme.bodySmall?.copyWith(
                color: _valid
                    ? theme.colorScheme.primary
                    : theme.colorScheme.error,
              ),
            ),
        ],
        const SizedBox(height: 8),
      ],
    );
  }
}
