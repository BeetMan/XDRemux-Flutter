import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../l10n/l10n.dart';
import '../models/app_models.dart';
import '../models/xiaomi_private_details.dart';
import '../services/file_action_service.dart';
import '../services/hardware_encoder.dart';
import '../services/output_export_service.dart';
import '../services/photo_details_service.dart';
import '../services/photo_execution.dart';
import 'photo_conversion_options.dart';
import 'photo_details_route.dart';
import 'photo_details_section.dart';
import 'photo_output_summary.dart';
import 'queue_photo_labels.dart';
import 'queue_photo_thumbnail.dart';

abstract class PhotoDetailsHost {
  ValueListenable<int> get queueRevision;
  QueueItem? queueItemById(String itemId);
  PhotoItemPlan? photoExecutionPlanForItem(String itemId);
  bool get canEditQueue;
  bool updatePhotoOptionsForItem(
    String itemId,
    PhotoOptions Function(PhotoOptions options) update,
  );
  bool resetPhotoSettingsForItem(String itemId);
  bool setAppleLivePhotoModeForItem(String itemId, AppleLivePhotoMode mode);
  bool clearAppleLivePhotoModeOverrideForItem(String itemId);
  bool followOutputTargetForAppleLivePhotoItem(String itemId);
  bool setMotionPhotoModeForItem(String itemId, MotionPhotoMode mode);
  bool clearMotionPhotoModeOverrideForItem(String itemId);
  Future<void> convertQueueItem(String itemId);
  Future<void> reconvertQueueItem(String itemId);
  bool canCancelSingleItemRound(String itemId);
  void cancelSingleItemRound(String itemId);
  void showOutputActionsForItem(QueueItem item);
  bool get canSendOriginal;
  Future<void> sendOriginalForItem(QueueItem item);
  void removeQueueItem(String itemId);
  Future<void> saveOutputForItem(QueueItem item);
  Future<void> shareOutputForItem(QueueItem item);
  void revealOutputForItem(QueueItem item);
  Future<void> openOutputForItem(QueueItem item);
  bool get showsMobileGallerySave;
  bool get photoPlanRefreshInProgress;
}

Widget photoDetailRow(
  ThemeData theme,
  String label,
  String value, {
  bool selectable = false,
}) {
  return Padding(
    padding: const EdgeInsets.symmetric(vertical: 4),
    child: Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SizedBox(
          width: 130,
          child: Text(
            label,
            style: theme.textTheme.bodySmall?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
        ),
        const SizedBox(width: 8),
        Expanded(
          child: selectable
              ? SelectableText(
                  value,
                  style: theme.textTheme.bodySmall?.copyWith(
                    fontWeight: FontWeight.w500,
                  ),
                )
              : Text(
                  value,
                  style: theme.textTheme.bodySmall?.copyWith(
                    fontWeight: FontWeight.w500,
                  ),
                ),
        ),
      ],
    ),
  );
}

Widget photoDetailChip(ThemeData theme, String label, {Color? color}) {
  final effective = color ?? theme.colorScheme.onSurfaceVariant;
  return Container(
    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
    decoration: BoxDecoration(
      color: effective.withAlpha(24),
      borderRadius: BorderRadius.circular(6),
      border: Border.all(color: effective.withAlpha(48)),
    ),
    child: Text(
      label,
      style: TextStyle(
        fontSize: 11,
        fontWeight: FontWeight.w600,
        color: effective,
      ),
    ),
  );
}

Color photoStatusColor(QueueItemStatus status) {
  return switch (status) {
    QueueItemStatus.pending => Colors.grey,
    QueueItemStatus.running => Colors.blue,
    QueueItemStatus.converted => Colors.green,
    QueueItemStatus.skippedExisting => Colors.teal,
    QueueItemStatus.skippedPolicy => Colors.teal,
    QueueItemStatus.failed => Colors.red,
    QueueItemStatus.cancelled => Colors.orange,
  };
}

class PhotoDetailsMetadataSections extends StatelessWidget {
  final QueueItem item;
  final PhotoDetailsModel details;
  final String fileSizeMb;
  final bool includeFileSummary;
  final bool includePaths;

