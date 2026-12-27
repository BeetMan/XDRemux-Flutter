import 'dart:async';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';

import 'models/app_models.dart';
import 'services/apple_oppo_workflow_service.dart';
import 'services/file_action_service.dart';
import 'services/drop_file_service.dart';
import 'services/motion_photo_service.dart';
import 'services/picked_file_resolver.dart';
import 'platform_x.dart';
import 'l10n/l10n.dart';
import 'ui/primitives/coloros_button.dart';
import 'ui/primitives/coloros_chip.dart';
import 'ui/primitives/coloros_switch.dart';
import 'ui/primitives/coloros_group_card.dart';
import 'ui/primitives/coloros_page_bar.dart';

/// Dedicated Apple/OPPO round-trip workflow.
///
/// This page deliberately does not add items to the normal conversion queue:
/// the selected OPPO photo is both the styles-conversion input and the
/// writeback donor, and must stay paired with the returned iPhone photo.
class AppleOppoWorkflowPage extends StatefulWidget {
  const AppleOppoWorkflowPage({super.key});

  @override
  State<AppleOppoWorkflowPage> createState() => _AppleOppoWorkflowPageState();
}

class _AppleOppoWorkflowPageState extends State<AppleOppoWorkflowPage> {
  String? _sourcePath;
  String? _appleEditPath;
  String? _returnedPath;
  String? _finalPath;
  AppleWatermarkPolicy _watermarkPolicy = AppleWatermarkPolicy.preserve;
  OutputMode _outputMode = Platform.isIOS ? OutputMode.apple : OutputMode.oppo;
  bool _restoreWatermark = true;
  bool _running = false;
  StreamSubscription<List<String>>? _dropSubscription;
  String _status = t(
    '请先选择 OPPO 原始照片。',
    'Select the original OPPO photo first.',
  );

  @override
  void initState() {
    super.initState();
    if (Platform.isMacOS) {
      DropFileService.workflowActive = true;
      _dropSubscription = DropFileService.files.listen(_handleDroppedFiles);
    }
  }

  @override
  void dispose() {
    DropFileService.workflowActive = false;
    _dropSubscription?.cancel();
    super.dispose();
  }

  void _handleDroppedFiles(List<String> paths) {
    if (_running) return;
    final candidates = paths.where((path) {
      final lower = path.toLowerCase();
      return lower.endsWith('.heic') || lower.endsWith('.heif');
    }).toList();
    if (candidates.isEmpty || !mounted) return;
    setState(() {
      _returnedPath = candidates.first;
      _finalPath = null;
      _status = t(
        '已拖入 iPhone 回传照片：${_fileLabel(candidates.first)}',
        'Dropped iPhone returned photo: ${_fileLabel(candidates.first)}',
      );
    });
  }

  Future<String?> _pickPhoto() async {
    // file_picker v12: static pickFile for single selection; bytes load
    // lazily via readAsBytes().
    final file = await FilePicker.pickFile(
      type: FileType.custom,
      allowedExtensions: const ['heic', 'heif'],
    );
    if (file == null) return null;
    // Resolve via the shared picker resolver so Android prefers the original
    // file on disk (EXIF GPS intact) instead of file_picker's cache copy,
    // which OEM content providers strip of location data.
    return PickedFileResolver.resolve(
      await PickedFileResolver.fromPlatformFile(file),
    );
  }

  /// OHOS-only gallery pick: PhotoViewPicker with the API-26 HEIC-original
  /// declaration (preferredCompatibleMode=CURRENT), bridged natively.
  static const _ohosGalleryChannel = MethodChannel('xdremux/gallery');

  Future<String?> _pickFromGallery() async {
    try {
      final raw = await _ohosGalleryChannel.invokeMethod<List<dynamic>>(
        'pickImages',
      );
      final paths = (raw ?? []).whereType<String>().toList();
      if (paths.isEmpty) return null;
      return paths.first;
    } on PlatformException catch (e) {
      _showError(
        t(
          '无法打开图库：${e.message ?? e.code}',
          'Cannot open gallery: ${e.message ?? e.code}',
        ),
      );
      return null;
    }
  }

