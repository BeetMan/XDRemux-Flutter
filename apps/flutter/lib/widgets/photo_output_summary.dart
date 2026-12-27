import 'dart:io';

import 'package:flutter/material.dart';

import '../l10n/l10n.dart';
import '../models/app_models.dart';
import '../services/output_export_service.dart';
import '../services/photo_execution.dart';
import 'photo_settings_motion.dart';

String photoOutputFileName(String path) {
  final parts = path.split(RegExp(r'[/\\]')).where((part) => part.isNotEmpty);
  return parts.isEmpty ? path : parts.last;
}

String photoOutputSummaryText(
  QueueItem item,
  PhotoSettingsResolution resolution, {
  bool actualResult = false,
  bool? actualUsesInput,
}) {
  if (actualResult && (actualUsesInput ?? item.actionUsesInput)) {
    return t('使用原图', 'Use original');
  }

  OutputTarget target = resolution.effectiveConfig.outputTarget;
  AppleLivePhotoMode? appleMode = resolution.appleLivePhotoMode;
  MotionPhotoMode? motionMode = resolution.effectiveMotionPhotoMode;
  PhotoOptions? completedOptions;
  if (actualResult) {
    completedOptions = item.completedPhotoOptions;
    target = item.completedTarget ?? completedOptions?.outputTarget ?? target;
    appleMode = item.completedAppleLivePhotoMode ?? appleMode;
    motionMode = item.completedMotionPhotoMode ?? motionMode;
  }
  final outputContainer = actualResult
      ? target == OutputTarget.hdrJpeg
            ? OutputContainer.jpeg
            : OutputContainer.heic
      : resolution.effectiveConfig.outputContainer;

  String base;
  var singleGoogleFile = false;
  if (item.hasAppleLivePair) {
    base = switch (appleMode) {
      AppleLivePhotoMode.googleHeic => t(
        'Google 动态照片 HEIC',
        'Google Motion Photo HEIC',
      ),
      AppleLivePhotoMode.googleJpeg => t(
        'Google 动态照片 JPEG',
        'Google Motion Photo JPEG',
      ),
      AppleLivePhotoMode.appleLivePhoto => t(
        'Apple 实况（HEIC + MOV）',
        'Apple Live Photo (HEIC + MOV)',
      ),
      AppleLivePhotoMode.stillOnly => target.appTitle,
    };
    singleGoogleFile =
        appleMode == AppleLivePhotoMode.googleHeic ||
        appleMode == AppleLivePhotoMode.googleJpeg;
  } else if (item.motionPhoto != null) {
    base = switch (motionMode) {
      MotionPhotoMode.livePhotoPair =>
        outputContainer == OutputContainer.jpeg
            ? target.appTitle
            : t('Apple 实况（HEIC + MOV）', 'Apple Live Photo (HEIC + MOV)'),
      MotionPhotoMode.stillAndVideo =>
        '${outputContainer == OutputContainer.jpeg ? 'JPEG' : 'HEIC'} + ${t('视频（MP4）', 'Video (MP4)')}',
      MotionPhotoMode.android => motionMode.displayName,
      MotionPhotoMode.still => target.appTitle,
    };
  } else {
    base = target.appTitle;
  }

  if (!item.hasAppleLivePair &&
      item.motionPhoto != null &&
      motionMode == MotionPhotoMode.android) {
    final receipt = actualResult
        ? item.completedAndroidMotion
        : resolution.androidMotionPlan;
    return receipt?.summary(
          plannedQuality: actualResult
              ? null
              : resolution.editConfig.jpegQuality,
        ) ??
        base;
  }

  final allowsAppleEditing = actualResult
      ? target == OutputTarget.appleHeic &&
            !(item.hasAppleLivePair &&
                (appleMode == AppleLivePhotoMode.googleHeic ||
                    appleMode == AppleLivePhotoMode.googleJpeg))
      : resolution.allowsAppleEditing;
  final styles2 =
      completedOptions?.applePhotographicStyles ??
      resolution.editConfig.applePhotographicStyles;
  final styles3 =
      completedOptions?.applePhotographicStyles3 ??
      resolution.editConfig.applePhotographicStyles3;
  final portrait =
      completedOptions?.applePortrait ?? resolution.editConfig.applePortrait;
  final gainMap444 =
      completedOptions?.gainMap444 ?? resolution.editConfig.gainMap444;
  final jpegQuality =
      completedOptions?.jpegQuality ?? resolution.editConfig.jpegQuality;

  final parts = <String>[base];
  if (!singleGoogleFile && allowsAppleEditing) {
    if (styles3) {
      parts.add(t('摄影风格 3', 'Photographic Styles 3'));
      if (!actualResult && resolution.editConfig.styles3Options.portable) {
        parts.add('Portable');
      }
    } else if (styles2) {
      parts.add(t('摄影风格 2', 'Photographic Styles 2'));
    }
    if (portrait) {
      parts.add(t('人像', 'Portrait'));
    }
    if (gainMap444 && !actualResult && item.hdrKind != 'iso') {
      parts.add(t('增益图 4:4:4', 'Gain map 4:4:4'));
    }
  }
  if (outputContainer == OutputContainer.jpeg) {
    parts.add(t('质量 $jpegQuality', 'Quality $jpegQuality'));
  }
  return parts.join(' · ');
}