  const PhotoDetailsMetadataSections({
    super.key,
    required this.item,
    required this.details,
    required this.fileSizeMb,
    this.includeFileSummary = true,
    this.includePaths = true,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final appleRows = details.appleRows;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (!details.success && details.errorMessage != null)
          Container(
            margin: const EdgeInsets.only(bottom: 12),
            padding: const EdgeInsets.all(10),
            decoration: BoxDecoration(
              color: Colors.red.withAlpha(20),
              borderRadius: BorderRadius.circular(8),
              border: Border.all(color: Colors.red.withAlpha(50)),
            ),
            child: Row(
              children: [
                const Icon(Icons.error_outline, size: 18, color: Colors.red),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    t(
                      'EXIF 解析提示: ${details.errorMessage}',
                      'EXIF parse note: ${details.errorMessage}',
                    ),
                    style: const TextStyle(color: Colors.red, fontSize: 12),
                  ),
                ),
              ],
            ),
          ),
        if (includeFileSummary) ...[
          _buildFileSummaryCard(theme),
          const SizedBox(height: 12),
        ],
        PhotoDetailsSection(
          icon: Icons.camera_alt_outlined,
          title: t('拍摄参数 (EXIF)', 'Shooting Parameters (EXIF)'),
          children: [
            photoDetailRow(
              theme,
              t('设备机型', 'Camera Model'),
              details.model ?? details.make ?? '-',
            ),
            photoDetailRow(
              theme,
              t('镜头光圈', 'Aperture'),
              details.fNumber ?? '-',
            ),
            photoDetailRow(
              theme,
              t('快门速度', 'Shutter Speed'),
              details.exposureTime ?? '-',
            ),
            photoDetailRow(theme, t('感光度 (ISO)', 'ISO'), details.iso ?? '-'),
            photoDetailRow(
              theme,
              t('焦距', 'Focal Length'),
              details.focalLengthSummary.isNotEmpty
                  ? details.focalLengthSummary
                  : '-',
            ),
            photoDetailRow(
              theme,
              t('曝光补偿', 'Exposure Bias'),
              details.exposureBias ?? '-',
            ),
            photoDetailRow(
              theme,
              t('拍摄时间', 'Capture Time'),
              details.dateTime ?? '-',
            ),
            photoDetailRow(
              theme,
              t('图像分辨率', 'Resolution'),
              details.dimensionsSummary.isNotEmpty
                  ? details.dimensionsSummary
                  : '-',
            ),
          ],
        ),
        const SizedBox(height: 12),
        PhotoDetailsSection(
          icon: Icons.hdr_on_outlined,
          title: t('HDR 信息', 'HDR Info'),
          children: [
            photoDetailRow(
              theme,
              t('HDR 格式', 'HDR Format'),
              details.hdrFormatLabel(),
            ),
            if (details.hdrParseError != null)
              photoDetailRow(
                theme,
                t('解析原因', 'Parse error'),
                details.hdrParseError!,
              ),
            photoDetailRow(
              theme,
              t('EDR 亮度倍率', 'EDR Headroom'),
              details.edrScaleLabel,
            ),
            photoDetailRow(
              theme,
              t('最大增益 (GainMap Max)', 'GainMap Max'),
              details.gainMapMaxLabel,
            ),
          ],
        ),
        if (appleRows.isNotEmpty) ...[
          const SizedBox(height: 12),
          PhotoDetailsSection(
            icon: Icons.inventory_2_outlined,
            title: t('苹果私有数据', 'Apple Private Data'),
            children: [
              for (final row in appleRows)
                photoDetailRow(
                  theme,
                  row.label,
                  row.value,
                  selectable: row.selectable,
                ),
            ],
          ),
        ],
        if (details.oppo != null) ...[
          const SizedBox(height: 12),
          PhotoDetailsSection(
            icon: Icons.inventory_2_outlined,
            title: t('OPPO 私有数据', 'OPPO Private Data'),
            children: [
              for (final row in details.oppo!.rows())
                photoDetailRow(
                  theme,
                  row.label,
                  row.value,
                  selectable: row.selectable,
                ),
            ],
          ),
        ],
        if (details.xiaomi != null && details.xiaomi!.rows().isNotEmpty) ...[
          const SizedBox(height: 12),
          _buildXiaomiSection(theme, details.xiaomi!),
        ],
        if (item.motionPhoto != null) ...[
          const SizedBox(height: 12),
          PhotoDetailsSection(
            icon: Icons.motion_photos_on_outlined,
            title: t('实况照片 (Live / Motion Photo)', 'Live / Motion Photo'),
            children: [
              if (item.motionPhoto!.resolutionLabel.isNotEmpty)
                photoDetailRow(
                  theme,
                  t('视频流分辨率', 'Video Resolution'),
                  item.motionPhoto!.resolutionLabel,
                ),
              if (item.motionPhoto!.durationLabel.isNotEmpty)
                photoDetailRow(
                  theme,
                  t('视频时长', 'Duration'),
                  '${item.motionPhoto!.durationLabel}${item.motionPhoto!.frameCount != null ? " (${item.motionPhoto!.frameCount} 帧)" : ""}',
                ),
              if (item.motionPhoto!.fpsLabel.isNotEmpty ||
                  item.motionPhoto!.videoCodec != null)
                photoDetailRow(
                  theme,
                  t('编码与帧率', 'Codec & Frame Rate'),
                  [
                    if (item.motionPhoto!.videoCodec != null)
                      item.motionPhoto!.videoCodec!.toUpperCase() == 'HVC1'
                          ? 'HEVC (H.265)'
                          : item.motionPhoto!.videoCodec!.toUpperCase(),
                    if (item.motionPhoto!.fpsLabel.isNotEmpty)
                      item.motionPhoto!.fpsLabel,
                  ].join(' / '),
                ),
              photoDetailRow(
                theme,
                t('音频轨道', 'Audio Track'),
                item.motionPhoto!.audioLabel,
              ),
              photoDetailRow(
                theme,
                t('码流架构', 'Stream Architecture'),
                item.motionPhoto!.dualStreamSummary,
              ),
              photoDetailRow(
                theme,
                t('数据大小', 'Video Track Size'),
                item.motionPhoto!.videoSizeLabel,
              ),
              if (item.motionPhoto!.presentationTimestampUs != null)
                photoDetailRow(
                  theme,
                  t('封面静帧时间点', 'Still Image Time'),
                  '${(item.motionPhoto!.presentationTimestampUs! / 1000000.0).toStringAsFixed(3)}s (${item.motionPhoto!.presentationTimestampUs} µs)',
                ),
              photoDetailRow(
                theme,
                t('封装格式', 'Container Format'),
                item.motionPhoto!.kind,
              ),
              photoDetailRow(
                theme,
                t('转换处理策略', 'Processing Policy'),
                item.motionPhotoMode.displayName,
              ),
            ],
          ),
        ],
        if (includePaths) ...[
          const SizedBox(height: 12),
          PhotoDetailsSection(
            icon: Icons.folder_outlined,
            title: t('文件与路径', 'Files & Paths'),
            children: [
              photoDetailRow(
                theme,
                t('输入路径', 'Input Path'),
                item.inputPath,
                selectable: true,
              ),
              photoDetailRow(
                theme,
                t('输出路径', 'Output Path'),
                item.outputPath,
                selectable: true,
              ),
            ],
          ),
        ],
      ],
    );
  }

  Widget _buildFileSummaryCard(ThemeData theme) {
    return Card(
      elevation: 0,
      color: theme.colorScheme.surfaceContainerHighest.withAlpha(120),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SelectableText(
              item.fileName,
              style: theme.textTheme.titleSmall?.copyWith(
                fontWeight: FontWeight.bold,
              ),
            ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                photoDetailChip(theme, '$fileSizeMb MB'),
                if (details.hdrParseError != null || details.hdrKind != null)
                  photoDetailChip(
                    theme,
                    details.hdrFormatLabel(),
                    color: details.hdrParseError != null
                        ? Colors.red
                        : Colors.orange,
                  ),
                if (item.motionPhoto != null)
                  photoDetailChip(
                    theme,
                    t('实况照片', 'Live Photo'),
                    color: Colors.blue,
                  ),
                photoDetailChip(
                  theme,
                  item.status.displayName,
                  color: photoStatusColor(item.status),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildXiaomiSection(ThemeData theme, XiaomiPrivateDetails xiaomi) {
    return Card(
      elevation: 0,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: BorderSide(
          color: theme.colorScheme.outlineVariant.withAlpha(100),
        ),
      ),
      child: Theme(
        data: theme.copyWith(dividerColor: Colors.transparent),
        child: ExpansionTile(
          initiallyExpanded: true,
          tilePadding: const EdgeInsets.symmetric(horizontal: 14),
          childrenPadding: const EdgeInsets.fromLTRB(14, 0, 14, 12),
          title: PhotoDetailsHeading(
            icon: Icons.inventory_2_outlined,
            title: t('小米私有数据', 'Xiaomi Private Data'),
          ),
          children: [
            for (final row in xiaomi.rows())
              photoDetailRow(theme, row.label, row.value),
          ],
        ),
      ),
    );
  }
}

String photoDetailsClipboardText(
  QueueItem item,
  PhotoDetailsModel details,
  String fileSizeMb,
) {
  final buffer = StringBuffer();
  buffer.writeln('【${item.fileName}】');
  buffer.writeln('文件大小: $fileSizeMb MB');
  buffer.writeln('--- 拍摄参数 (EXIF) ---');
  buffer.writeln('设备机型: ${details.model ?? details.make ?? "-"}');
  buffer.writeln('镜头光圈: ${details.fNumber ?? "-"}');
  buffer.writeln('快门速度: ${details.exposureTime ?? "-"}');
  buffer.writeln('感光度 (ISO): ${details.iso ?? "-"}');
  buffer.writeln(
    '焦距: ${details.focalLengthSummary.isNotEmpty ? details.focalLengthSummary : "-"}',
  );
  buffer.writeln('曝光补偿: ${details.exposureBias ?? "-"}');
  buffer.writeln('拍摄时间: ${details.dateTime ?? "-"}');
  buffer.writeln(
    '图像分辨率: ${details.dimensionsSummary.isNotEmpty ? details.dimensionsSummary : "-"}',
  );
  buffer.writeln('--- HDR 信息 ---');
  buffer.writeln('HDR 格式: ${details.hdrFormatLabel()}');
  buffer.writeln('EDR 亮度倍率: ${details.edrScaleLabel}');
  buffer.writeln('最大增益: ${details.gainMapMaxLabel}');
  buffer.writeln('--- 路径 ---');
  buffer.writeln('输入: ${item.inputPath}');
  buffer.writeln('输出: ${item.outputPath}');
  return buffer.toString();
}

class PhotoDetailsContent extends StatelessWidget {
  final QueueItem item;
  final PhotoDetailsModel details;
  final String fileSizeMb;
  final bool isBottomSheet;

  const PhotoDetailsContent({
    super.key,
    required this.item,
    required this.details,
    required this.fileSizeMb,
    this.isBottomSheet = false,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (isBottomSheet)
          Center(
            child: Container(
              margin: const EdgeInsets.only(top: 8, bottom: 4),
              width: 36,
              height: 4,
              decoration: BoxDecoration(
                color: colorScheme.onSurfaceVariant.withAlpha(80),
                borderRadius: BorderRadius.circular(2),
              ),
            ),
          ),
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 12, 12, 12),
          child: Row(
            children: [
              Icon(Icons.info_outline, color: colorScheme.primary, size: 22),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  t('照片详情', 'Photo Details'),
                  style: theme.textTheme.titleMedium?.copyWith(
                    fontWeight: FontWeight.bold,
                  ),
                ),
              ),
              IconButton(
                icon: const Icon(Icons.close),
                tooltip: t('关闭', 'Close'),
                onPressed: () => Navigator.of(context).pop(),
              ),
            ],
          ),
        ),
        const Divider(height: 1),
        Flexible(
          child: ListView(
            shrinkWrap: true,
            padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 12),
            children: [
              PhotoDetailsMetadataSections(
                item: item,
                details: details,
                fileSizeMb: fileSizeMb,
              ),
            ],
          ),
        ),
        const Divider(height: 1),
        SafeArea(
          top: false,
          left: false,
          right: false,
          bottom: isBottomSheet,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                OutlinedButton.icon(
                  icon: const Icon(Icons.copy, size: 16),
                  label: Text(t('复制全部信息', 'Copy Details')),
                  onPressed: () {
                    Clipboard.setData(
                      ClipboardData(
                        text: photoDetailsClipboardText(
                          item,
                          details,
                          fileSizeMb,
                        ),
                      ),
                    );
                    ScaffoldMessenger.of(context).showSnackBar(
                      SnackBar(
                        content: Text(t('已复制到剪贴板', 'Copied to clipboard')),
                      ),
                    );
                  },
                ),
                const SizedBox(width: 10),
                FilledButton(
                  onPressed: () => Navigator.of(context).pop(),
                  child: Text(t('关闭', 'Close')),
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }
}