  Future<void> _selectSource({bool fromGallery = false}) async {
    final picked = fromGallery ? await _pickFromGallery() : await _pickPhoto();
    if (picked == null || !mounted) return;
    var path = picked;
    // Motion Photo: the donor must be the still image — the watermark graph,
    // EXIF and ProXDR metadata all live in the still byte range, and the
    // appended video stream would only confuse downstream parsers.
    final motion = await MotionPhotoService.inspect(path);
    var motionNote = '';
    if (motion != null) {
      try {
        path = await MotionPhotoService.extractStillToTemp(path);
        motionNote = t(
          '（动态照片，已取静帧作为原图）',
          ' (motion photo; still extracted as source)',
        );
      } catch (e) {
        _showError(
          t('动态照片静帧提取失败：$e', 'Failed to extract still from motion photo: $e'),
        );
        return;
      }
    }
    if (!mounted) return;
    setState(() {
      _sourcePath = path;
      _appleEditPath = null;
      _returnedPath = null;
      _finalPath = null;
      _status = t(
        '已选择 ${_fileLabel(path)}$motionNote。它也是恢复原机水印和元数据的来源，请保留。',
        'Selected ${_fileLabel(path)}$motionNote. It is also the source for restoring the original watermark and metadata — please keep it.',
      );
    });
  }

  Future<String> _workflowDirectory(String sourcePath) async {
    if (Platform.isMacOS) {
      return File(sourcePath).parent.path;
    }
    final documents = await getApplicationDocumentsDirectory();
    final directory = Directory(
      '${documents.path}${Platform.pathSeparator}xdremux_workflow',
    );
    await directory.create(recursive: true);
    return directory.path;
  }

  String _stem(String path) {
    final name = File(path).uri.pathSegments.last;
    return name.replaceFirst(
      RegExp(r'\.(heic|heif)$', caseSensitive: false),
      '',
    );
  }

  Future<void> _createAppleEditCopy() async {
    final source = _sourcePath;
    if (source == null || _running) return;
    setState(() {
      _running = true;
      _status = t('正在准备 Apple 编辑副本…', 'Preparing Apple edit copy…');
      _returnedPath = null;
      _finalPath = null;
    });
    try {
      final directory = await _workflowDirectory(source);
      final suffix = _watermarkPolicy == AppleWatermarkPolicy.isolate
          ? '.apple-edit-isolated.heic'
          : '.apple-edit.heic';
      final output =
          '$directory${Platform.pathSeparator}${_stem(source)}$suffix';
      final result = await AppleOppoWorkflowService.createAppleStylesCopy(
        sourcePath: source,
        outputPath: output,
        backend: ConversionBackend.rust,
        watermarkPolicy: _watermarkPolicy,
        onStatus: _setStatus,
      );
      if (!mounted) return;
      setState(() {
        _appleEditPath = result;
        _status = t(
          'Apple 编辑副本已生成：${_fileLabel(result)}',
          'Apple edit copy generated: ${_fileLabel(result)}',
        );
      });
    } catch (error) {
      _showError(
        t('Apple 照片摄影风格失败：$error', 'Apple Photographic Styles failed: $error'),
      );
    } finally {
      if (mounted) setState(() => _running = false);
    }
  }

  Future<void> _selectReturnedPhoto({bool fromGallery = false}) async {
    final path = fromGallery ? await _pickFromGallery() : await _pickPhoto();
    if (path == null || !mounted) return;
    setState(() {
      _returnedPath = path;
      _finalPath = null;
      _status = t(
        '已选择 iPhone 回传照片：${_fileLabel(path)}',
        'Selected iPhone returned photo: ${_fileLabel(path)}',
      );
    });
  }