class PhotoOutputDescription {
  final String summary;
  final String fileName;
  final String detail;
  final String fullPath;
  final List<String> artifactPaths;
  final String? editOverride;

  const PhotoOutputDescription({
    required this.summary,
    required this.fileName,
    required this.detail,
    required this.fullPath,
    required this.artifactPaths,
    this.editOverride,
  });
}

PhotoOutputDescription describePhotoOutput(
  QueueItem item,
  PhotoItemPlan plan, {
  bool actualResult = false,
  String? actualOutputPath,
  bool? actualUsesInput,
  List<String>? actualArtifactPaths,
}) {
  final usesInput =
      actualResult && (actualUsesInput ?? resultUsesInputFor(item));
  String? plannedStillPath;
  for (final artifact in plan.artifacts) {
    if (artifact.role == PhotoOutputArtifactRole.still ||
        artifact.role == PhotoOutputArtifactRole.liveBundleStill) {
      plannedStillPath = artifact.path;
      break;
    }
  }
  final fullPath = usesInput
      ? item.inputPath
      : (actualOutputPath ??
            (actualResult
                ? resultOutputPathFor(item)
                : plannedStillPath ?? plan.publishedOutputPath));
  final summary = photoOutputSummaryText(
    item,
    plan.resolution,
    actualResult: actualResult,
    actualUsesInput: usesInput,
  );
  final describedContainer = actualResult
      ? (item.completedTarget ??
                    item.completedPhotoOptions?.outputTarget ??
                    plan.effectiveConfig.outputTarget) ==
                OutputTarget.hdrJpeg
            ? OutputContainer.jpeg
            : OutputContainer.heic
      : plan.effectiveConfig.outputContainer;

  var artifactPaths = actualArtifactPaths != null
      ? List<String>.of(actualArtifactPaths)
      : usesInput
      ? <String>[item.inputPath]
      : actualResult
      ? currentOutputFilePaths(item)
      : [for (final artifact in plan.artifacts) artifact.path];
  if (!usesInput && artifactPaths.isEmpty && item.outputPath.isNotEmpty) {
    artifactPaths = [item.outputPath];
  }
  final describedAppleLiveMode = actualResult
      ? item.completedAppleLivePhotoMode ?? item.appleLivePhotoMode
      : plan.appleLivePhotoMode;
  final describedMotionMode = actualResult
      ? item.completedMotionPhotoMode ?? item.motionPhotoMode
      : plan.motionPhotoMode;
  final isLivePhotoOutput =
      (item.hasAppleLivePair &&
          describedAppleLiveMode == AppleLivePhotoMode.appleLivePhoto) ||
      (item.motionPhoto != null &&
          describedMotionMode == MotionPhotoMode.livePhotoPair);
  final liveBundle = !usesInput && isLivePhotoOutput
      ? livePhotoBundleDir(fullPath)
      : null;
  if (liveBundle != null) {
    artifactPaths = [
      liveBundle,
      ...artifactPaths,
      '$liveBundle${Platform.pathSeparator}metadata.plist',
    ];
    final seen = <String>{};
    artifactPaths = [
      for (final path in artifactPaths)
        if (seen.add(path)) path,
    ];
  }

  String detail;
  if (usesInput) {
    detail = item.status == QueueItemStatus.skippedExisting
        ? t(
            '已有输出符合当前设置，直接沿用原文件。',
            'The existing output already matches the current settings, so the original file is used.',
          )
        : t(
            '按策略不转换，文件操作使用原始照片。',
            'Skipped by policy; file actions use the original photo.',
          );
  } else if (!item.hasAppleLivePair &&
      item.motionPhoto != null &&
      describedMotionMode == MotionPhotoMode.android) {
    detail =
        (actualResult
                ? item.completedAndroidMotion
                : plan.resolution.androidMotionPlan)
            ?.detail ??
        t('需通过动态照片检查。', 'Motion Photo inspection required.');
  } else if (item.hasAppleLivePair &&
      describedAppleLiveMode == AppleLivePhotoMode.googleJpeg) {
    detail = t('单文件，内含动态视频。', 'Single file with the motion video embedded.');
  } else if (item.hasAppleLivePair &&
      describedAppleLiveMode == AppleLivePhotoMode.googleHeic) {
    detail = t(
      '单文件，内含无损静帧和动态视频。',
      'Single file with a lossless still and the motion video embedded.',
    );
  } else if ((item.hasAppleLivePair &&
          describedAppleLiveMode == AppleLivePhotoMode.appleLivePhoto) ||
      (item.motionPhoto != null &&
          describedMotionMode == MotionPhotoMode.livePhotoPair)) {
    final bundled = actualResult
        ? livePhotoBundleDir(fullPath) != null
        : plan.effectiveConfig.livePhotoBundle;
    detail = bundled
        ? t(
            '.pvt 实况照片包，含 HEIC、MOV 和配对元数据。',
            '.pvt Live Photo bundle with HEIC, MOV and pairing metadata.',
          )
        : t(
            'HEIC + MOV 配对文件，导入时保持两个文件在一起。',
            'Paired HEIC + MOV files; keep both files together when importing.',
          );
  } else if (item.motionPhoto != null &&
      describedMotionMode == MotionPhotoMode.stillAndVideo) {
    final videos = artifactPaths
        .where(
          (path) =>
              path.toLowerCase().endsWith('.mp4') ||
              path.toLowerCase().endsWith('.mov'),
        )
        .length;
    detail = videos <= 1
        ? t('静帧和 1 个拆分视频。', 'Still image and 1 split video.')
        : t('静帧和 $videos 个拆分视频。', 'Still image and $videos split videos.');
  } else if (describedContainer == OutputContainer.jpeg) {
    detail = t('单个 ISO HDR JPEG 文件。', 'Single ISO HDR JPEG file.');
  } else {
    detail = t('单个 HEIC 文件。', 'Single HEIC file.');
  }

  String? editOverride;
  if (!actualResult && item.motionPhoto != null) {
    final editMode = plan.resolution.motionPhotoMode;
    final effectiveMode = plan.resolution.effectiveMotionPhotoMode;
    if (editMode != effectiveMode) {
      final editLabel = switch (editMode) {
        MotionPhotoMode.livePhotoPair => t(
          '合成 Apple 实况',
          'Compose Apple Live Photo',
        ),
        MotionPhotoMode.android => MotionPhotoMode.android.displayName,
        MotionPhotoMode.still => t('仅静帧', 'Still only'),
        MotionPhotoMode.stillAndVideo => t('拆分静帧和视频', 'Split still and video'),
      };
      final effectiveLabel = switch (effectiveMode) {
        MotionPhotoMode.livePhotoPair => t(
          '合成 Apple 实况',
          'Compose Apple Live Photo',
        ),
        MotionPhotoMode.android => MotionPhotoMode.android.displayName,
        MotionPhotoMode.still => t('仅静帧', 'Still only'),
        MotionPhotoMode.stillAndVideo => t('拆分静帧和视频', 'Split still and video'),
      };
      editOverride = t(
        '编辑选择：$editLabel；当前 JPEG 输出按$effectiveLabel执行',
        'Edit choice: $editLabel; the current JPEG output executes as $effectiveLabel',
      );
    }
  }

  return PhotoOutputDescription(
    summary: summary,
    fileName: photoOutputFileName(fullPath),
    detail: detail,
    fullPath: fullPath,
    artifactPaths: List.unmodifiable(artifactPaths),
    editOverride: editOverride,
  );
}