class PhotoDetailsSession extends StatefulWidget {
  final String itemId;
  final PhotoDetailsHost host;
  final PhotoDetailsModel? details;
  final String? fileSizeMb;
  final PhotoDetailsFlightController? flight;

  const PhotoDetailsSession({
    super.key,
    required this.itemId,
    required this.host,
    this.details,
    this.fileSizeMb,
    this.flight,
  });

  @override
  State<PhotoDetailsSession> createState() => _PhotoDetailsSessionState();
}

class _PhotoDetailsSessionState extends State<PhotoDetailsSession> {
  bool _editingCompleted = false;
  bool _launchingConversion = false;
  double _narrowExtent = 0.92;
  PhotoDetailsModel? _details;
  String? _fileSizeMb;
  bool _metadataReady = false;
  String? _metadataError;
  int _loadGeneration = 0;
  bool? _openedNarrow;

  PhotoDetailsModel get _resolvedDetails =>
      _details ?? widget.details ?? const PhotoDetailsModel(success: true);

  String get _resolvedFileSize => _fileSizeMb ?? widget.fileSizeMb ?? '-';

  bool get _canCopyDetails =>
      _metadataReady && _metadataError == null && _details?.success != false;

  @override
  void initState() {
    super.initState();
    widget.host.queueRevision.addListener(_onQueueChanged);
    widget.flight?.addListener(_onFlightChanged);
    if (widget.details != null && widget.fileSizeMb != null) {
      _details = widget.details;
      _fileSizeMb = widget.fileSizeMb;
      _metadataReady = true;
    } else {
      _startMetadataLoad();
    }
  }