  ({bool canRestore, bool restore, bool passthrough}) get _writebackOptions =>
      AppleOppoWorkflowService.writebackOptions(
        outputMode: _outputMode,
        restoreWatermark: _restoreWatermark,
        hasDonor: _sourcePath != null,
        isIOS: Platform.isIOS,
      );

  void _clearFinalOutput() {
    if (_finalPath != null) {
      _status = t(
        '写回设置已更改，请重新生成最终输出。',
        'Writeback settings changed. Generate the final output again.',
      );
      _finalPath = null;
    }
  }

  Future<void> _writeback() async {
    final returned = _returnedPath;
    final donor = _sourcePath;
    if (returned == null || _running) return;
    if (_outputMode == OutputMode.oppo && donor == null) {
      _showError(
        t(
          'OPPO 兼容输出必须保留 OPPO 原始照片。',
          'OPPO Compatible output requires keeping the original OPPO photo.',
        ),
      );
      return;
    }
    final options = _writebackOptions;
    if (!Platform.isMacOS &&
        !Platform.isIOS &&
        !Platform.isWindows &&
        !Platform.isAndroid &&
        !PlatformX.isOhos) {
      _showError(
        t(
          '当前平台不支持回传照片处理。',
          'This platform does not support returned-photo processing.',
        ),
      );
      return;
    }
    setState(() {
      _running = true;
      _status = t(
        '正在生成最终 ${_outputMode.appTitle} 输出…',
        'Generating final ${_outputMode.appTitle} output…',
      );
    });
    try {
      final directory = await _workflowDirectory(returned);
      final output =
          '$directory${Platform.pathSeparator}${_stem(returned)}.${_outputMode.name}-final.heic';
      if (options.passthrough) {
        await AppleOppoWorkflowService.preserveAppleReturnedPhoto(
          returnedPath: returned,
          outputPath: output,
          onStatus: _setStatus,
        );
      } else {
        final report = await AppleOppoWorkflowService.writebackReturnedPhoto(
          donorPath: donor,
          returnedPath: returned,
          outputPath: output,
          outputMode: _outputMode,
          restoreWatermark: options.restore,
          onStatus: _setStatus,
        );
        // Phase timing from the Rust core (decode/composite/x265/iso/styles).
        debugPrint('[XDRemux][writeback] timings: ${report['timingsMs']}');
      }
      if (!mounted) return;
      setState(() {
        _finalPath = output;
        _status = t(
          '最终输出已生成：${_fileLabel(output)}',
          'Final output generated: ${_fileLabel(output)}',
        );
      });
    } catch (error) {
      _showError(
        options.passthrough
            ? t('处理失败：$error', 'Processing failed: $error')
            : t('写回失败：$error', 'Writeback failed: $error'),
      );
    } finally {
      if (mounted) setState(() => _running = false);
    }
  }

  Future<void> _saveFile(String path) async {
    if (_running) return;
    final destination = await FileActionService.saveFile(
      path,
      suggestedName: _fileLabel(path),
    );
    if (!mounted) return;
    setState(() {
      _status = destination == null
          ? t('保存已取消或失败', 'Save cancelled or failed')
          : PlatformX.isMobile
          ? t('已保存到照片图库', 'Saved to photo library')
          : t(
              '已保存：${_fileLabel(destination)}',
              'Saved: ${_fileLabel(destination)}',
            );
    });
  }

  Widget _fileActions(String path) {
    final mobile = PlatformX.isMobile;
    return Wrap(
      spacing: 8,
      runSpacing: 8,
      children: [
        // OHOS: only share is wired (system share sheet); gallery save and
        // open-with are intentionally hidden until verified on that platform.
        if (!PlatformX.isOhos) ...[
          ColorOsButton(
            onPressed: () => _saveFile(path),
            icon: mobile
                ? Icons.photo_library_outlined
                : Icons.save_alt_outlined,
            label: mobile
                ? t('保存到照片', 'Save to Photos')
                : t('另存为…', 'Save as…'),
          ),
          ColorOsButton(
            tone: ColorOsButtonTone.secondary,
            onPressed: () => FileActionService.openFile(path),
            icon: Icons.open_in_new,
            label: t('打开文件', 'Open file'),
          ),
        ],
        ColorOsButton(
          tone: ColorOsButtonTone.secondary,
          onPressed: () => FileActionService.shareFile(path),
          icon: Icons.share_outlined,
          label: t('分享', 'Share'),
        ),
      ],
    );
  }