class PhotoOutputSummary extends StatelessWidget {
  final PhotoOutputDescription description;
  final bool compact;
  final bool showStatusIcon;
  final bool semanticsFullPath;

  const PhotoOutputSummary({
    super.key,
    required this.description,
    this.compact = false,
    this.showStatusIcon = true,
    this.semanticsFullPath = true,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final style = compact
        ? theme.textTheme.labelSmall
        : theme.textTheme.bodySmall;
    final row = Row(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (showStatusIcon) ...[
          Padding(
            padding: const EdgeInsets.only(top: 1),
            child: Icon(
              Icons.output_outlined,
              size: compact ? 13 : 15,
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
          const SizedBox(width: 4),
        ],
        Flexible(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                description.summary,
                maxLines: compact ? 1 : 3,
                overflow: TextOverflow.ellipsis,
                style: style?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                  fontWeight: FontWeight.w600,
                ),
              ),
              if (description.editOverride != null)
                Text(
                  description.editOverride!,
                  maxLines: compact ? 1 : 3,
                  overflow: TextOverflow.ellipsis,
                  style: style?.copyWith(
                    color: theme.colorScheme.tertiary,
                    fontSize: compact ? 10 : null,
                  ),
                ),
            ],
          ),
        ),
      ],
    );
    final child = PhotoSettingsFade(
      value: (description.summary, description.editOverride),
      child: row,
    );
    if (!semanticsFullPath) return child;
    return Semantics(
      label:
          '${description.summary}. ${description.editOverride ?? ''}. ${description.fileName}. ${description.fullPath}',
      child: child,
    );
  }
}