  @override
  void didUpdateWidget(PhotoDetailsSession oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.itemId != widget.itemId) {
      _loadGeneration++;
      _details = widget.details;
      _fileSizeMb = widget.fileSizeMb;
      _metadataReady = widget.details != null && widget.fileSizeMb != null;
      _metadataError = null;
      if (!_metadataReady) _startMetadataLoad();
    }
  }

  @override
  void dispose() {
    _loadGeneration++;
    widget.host.queueRevision.removeListener(_onQueueChanged);
    widget.flight?.removeListener(_onFlightChanged);
    super.dispose();
  }

  void _onFlightChanged() {
    if (mounted) setState(() {});
  }

  Future<void> _startMetadataLoad() async {
    final generation = ++_loadGeneration;
    final item = widget.host.queueItemById(widget.itemId);
    if (item == null) return;
    try {
      final snapshot = await PhotoDetailsService.load(item.inputPath);
      if (!mounted || generation != _loadGeneration) return;
      setState(() {
        _details = snapshot.details;
        _fileSizeMb = snapshot.fileSizeMb;
        _metadataReady = true;
        _metadataError =
            snapshot.fileError ??
            (snapshot.details.success ? null : snapshot.details.errorMessage);
      });
    } catch (e) {
      if (!mounted || generation != _loadGeneration) return;
      setState(() {
        _details = PhotoDetailsModel(
          success: false,
          errorMessage: e.toString(),
        );
        _fileSizeMb = '-';
        _metadataReady = true;
        _metadataError = e.toString();
      });
    }
  }

  void _onQueueChanged() {
    if (!mounted) return;
    final item = widget.host.queueItemById(widget.itemId);
    if (item == null) {
      scheduleMicrotask(() {
        if (!mounted) return;
        final navigator = Navigator.maybeOf(context);
        if (navigator?.canPop() == true) navigator!.pop();
      });
      return;
    }
    setState(() {});
  }

  Future<void> _startConversion(bool rerun) async {
    if (_launchingConversion) return;
    setState(() => _launchingConversion = true);
    try {
      if (rerun) {
        await widget.host.reconvertQueueItem(widget.itemId);
      } else {
        await widget.host.convertQueueItem(widget.itemId);
      }
    } finally {
      if (mounted) setState(() => _launchingConversion = false);
    }
  }

  AppleLivePhotoMode? _fixedAppleMode(AppleLivePhotoModeSelection selection) {
    return switch (selection) {
      AppleLivePhotoModeSelection.appleLivePhoto =>
        AppleLivePhotoMode.appleLivePhoto,
      AppleLivePhotoModeSelection.googleHeic => AppleLivePhotoMode.googleHeic,
      AppleLivePhotoModeSelection.googleJpeg => AppleLivePhotoMode.googleJpeg,
      AppleLivePhotoModeSelection.stillOnly => AppleLivePhotoMode.stillOnly,
      AppleLivePhotoModeSelection.followOutputTarget => null,
    };
  }

  String _blockText(QueueItem item, PhotoItemPlan plan) {
    final admission = item.admissionIssue?.message;
    if (admission != null && admission.isNotEmpty) return admission;
    if (plan.blockers.isEmpty) return '';
    final block = plan.blockers.first;
    final label = switch (block.kind) {
      PhotoPlanBlockKind.inputMissing => t('输入文件不可用', 'Input file unavailable'),
      PhotoPlanBlockKind.unsupportedInput => t(
        '输入格式不支持',
        'Unsupported input format',
      ),
      PhotoPlanBlockKind.admissionChecking => t(
        '正在检查这张照片',
        'Checking this photo',
      ),
      PhotoPlanBlockKind.admissionBlocked => t(
        '当前设置无法应用于这张照片',
        'The current settings cannot be applied to this photo',
      ),
      PhotoPlanBlockKind.outputIsInput => t(
        '输出路径不能覆盖输入原件',
        'The output path cannot overwrite the original input',
      ),
      PhotoPlanBlockKind.outputParentIsFile => t(
        '输出目录被文件占用',
        'The output directory is occupied by a file',
      ),
      PhotoPlanBlockKind.duplicateOutput => t(
        '输出路径与另一张照片冲突',
        'The output path conflicts with another photo',
      ),
      PhotoPlanBlockKind.protectedInput => t(
        '输出会覆盖另一张照片的原始文件',
        'The output would overwrite another photo\'s original file',
      ),
      PhotoPlanBlockKind.protectedOutput => t(
        '输出会覆盖另一张照片已发布的成品',
        'The output would overwrite another photo\'s published result',
      ),
    };
    return block.path == null ? label : '$label\n${block.path}';
  }

  @override
  Widget build(BuildContext context) {
    final item = widget.host.queueItemById(widget.itemId);
    if (item == null) return const SizedBox.shrink();
    final plan = widget.host.photoExecutionPlanForItem(widget.itemId);
    if (plan == null) return const SizedBox.shrink();
    final resolution = plan.resolution;
    final theme = Theme.of(context);
    final screenSize = MediaQuery.sizeOf(context);
    final animation = ModalRoute.of(context)?.animation;
    final inFlight =
        animation != null &&
        animation.status != AnimationStatus.completed &&
        animation.status != AnimationStatus.dismissed;
    _openedNarrow ??= screenSize.width < 640;
    final narrow = inFlight ? _openedNarrow! : screenSize.width < 640;
    final scaler = MediaQuery.textScalerOf(context);

    final isSuccessful = item.isSuccessful;
    final editingLocked =
        !widget.host.canEditQueue ||
        item.status == QueueItemStatus.running ||
        (isSuccessful && !_editingCompleted);
    final showEditor = !isSuccessful || _editingCompleted;
    final actualResult = isSuccessful;
    final output = describePhotoOutput(item, plan, actualResult: actualResult);
    final previousOutput = item.hasRedoResult
        ? describePhotoOutput(
            item,
            plan,
            actualResult: true,
            actualOutputPath: resultOutputPathFor(item),
            actualUsesInput: resultUsesInputFor(item),
            actualArtifactPaths: currentOutputFilePaths(item),
          )
        : null;
    final blockText = _blockText(item, plan);
    final fixedAppleContainer =
        item.hasAppleLivePair &&
        resolution.appleLivePhotoModeSelection !=
            AppleLivePhotoModeSelection.followOutputTarget &&
        resolution.appleLivePhotoModeSelection !=
            AppleLivePhotoModeSelection.stillOnly;
    final showQuality =
        resolution.effectiveConfig.outputContainer == OutputContainer.jpeg;
    final showAppleEditing = resolution.allowsAppleEditing;
    final portraitRejection =
        resolution.editConfig.applePortrait &&
            item.admissionIssue != null &&
            item.admissionIssue!.kind != PhotoAdmissionIssueKind.unusableSource
        ? item.admissionIssue!.message
        : null;

    final contentWidth = narrow
        ? screenSize.width
        : (screenSize.width - 48).clamp(520.0, 1080.0);
    final contentHeight = narrow
        ? screenSize.height * _narrowExtent
        : (screenSize.height - 48).clamp(420.0, 820.0);
    final previewWidth = narrow
        ? 0.0
        : (contentWidth * 0.34).clamp(220.0, 340.0);
    final rightPaneWidth = contentWidth - previewWidth - 1;
    final twoColumn =
        !narrow && rightPaneWidth >= 320 && scaler.scale(16) <= 24;

    Widget conversionSection() {
      return PhotoDetailsSection(
        icon: Icons.tune,
        title: t('转换选项', 'Conversion options'),
        children: [
          if (item.hasCustomPhotoSettings)
            Align(
              alignment: Alignment.centerRight,
              child: TextButton.icon(
                onPressed: editingLocked
                    ? null
                    : () => widget.host.resetPhotoSettingsForItem(item.id),
                icon: const Icon(Icons.restart_alt, size: 18),
                label: Text(t('恢复默认', 'Restore defaults')),
              ),
            ),
          if (!showEditor)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 8),
              child: LayoutBuilder(
                builder: (context, noticeConstraints) {
                  final notice = Text(
                    t(
                      '当前照片已完成。展开编辑后，首次实际修改会把它标记为待重做。',
                      'This photo is complete. Expanding the editor marks it for redo only after the first actual change.',
                    ),
                  );
                  final editButton = FilledButton.tonal(
                    onPressed: widget.host.canEditQueue
                        ? () => setState(() => _editingCompleted = true)
                        : null,
                    child: Text(t('重新设置', 'Edit settings')),
                  );
                  if (noticeConstraints.maxWidth < 420 ||
                      scaler.scale(16) > 24) {
                    return Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        notice,
                        const SizedBox(height: 8),
                        Align(
                          alignment: Alignment.centerRight,
                          child: editButton,
                        ),
                      ],
                    );
                  }
                  return Row(
                    children: [
                      Expanded(child: notice),
                      const SizedBox(width: 8),
                      editButton,
                    ],
                  );
                },
              ),
            )
          else ...[
            PhotoConversionOptionsEditor(
              outputTarget: resolution.editConfig.outputTarget,
              jpegQuality: resolution.editConfig.jpegQuality,
              applePhotographicStyles:
                  resolution.editConfig.applePhotographicStyles,
              applePhotographicStyles3:
                  resolution.editConfig.applePhotographicStyles3,
              applePortrait: resolution.editConfig.applePortrait,
              gainMap444: resolution.editConfig.gainMap444,
              enabled: !editingLocked,
              showOutputTarget: !fixedAppleContainer,
              showQuality: showQuality,
              showAppleEditing: showAppleEditing,
              appleEditingEnabled: showAppleEditing,
              showGainMap444:
                  showAppleEditing && HardwareEncodeService.supportsGainMap444,
              sourceHasIsoGainMap: item.hdrKind == 'iso',
              portraitRejection: portraitRejection,
              onOutputTargetChanged: (target) {
                widget.host.updatePhotoOptionsForItem(
                  item.id,
                  (options) => options.copyWith(outputTarget: target),
                );
              },
              onQualityChanged: (quality) {
                widget.host.updatePhotoOptionsForItem(
                  item.id,
                  (options) => options.copyWith(jpegQuality: quality),
                );
              },
              onStyles2Changed: (value) {
                widget.host.updatePhotoOptionsForItem(
                  item.id,
                  (options) => options.copyWith(applePhotographicStyles: value),
                );
              },
              onStyles3Changed: (value) {
                widget.host.updatePhotoOptionsForItem(
                  item.id,
                  (options) =>
                      options.copyWith(applePhotographicStyles3: value),
                );
              },
              onPortraitChanged: (value) {
                widget.host.updatePhotoOptionsForItem(
                  item.id,
                  (options) => options.copyWith(applePortrait: value),
                );
              },
              onGainMap444Changed: (value) {
                widget.host.updatePhotoOptionsForItem(
                  item.id,
                  (options) => options.copyWith(gainMap444: value),
                );
              },
            ),
            const SizedBox(height: 12),
            if (item.hasAppleLivePair) ...[
              PhotoAppleLiveModeField(
                overrideSelection: item.appleLivePhotoModeOverride,
                inheritedSelection:
                    AppleLivePhotoModeSelection.fromDefaultPolicy(
                      plan.editConfig.appleLivePhotoDefaultPolicy,
                    ),
                concreteMode: resolution.appleLivePhotoMode,
                editTarget: resolution.editConfig.outputTarget,
                enabled: !editingLocked,
                onChanged: (selection) {
                  if (selection == null) {
                    widget.host.clearAppleLivePhotoModeOverrideForItem(item.id);
                  } else if (selection ==
                      AppleLivePhotoModeSelection.followOutputTarget) {
                    widget.host.followOutputTargetForAppleLivePhotoItem(
                      item.id,
                    );
                  } else {
                    final mode = _fixedAppleMode(selection);
                    if (mode != null) {
                      widget.host.setAppleLivePhotoModeForItem(item.id, mode);
                    }
                  }
                },
              ),
              const SizedBox(height: 12),
            ],
            if (item.motionPhoto != null) ...[
              PhotoMotionModeField(
                overrideMode: item.motionPhotoModeOverride,
                inheritedMode: plan.editConfig.motionPhotoDefaultMode,
                editMode: resolution.motionPhotoMode,
                effectiveMode: resolution.effectiveMotionPhotoMode,
                jpegOutput:
                    resolution.editConfig.outputTarget == OutputTarget.hdrJpeg,
                enabled: !editingLocked,
                onChanged: (mode) {
                  if (mode == null) {
                    widget.host.clearMotionPhotoModeOverrideForItem(item.id);
                  } else {
                    widget.host.setMotionPhotoModeForItem(item.id, mode);
                  }
                },
              ),
              const SizedBox(height: 12),
            ],
          ],
        ],
      );
    }

    List<Widget> outputRows(PhotoOutputDescription description) {
      String? bundlePath;
      for (final artifactPath in description.artifactPaths) {
        if (artifactPath.toLowerCase().endsWith('.pvt')) {
          bundlePath = artifactPath;
          break;
        }
      }
      return [
        photoDetailRow(
          theme,
          t('文件名', 'File name'),
          description.fileName,
          selectable: true,
        ),
        photoDetailRow(theme, t('形式', 'Packaging'), description.detail),
        photoDetailRow(
          theme,
          t('完整路径', 'Full path'),
          description.fullPath,
          selectable: true,
        ),
        if (bundlePath != null)
          photoDetailRow(
            theme,
            t('实况照片包', 'Live Photo bundle'),
            bundlePath,
            selectable: true,
          ),
        ...[
          for (final artifactPath in description.artifactPaths.where(
            (path) => path != bundlePath,
          ))
            if (description.artifactPaths.length > 1)
              photoDetailRow(
                theme,
                t('组成文件', 'Output file'),
                artifactPath,
                selectable: true,
              ),
        ],
      ];
    }

    Widget resultActions() {
      final canUseResult = canUseOutputResult(item);
      final canSaveResult = canSaveOutputToGallery(item);
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              if (canUseResult)
                FilledButton.tonalIcon(
                  onPressed: () => widget.host.openOutputForItem(item),
                  icon: const Icon(Icons.open_in_new, size: 18),
                  label: Text(t('打开', 'Open')),
                ),
              if (canUseResult && !Platform.isAndroid && !Platform.isIOS)
                OutlinedButton.icon(
                  onPressed: () => widget.host.revealOutputForItem(item),
                  icon: const Icon(Icons.folder_open, size: 18),
                  label: Text(t('定位', 'Reveal')),
                ),
              if (canUseResult && FileActionService.canShareFiles)
                OutlinedButton.icon(
                  onPressed: () => widget.host.shareOutputForItem(item),
                  icon: const Icon(Icons.share, size: 18),
                  label: Text(t('分享', 'Share')),
                ),
              if (canSaveResult && widget.host.showsMobileGallerySave)
                OutlinedButton.icon(
                  onPressed: () => widget.host.saveOutputForItem(item),
                  icon: const Icon(Icons.photo_library_outlined, size: 18),
                  label: Text(t('保存', 'Save')),
                ),
              OutlinedButton.icon(
                onPressed: () => widget.host.showOutputActionsForItem(item),
                icon: const Icon(Icons.more_horiz, size: 18),
                label: Text(t('更多', 'More')),
              ),
            ],
          ),
          if (!canUseResult)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Text(
                t(
                  '无法确认上次成品归属，已隐藏文件操作。',
                  'Cannot confirm ownership of the previous result, so file actions are hidden.',
                ),
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
            ),
        ],
      );
    }

    Widget outputSection() {
      return PhotoDetailsSection(
        icon: Icons.output_outlined,
        title: actualResult
            ? t('实际结果', 'Actual result')
            : item.redoPending
            ? t('新设置输出', 'Output with new settings')
            : t('本次输出', 'This output'),
        children: [
          PhotoOutputSummary(
            description: output,
            showStatusIcon: false,
            semanticsFullPath: false,
          ),
          const SizedBox(height: 6),
          ...outputRows(output),
          if (!actualResult && blockText.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Text(
                blockText,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.error,
                ),
              ),
            ),
        ],
      );
    }

    Widget previousResultSection() {
      final description = previousOutput;
      if (description == null) return const SizedBox.shrink();
      return PhotoDetailsSection(
        icon: Icons.inventory_2_outlined,
        title: t('上次成品', 'Previous result'),
        children: [
          PhotoOutputSummary(
            description: description,
            showStatusIcon: false,
            semanticsFullPath: false,
          ),
          const SizedBox(height: 6),
          ...outputRows(description),
          const SizedBox(height: 10),
          resultActions(),
        ],
      );
    }

    Widget statusSection() {
      if (item.status == QueueItemStatus.running) {
        final single = widget.host.canCancelSingleItemRound(item.id);
        return PhotoDetailsSection(
          icon: Icons.bolt,
          title: t('正在转换', 'Converting'),
          children: [
            Text(
              item.progressLabel.isEmpty
                  ? t('正在准备转换…', 'Preparing conversion…')
                  : item.progressLabel,
            ),
            const SizedBox(height: 8),
            LinearProgressIndicator(
              value: item.progress != null && item.progress!.total > 0
                  ? item.progress!.current / item.progress!.total
                  : null,
            ),
            const SizedBox(height: 8),
            Text(
              single
                  ? t(
                      '这是独立的单张转换。',
                      'This is an independent single-photo conversion.',
                    )
                  : t(
                      '这张照片属于批量轮；请回到队列取消本轮。',
                      'This photo belongs to a batch round; cancel it from the queue.',
                    ),
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ],
        );
      }
      if (item.redoPending) {
        return PhotoDetailsSection(
          icon: Icons.refresh,
          title: t('待重做', 'Redo pending'),
          children: [
            Container(
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: theme.colorScheme.tertiaryContainer,
                borderRadius: BorderRadius.circular(10),
              ),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Icon(
                    Icons.refresh,
                    size: 18,
                    color: theme.colorScheme.onTertiaryContainer,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      t(
                        '新设置尚未转换。上次成品仍保留并可继续使用；这张会参与后续批量转换，也可以点「重新转换」只重做这张。',
                        'The new settings have not been converted yet. The previous result is retained and remains usable; this photo will join the next batch, or use Re-convert to redo only this photo.',
                      ),
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: theme.colorScheme.onTertiaryContainer,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ],
        );
      }
      if (item.status == QueueItemStatus.failed ||
          item.status == QueueItemStatus.cancelled) {
        return PhotoDetailsSection(
          icon: Icons.error_outline,
          title: item.status == QueueItemStatus.failed
              ? t('上次转换失败', 'Last conversion failed')
              : t('转换已取消', 'Conversion cancelled'),
          children: [
            SelectableText(
              item.errorMessage ?? t('未提供错误信息', 'No error message provided'),
              style: theme.textTheme.bodySmall?.copyWith(
                color: item.status == QueueItemStatus.failed
                    ? theme.colorScheme.error
                    : theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ],
        );
      }
      if (isSuccessful) {
        return PhotoDetailsSection(
          icon: Icons.check_circle_outline,
          title: t('成品', 'Result'),
          children: [resultActions()],
        );
      }
      return const SizedBox.shrink();
    }

    final detailSections = <Widget>[
      conversionSection(),
      const SizedBox(height: 12),
      statusSection(),
      if (item.status == QueueItemStatus.running ||
          item.status == QueueItemStatus.failed ||
          item.status == QueueItemStatus.cancelled ||
          item.redoPending ||
          isSuccessful)
        const SizedBox(height: 12),
      if (previousOutput != null) ...[
        previousResultSection(),
        const SizedBox(height: 12),
      ],
      outputSection(),
      const SizedBox(height: 12),
      if (!_metadataReady)
        Padding(
          padding: const EdgeInsets.symmetric(vertical: 12),
          child: Text(
            t('正在读取照片信息…', 'Reading photo details…'),
            key: const Key('photo-details-metadata-pending'),
            style: theme.textTheme.bodySmall?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
        )
      else ...[
        if (_metadataError != null)
          Padding(
            padding: const EdgeInsets.only(bottom: 12),
            child: Text(
              _metadataError!,
              key: const Key('photo-details-metadata-error'),
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.error,
              ),
            ),
          ),
        PhotoDetailsMetadataSections(
          item: item,
          details: _resolvedDetails,
          fileSizeMb: _resolvedFileSize,
          includeFileSummary: false,
        ),
      ],
    ];

    Widget previewPane({required bool scrollable, double? previewHeight}) {
      final hidePreview = widget.flight?.hidePreviewImage == true;
      final thumbnail = QueuePhotoThumbnail(
        inputPath: item.inputPath,
        outputPath: item.outputPath,
        showToggle: false,
        isConverted: false,
      );
      final preview = Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          ClipRRect(
            key: widget.flight?.previewKey ?? photoDetailsPreviewFrameKey,
            borderRadius: BorderRadius.circular(16),
            child: previewHeight == null
                ? AspectRatio(
                    aspectRatio: 1,
                    child: Opacity(
                      opacity: hidePreview ? 0 : 1,
                      child: thumbnail,
                    ),
                  )
                : SizedBox(
                    width: double.infinity,
                    height: previewHeight,
                    child: Opacity(
                      opacity: hidePreview ? 0 : 1,
                      child: thumbnail,
                    ),
                  ),
          ),
          const SizedBox(height: 10),
          QueueSourceLabels(item: item),
          const SizedBox(height: 8),
          Text(
            item.inputPath,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: theme.textTheme.bodySmall?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
        ],
      );
      if (!scrollable) return preview;
      return ListView(padding: const EdgeInsets.all(20), children: [preview]);
    }

    Widget rightPane() {
      return ListView(
        padding: const EdgeInsets.all(20),
        children: detailSections,
      );
    }

    Widget verticalBody() {
      return ListView(
        padding: const EdgeInsets.all(20),
        children: [
          previewPane(scrollable: false, previewHeight: narrow ? 220 : 280),
          const SizedBox(height: 16),
          ...detailSections,
        ],
      );
    }

    Widget primaryAction() {
      if (item.status == QueueItemStatus.running) {
        if (!widget.host.canCancelSingleItemRound(item.id)) {
          return FilledButton.icon(
            onPressed: null,
            icon: const Icon(Icons.sync),
            label: Text(t('批量轮进行中', 'Batch round running')),
          );
        }
        return FilledButton.icon(
          onPressed: () => widget.host.cancelSingleItemRound(item.id),
          icon: const Icon(Icons.stop),
          label: Text(t('取消转换', 'Cancel conversion')),
        );
      }
      if (item.redoPending) {
        return FilledButton.icon(
          onPressed:
              !widget.host.canEditQueue ||
                  _launchingConversion ||
                  item.admissionCheckInProgress ||
                  widget.host.photoPlanRefreshInProgress ||
                  plan.blockers.isNotEmpty
              ? null
              : () => _startConversion(true),
          icon: const Icon(Icons.refresh),
          label: Text(t('重新转换', 'Re-convert')),
        );
      }
      if (isSuccessful) {
        return FilledButton.icon(
          onPressed: !widget.host.canEditQueue || _launchingConversion
              ? null
              : () => _startConversion(true),
          icon: const Icon(Icons.refresh),
          label: Text(t('重新转换', 'Re-convert')),
        );
      }
      if (item.status == QueueItemStatus.failed ||
          item.status == QueueItemStatus.cancelled) {
        return FilledButton.icon(
          onPressed:
              !widget.host.canEditQueue ||
                  _launchingConversion ||
                  item.admissionCheckInProgress ||
                  widget.host.photoPlanRefreshInProgress ||
                  plan.blockers.isNotEmpty
              ? null
              : () => _startConversion(false),
          icon: const Icon(Icons.refresh),
          label: Text(t('重试', 'Retry')),
        );
      }
      return FilledButton.icon(
        onPressed:
            !widget.host.canEditQueue ||
                _launchingConversion ||
                item.status != QueueItemStatus.pending ||
                item.admissionCheckInProgress ||
                widget.host.photoPlanRefreshInProgress ||
                plan.blockers.isNotEmpty
            ? null
            : () => _startConversion(false),
        icon: const Icon(Icons.play_arrow),
        label: Text(t('转换这张', 'Convert this photo')),
      );
    }

    return Focus(
      autofocus: true,
      onKeyEvent: (node, event) {
        if (event is KeyDownEvent &&
            event.logicalKey == LogicalKeyboardKey.escape) {
          if (ModalRoute.of(context)?.isCurrent != true) {
            return KeyEventResult.ignored;
          }
          Navigator.of(context).pop();
          return KeyEventResult.handled;
        }
        return KeyEventResult.ignored;
      },
      child: SafeArea(
        bottom: false,
        child: Align(
          alignment: narrow ? Alignment.bottomCenter : Alignment.center,
          child: Padding(
            padding: narrow ? EdgeInsets.zero : const EdgeInsets.all(24),
            child: KeyedSubtree(
              key: const Key('photo-details-surface'),
              child: Material(
                key: widget.flight?.surfaceKey,
                color: theme.colorScheme.surface,
                elevation: narrow ? 8 : 16,
                shadowColor: Colors.black54,
                borderRadius: narrow
                    ? const BorderRadius.vertical(top: Radius.circular(24))
                    : BorderRadius.circular(24),
                clipBehavior: Clip.antiAlias,
                child: SizedBox(
                  width: narrow ? screenSize.width : contentWidth,
                  height: contentHeight,
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      if (narrow)
                        GestureDetector(
                          key: const Key('photo-details-drag-handle'),
                          behavior: HitTestBehavior.opaque,
                          onVerticalDragUpdate: (details) {
                            setState(() {
                              _narrowExtent =
                                  (_narrowExtent -
                                          details.delta.dy / screenSize.height)
                                      .clamp(0.68, 1.0);
                            });
                          },
                          onDoubleTap: () => setState(
                            () => _narrowExtent = _narrowExtent > 0.96
                                ? 0.92
                                : 1.0,
                          ),
                          child: Center(
                            child: Container(
                              margin: const EdgeInsets.only(top: 8, bottom: 2),
                              width: 72,
                              height: 18,
                              alignment: Alignment.center,
                              child: Container(
                                width: 36,
                                height: 4,
                                decoration: BoxDecoration(
                                  color: theme.colorScheme.onSurfaceVariant
                                      .withAlpha(80),
                                  borderRadius: BorderRadius.circular(2),
                                ),
                              ),
                            ),
                          ),
                        ),
                      Padding(
                        padding: const EdgeInsets.fromLTRB(20, 10, 8, 10),
                        child: LayoutBuilder(
                          builder: (context, headerConstraints) {
                            final compactHeader =
                                narrow ||
                                scaler.scale(16) > 24 ||
                                headerConstraints.maxWidth < 520;
                            final heading = Text(
                              t('照片详情', 'Photo details'),
                              key: _metadataReady
                                  ? null
                                  : const Key('photo-details-metadata-pending'),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              softWrap: false,
                              style: theme.textTheme.titleMedium?.copyWith(
                                fontWeight: FontWeight.bold,
                              ),
                            );
                            final fileName = Text(
                              item.fileName,
                              maxLines: compactHeader ? 1 : 2,
                              overflow: TextOverflow.ellipsis,
                              style: theme.textTheme.bodySmall,
                            );
                            final status = photoDetailChip(
                              theme,
                              item.status.displayName,
                              color: photoStatusColor(item.status),
                            );
                            final menu = PopupMenuButton<String>(
                              tooltip: t('更多', 'More'),
                              icon: const Icon(Icons.more_vert),
                              onSelected: (value) {
                                if (value == 'copy') {
                                  if (!_canCopyDetails) return;
                                  Clipboard.setData(
                                    ClipboardData(
                                      text: photoDetailsClipboardText(
                                        item,
                                        _resolvedDetails,
                                        _resolvedFileSize,
                                      ),
                                    ),
                                  );
                                  ScaffoldMessenger.of(context).showSnackBar(
                                    SnackBar(
                                      content: Text(
                                        t('已复制到剪贴板', 'Copied to clipboard'),
                                      ),
                                    ),
                                  );
                                } else if (value == 'sendOriginal') {
                                  widget.host.sendOriginalForItem(item);
                                } else if (value == 'remove') {
                                  widget.host.removeQueueItem(item.id);
                                }
                              },
                              itemBuilder: (context) => [
                                PopupMenuItem(
                                  value: 'copy',
                                  enabled: _canCopyDetails,
                                  child: ListTile(
                                    leading: const Icon(Icons.copy),
                                    title: Text(t('复制全部信息', 'Copy details')),
                                    contentPadding: EdgeInsets.zero,
                                  ),
                                ),
                                if (widget.host.canSendOriginal)
                                  PopupMenuItem(
                                    value: 'sendOriginal',
                                    child: ListTile(
                                      leading: const Icon(Icons.send),
                                      title: Text(
                                        t('局域网发送原文件', 'Send original over LAN'),
                                      ),
                                      contentPadding: EdgeInsets.zero,
                                    ),
                                  ),
                                if (widget.host.canEditQueue)
                                  PopupMenuItem(
                                    value: 'remove',
                                    child: ListTile(
                                      leading: const Icon(Icons.delete_outline),
                                      title: Text(
                                        t('移出队列', 'Remove from queue'),
                                      ),
                                      contentPadding: EdgeInsets.zero,
                                    ),
                                  ),
                              ],
                            );
                            final close = IconButton(
                              tooltip: t('关闭', 'Close'),
                              onPressed: () => Navigator.of(context).pop(),
                              icon: const Icon(Icons.close),
                            );
                            if (compactHeader) {
                              return Column(
                                crossAxisAlignment: CrossAxisAlignment.stretch,
                                children: [
                                  Row(
                                    children: [
                                      Expanded(child: heading),
                                      const SizedBox(width: 8),
                                      Flexible(
                                        fit: FlexFit.loose,
                                        child: status,
                                      ),
                                    ],
                                  ),
                                  const SizedBox(height: 2),
                                  fileName,
                                  const SizedBox(height: 4),
                                  Align(
                                    alignment: Alignment.centerRight,
                                    child: Row(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [menu, close],
                                    ),
                                  ),
                                ],
                              );
                            }
                            return Row(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      heading,
                                      const SizedBox(height: 2),
                                      fileName,
                                    ],
                                  ),
                                ),
                                const SizedBox(width: 8),
                                status,
                                menu,
                                close,
                              ],
                            );
                          },
                        ),
                      ),
                      const Divider(height: 1),
                      Expanded(
                        child: twoColumn
                            ? Row(
                                crossAxisAlignment: CrossAxisAlignment.stretch,
                                children: [
                                  SizedBox(
                                    width: previewWidth,
                                    child: previewPane(scrollable: true),
                                  ),
                                  const VerticalDivider(width: 1),
                                  Expanded(child: rightPane()),
                                ],
                              )
                            : verticalBody(),
                      ),
                      const Divider(height: 1),
                      SafeArea(
                        top: false,
                        left: false,
                        right: false,
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 16,
                            vertical: 10,
                          ),
                          child: narrow
                              ? Column(
                                  mainAxisSize: MainAxisSize.min,
                                  crossAxisAlignment:
                                      CrossAxisAlignment.stretch,
                                  children: [
                                    if (item.hasCustomPhotoSettings)
                                      Align(
                                        alignment: Alignment.centerLeft,
                                        child: Padding(
                                          padding: const EdgeInsets.only(
                                            bottom: 6,
                                          ),
                                          child: photoDetailChip(
                                            theme,
                                            t('自定义', 'Custom'),
                                            color: theme.colorScheme.primary,
                                          ),
                                        ),
                                      ),
                                    primaryAction(),
                                  ],
                                )
                              : Row(
                                  children: [
                                    if (item.hasCustomPhotoSettings)
                                      Padding(
                                        padding: const EdgeInsets.only(
                                          right: 8,
                                        ),
                                        child: photoDetailChip(
                                          theme,
                                          t('自定义', 'Custom'),
                                          color: theme.colorScheme.primary,
                                        ),
                                      ),
                                    const Spacer(),
                                    SizedBox(
                                      width: 220,
                                      child: primaryAction(),
                                    ),
                                  ],
                                ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