  void _setStatus(String value) {
    if (mounted) setState(() => _status = value);
  }

  void _showError(String message) {
    if (!mounted) return;
    setState(() => _status = message);
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  String _fileLabel(String path) => File(path).uri.pathSegments.last;

  bool get _canWriteback =>
      Platform.isMacOS ||
      Platform.isIOS ||
      Platform.isWindows ||
      Platform.isAndroid ||
      PlatformX.isOhos;

  bool get _canFinalizeApple =>
      Platform.isMacOS ||
      Platform.isIOS ||
      Platform.isWindows ||
      Platform.isAndroid ||
      PlatformX.isOhos;

  String get _outputModeHelp {
    if (_writebackOptions.passthrough) {
      return t(
        '保留 Apple 照片回传文件并检查可读性。',
        'Keeps the returned Apple Photos file and checks that it can be read.',
      );
    }
    return _outputMode.appHelp;
  }

  Widget _stepCard({
    required BuildContext context,
    required int step,
    required String title,
    required String description,
    required Widget child,
  }) {
    final theme = Theme.of(context);
    return ColorOsGroupCard(
      key: ValueKey('round-trip-$step'),
      children: [
        Row(
          children: [
            ColorOsChip('$step', color: theme.colorScheme.primary),
            const SizedBox(width: 10),
            Expanded(child: Text(title, style: theme.textTheme.titleMedium)),
          ],
        ),
        const SizedBox(height: 8),
        Text(
          description,
          style: theme.textTheme.bodySmall?.copyWith(
            color: theme.colorScheme.onSurfaceVariant,
          ),
        ),
        const SizedBox(height: 16),
        child,
      ],
    );
  }

  Widget _pathText(String? path, {String empty = ''}) {
    final emptyText = empty.isEmpty ? t('尚未选择', 'Not selected yet') : empty;
    return Text(
      path == null ? emptyText : '${_fileLabel(path)}\n$path',
      maxLines: 3,
      overflow: TextOverflow.ellipsis,
      style: Theme.of(context).textTheme.bodySmall,
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final exportSteps = [
      _stepCard(
        context: context,
        step: 1,
        title: t('选择 OPPO 原始照片', 'Select the original OPPO photo'),
        description: t(
          '选择未经转换的原片，以便回传时恢复水印和拍摄信息。',
          'Choose an unconverted original to restore its watermark and camera metadata later.',
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            _pathText(_sourcePath),
            const SizedBox(height: 10),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                if (PlatformX.isOhos)
                  ColorOsButton(
                    tone: ColorOsButtonTone.secondary,
                    onPressed: _running
                        ? null
                        : () => _selectSource(fromGallery: true),
                    icon: Icons.photo_library_outlined,
                    label: t('从图库选择', 'Choose from gallery'),
                  ),
                ColorOsButton(
                  tone: ColorOsButtonTone.secondary,
                  onPressed: _running ? null : () => _selectSource(),
                  icon: Icons.folder_open_outlined,
                  label: PlatformX.isOhos
                      ? t('从文件选择', 'Choose from files')
                      : t('选择照片', 'Choose photo'),
                ),
              ],
            ),
          ],
        ),
      ),
      const SizedBox(height: 12),
      _stepCard(
        context: context,
        step: 2,
        title: t('生成摄影风格编辑副本', 'Create a Photographic Styles copy'),
        description: t(
          '生成一份可在 iPhone「照片」中编辑的副本，原片保留在原处。',
          'Create an editable copy for Photos on iPhone. The original stays in place.',
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            ColorOsChoiceGroup<AppleWatermarkPolicy>(
              values: AppleWatermarkPolicy.values,
              label: (policy) => policy.appTitle,
              value: _watermarkPolicy,
              onChanged: _running
                  ? null
                  : (policy) => setState(() {
                      _watermarkPolicy = policy;
                      _appleEditPath = null;
                    }),
            ),
            const SizedBox(height: 8),
            Text(_watermarkPolicy.appHelp, style: theme.textTheme.bodySmall),
            const SizedBox(height: 12),
            ColorOsButton(
              onPressed: _sourcePath == null || _running
                  ? null
                  : _createAppleEditCopy,
              icon: Icons.auto_awesome,
              label: t('生成 Apple 照片编辑副本', 'Generate Apple Photos edit copy'),
            ),
            if (_appleEditPath != null) ...[
              const SizedBox(height: 12),
              Text(
                t('Apple 照片编辑副本', 'Apple Photos edit copy'),
                style: theme.textTheme.labelLarge,
              ),
              const SizedBox(height: 4),
              _pathText(_appleEditPath),
              const SizedBox(height: 8),
              _fileActions(_appleEditPath!),
            ],
          ],
        ),
      ),
    ];
    final returnSteps = [
      _stepCard(
        context: context,
        step: 3,
        title: t('在 iPhone 上编辑', 'Edit on iPhone'),
        description: Platform.isIOS
            ? t(
                '将副本分享至「照片」或「文件」，编辑后导出 HEIC。使用原片 HDR 时请勿裁剪或缩放。',
                'Share the copy to Photos or Files, then edit and export as HEIC. Keep the original framing and size to reuse its HDR gain map.',
              )
            : t(
                '将副本传到 iPhone，在「照片」中编辑并导出 HEIC。使用原片 HDR 时请勿裁剪或缩放。',
                'Edit the copy in Photos on your iPhone and export it as HEIC. Keep the original framing and size to reuse its HDR gain map.',
              ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: theme.colorScheme.surfaceContainerLow,
                borderRadius: BorderRadius.circular(16),
              ),
              child: Text(
                Platform.isMacOS
                    ? t(
                        '可从「照片」拖入编辑后的 HEIC 或 HEIF 文件。',
                        'Drag the edited HEIC or HEIF here from Photos.',
                      )
                    : t(
                        '选择编辑后的 HEIC 或 HEIF 文件。',
                        'Select the edited HEIC or HEIF file.',
                      ),
                style: theme.textTheme.bodySmall,
              ),
            ),
            const SizedBox(height: 10),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                if (PlatformX.isOhos)
                  ColorOsButton(
                    tone: ColorOsButtonTone.secondary,
                    onPressed: _running
                        ? null
                        : () => _selectReturnedPhoto(fromGallery: true),
                    icon: Icons.photo_library_outlined,
                    label: t('从图库选择', 'Choose from gallery'),
                  ),
                ColorOsButton(
                  tone: ColorOsButtonTone.secondary,
                  onPressed: _running ? null : () => _selectReturnedPhoto(),
                  icon: Icons.file_download_outlined,
                  label: PlatformX.isOhos
                      ? t('从文件选择', 'Choose from files')
                      : t('选择 iPhone 回传照片', 'Select iPhone returned photo'),
                ),
              ],
            ),
            if (_returnedPath != null) ...[
              const SizedBox(height: 10),
              _pathText(_returnedPath),
            ],
          ],
        ),
      ),
      const SizedBox(height: 12),
      _stepCard(
        context: context,
        step: 4,
        title: t('生成最终照片', 'Make the final photo'),
        description: t(
          'OPPO 兼容模式保留原片的相机尾部数据。Apple 标准模式不附加 OPPO 尾部。',
          'OPPO Compatible keeps the original camera footer. Apple Standard does not add an OPPO footer.',
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            ColorOsSwitchRow(
              title: Text(
                t(
                  '按 OPPO 原始照片恢复可见原机水印',
                  'Restore visible original watermark from OPPO source',
                ),
              ),
              subtitle: Text(
                _writebackOptions.canRestore
                    ? t(
                        '仅在原片有可见水印时恢复。关闭后保留回传画面。',
                        'Restores a visible watermark if present. Turn off to keep the returned image.',
                      )
                    : t(
                        '选择 OPPO 原始照片后可恢复可见水印。',
                        'Select the OPPO original to restore its visible watermark.',
                      ),
              ),
              value: _writebackOptions.restore,
              onChanged:
                  _running || !_canWriteback || !_writebackOptions.canRestore
                  ? null
                  : (value) => setState(() {
                      _restoreWatermark = value;
                      _clearFinalOutput();
                    }),
            ),
            const SizedBox(height: 12),
            ColorOsChoiceGroup<OutputMode>(
              values: OutputMode.values,
              label: (mode) => mode.appTitle,
              value: _outputMode,
              onChanged: _running || !_canFinalizeApple
                  ? null
                  : (mode) => setState(() {
                      _outputMode = mode;
                      _clearFinalOutput();
                    }),
            ),
            const SizedBox(height: 8),
            Text(_outputModeHelp, style: theme.textTheme.bodySmall),
            const SizedBox(height: 12),
            ColorOsButton(
              onPressed:
                  _returnedPath == null ||
                      _running ||
                      (!_canWriteback &&
                          !(_canFinalizeApple &&
                              _outputMode == OutputMode.apple))
                  ? null
                  : _writeback,
              busy: _running,
              icon: Icons.output,
              label: _running
                  ? t('处理中…', 'Processing…')
                  : t('生成最终输出', 'Generate final output'),
            ),
            if (Platform.isWindows || Platform.isAndroid) ...[
              const SizedBox(height: 8),
              Text(
                t(
                  '当前平台由 Rust 完成可见原机水印、OPPO 尾部数据和元数据写回；输出仍需在 Apple/OPPO 设备上做最终兼容性确认。',
                  'On this platform Rust performs the visible-original-watermark, OPPO tail-data and metadata writeback; the output still needs final compatibility confirmation on Apple/OPPO devices.',
                ),
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.tertiary,
                ),
              ),
            ],
            if (Platform.isIOS && !_writebackOptions.passthrough) ...[
              const SizedBox(height: 8),
              Text(
                t(
                  'iOS 写回仍处于实验阶段，请在目标设备上确认输出效果。',
                  'iOS writeback is experimental. Check the result on the target device.',
                ),
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.error,
                ),
              ),
            ],
            if (_finalPath != null) ...[
              const SizedBox(height: 12),
              Text(t('最终文件', 'Final file'), style: theme.textTheme.labelLarge),
              const SizedBox(height: 4),
              _pathText(_finalPath),
              const SizedBox(height: 8),
              _fileActions(_finalPath!),
            ],
          ],
        ),
      ),
    ];
    return Scaffold(
      appBar: colorOsPageBar(
        context,
        title: t('一帧影像，动用两台手机', 'One photo, two phones'),
      ),
      body: SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 1280),
            child: LayoutBuilder(
              builder: (context, constraints) {
                final wide =
                    constraints.maxWidth >= 900 &&
                    MediaQuery.textScalerOf(context).scale(16) <= 24;
                return ListView(
                  padding: const EdgeInsets.fromLTRB(16, 8, 16, 32),
                  children: [
                    if (wide)
                      Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: exportSteps,
                            ),
                          ),
                          const SizedBox(width: 16),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: returnSteps,
                            ),
                          ),
                        ],
                      )
                    else ...[
                      ...exportSteps,
                      const SizedBox(height: 12),
                      ...returnSteps,
                    ],
                    if (_status.isNotEmpty)
                      Padding(
                        padding: const EdgeInsets.only(top: 16),
                        child: Text(
                          _status,
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: theme.colorScheme.primary,
                          ),
                        ),
                      ),
                  ],
                );
              },
            ),
          ),
        ),
      ),
    );
  }
}
