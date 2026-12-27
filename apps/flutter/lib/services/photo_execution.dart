import 'dart:convert';
import 'dart:io';

import '../l10n/l10n.dart';
import '../models/app_models.dart';
import 'import_probe.dart';
import 'output_export_service.dart';
import 'output_overlap.dart';

/// A structural reason one concrete per-photo execution plan cannot run.
enum PhotoPlanBlockKind {
  inputMissing,
  unsupportedInput,
  admissionChecking,
  admissionBlocked,
  outputIsInput,
  outputParentIsFile,
  duplicateOutput,
  protectedInput,
  protectedOutput,
}

class PhotoPlanBlock {
  final PhotoPlanBlockKind kind;
  final String message;
  final String? path;
  final String? otherItemId;

  const PhotoPlanBlock(this.kind, this.message, {this.path, this.otherItemId});

  String get fingerprint =>
      '${kind.name}|$message|${path ?? ''}|${otherItemId ?? ''}';
}

enum PhotoOutputArtifactRole {
  still,
  liveMovie,
  liveBundle,
  liveBundleStill,
  liveBundleMovie,
  liveBundleMetadata,
  motionVideo,
  primaryVideo,
}

/// One path occupied by the output a plan will publish. Bundle directories are
/// represented both as a whole package and as their important members so loose
/// outputs cannot collide with either representation.
class PhotoOutputArtifact {
  final String path;
  final PhotoOutputArtifactRole role;
  final bool isDirectory;

  const PhotoOutputArtifact(this.path, this.role, {this.isDirectory = false});
}

/// Immutable execution choices resolved from one queue item at confirmation
/// time. The mutable queue item can continue to follow later global edits;
/// this plan is what the current round is allowed to consume.
class PhotoItemPlan {
  final String itemId;
  final String inputPath;
  final String? appleLiveMoviePath;
  final PhotoSettingsResolution resolution;
  final ConversionConfig editConfig;
  final ConversionConfig effectiveConfig;
  final RequestedLayers requestedLayers;
  final String requestedLayersFingerprint;
  final String outputPath;
  final String publishedOutputPath;
  final List<PhotoOutputArtifact> artifacts;
  final List<PhotoPlanBlock> blockers;
  final bool forceRerun;
  final bool outputExists;
  final bool anyArtifactExists;
  final bool allArtifactsExist;
  final bool skipsExisting;
  final bool willOverwriteExisting;

  /// Execution facts for a completed item. They are deliberately separate
  /// from [resolution], which describes what the next run would do.
  final OutputTarget? completedTarget;
  final AppleLivePhotoMode? completedAppleLivePhotoMode;
  final MotionPhotoMode? completedMotionPhotoMode;
  final List<String> publishedOutputPaths;

  PhotoItemPlan({
    required this.itemId,
    required this.inputPath,
    required this.appleLiveMoviePath,
    required this.resolution,
    required this.outputPath,
    required this.publishedOutputPath,
    required this.artifacts,
    required this.blockers,
    required this.forceRerun,
    required this.outputExists,
    required this.anyArtifactExists,
    required this.allArtifactsExist,
    this.completedTarget,
    this.completedAppleLivePhotoMode,
    this.completedMotionPhotoMode,
    List<String> publishedOutputPaths = const <String>[],
  }) : publishedOutputPaths = List.unmodifiable(publishedOutputPaths),
       editConfig = resolution.editConfig,
       effectiveConfig = resolution.effectiveConfig,
       requestedLayers = RequestedLayers.of(resolution.effectiveConfig),
       requestedLayersFingerprint = requestedLayersFingerprintOf(
         resolution.effectiveConfig,
       ),
       skipsExisting =
           allArtifactsExist &&
           resolution.effectiveConfig.skipExisting &&
           !forceRerun,
       willOverwriteExisting =
           anyArtifactExists &&
           (!resolution.effectiveConfig.skipExisting ||
               forceRerun ||
               !allArtifactsExist);

  bool get executable => blockers.isEmpty;

  List<String> get existingArtifactPaths => [
    for (final artifact in artifacts)
      if (FileSystemEntity.typeSync(artifact.path, followLinks: false) !=
          FileSystemEntityType.notFound)
        artifact.path,
  ];

  AppleLivePhotoMode get appleLivePhotoMode => resolution.appleLivePhotoMode;
  MotionPhotoMode get motionPhotoMode => resolution.effectiveMotionPhotoMode;

  String get configFingerprint => jsonEncode(effectiveConfig.toJson());

  String executionFingerprint() => [
    itemId,
    inputPath,
    appleLiveMoviePath ?? '',
    configFingerprint,
    appleLivePhotoMode.name,
    resolution.motionPhotoMode.name,
    motionPhotoMode.name,
    if (resolution.androidMotionPlan case final receipt?)
      jsonEncode(receipt.toJson()),
    outputPath,
    forceRerun,
    outputExists,
    allArtifactsExist,
    skipsExisting,
    willOverwriteExisting,
    artifacts
        .map(
          (artifact) => '${artifact.isDirectory ? 'd' : 'f'}:${artifact.path}',
        )
        .join(';'),
    blockers.map((block) => block.fingerprint).join(';'),
  ].join('|');
}

/// Compatibility wrapper named after the model object rather than the request
/// value. Keeping this small helper here makes accidental quality-only
/// invalidation easy to audit.
String requestedLayersFingerprintOf(ConversionConfig config) =>
    requestedLayersFingerprint(RequestedLayers.of(config));

bool isSupportedPhotoInputPath(String path) {
  final lower = path.toLowerCase();
  return lower.endsWith('.heic') ||
      lower.endsWith('.heif') ||
      lower.endsWith('.jpg') ||
      lower.endsWith('.jpeg');
}

String _normalizedPath(String path) {
  var normalized = File(path).absolute.path.replaceAll('\\', '/');
  // A saved directory may already end with a separator. Keep the leading
  // double slash of a Windows network path when folding repeated separators.
  if (normalized.contains('//')) {
    normalized = normalized.replaceAll(RegExp(r'(?<=.)/{2,}'), '/');
  }
  while (normalized.length > 1 && normalized.endsWith('/')) {
    normalized = normalized.substring(0, normalized.length - 1);
  }
  return normalized;
}

String _pathForCompare(String path) {
  final normalized = _normalizedPath(path);
  return Platform.isMacOS || Platform.isWindows || Platform.isIOS
      ? normalized.toLowerCase()
      : normalized;
}

bool _samePath(String a, String b) => _pathForCompare(a) == _pathForCompare(b);

bool _pathWithin(String child, String directory) {
  final parent = _pathForCompare(directory);
  final leaf = _pathForCompare(child);
  return leaf.startsWith('$parent/');
}

bool artifactPathsOverlap(PhotoOutputArtifact a, PhotoOutputArtifact b) {
  final aPath = _pathForCompare(a.path);
  final bPath = _pathForCompare(b.path);
  if (aPath == bPath) return true;
  if (a.isDirectory && _pathWithin(bPath, aPath)) return true;
  if (b.isDirectory && _pathWithin(aPath, bPath)) return true;
  return false;
}

bool _artifactOverlapsPath(
  PhotoOutputArtifact artifact,
  String path, {
  bool pathIsDirectory = false,
}) {
  return artifactPathsOverlap(
    artifact,
    PhotoOutputArtifact(
      path,
      PhotoOutputArtifactRole.still,
      isDirectory: pathIsDirectory,
    ),
  );
}

/// Inventory the paths one plan may publish. The still path follows
/// [ConversionConfig.outputPathFor]; companion paths follow the same export
/// implementations used at runtime.
List<PhotoOutputArtifact> photoOutputArtifactsFor(
  QueueItem item,
  PhotoSettingsResolution resolution,
  String outputPath,
) {
  final artifacts = <PhotoOutputArtifact>[];
  final livePair =
      resolution.preservesAppleLivePhoto ||
      (item.motionPhoto != null &&
          resolution.effectiveMotionPhotoMode ==
              MotionPhotoMode.livePhotoPair &&
          resolution.effectiveConfig.outputContainer == OutputContainer.heic);

  if (livePair) {
    if (resolution.effectiveConfig.livePhotoBundle) {
      final bundledStill = livePhotoBundledPath(outputPath);
      final bundle = livePhotoBundleDir(bundledStill)!;
      artifacts.addAll([
        PhotoOutputArtifact(
          bundle,
          PhotoOutputArtifactRole.liveBundle,
          isDirectory: true,
        ),
        PhotoOutputArtifact(
          bundledStill,
          PhotoOutputArtifactRole.liveBundleStill,
        ),
        PhotoOutputArtifact(
          livePhotoMoviePath(bundledStill),
          PhotoOutputArtifactRole.liveBundleMovie,
        ),
        PhotoOutputArtifact(
          '$bundle${Platform.pathSeparator}metadata.plist',
          PhotoOutputArtifactRole.liveBundleMetadata,
        ),
      ]);
    } else {
      artifacts.addAll([
        PhotoOutputArtifact(outputPath, PhotoOutputArtifactRole.still),
        PhotoOutputArtifact(
          livePhotoMoviePath(outputPath),
          PhotoOutputArtifactRole.liveMovie,
        ),
      ]);
    }
    return artifacts;
  }

  artifacts.add(PhotoOutputArtifact(outputPath, PhotoOutputArtifactRole.still));
  if (item.motionPhoto != null &&
      resolution.effectiveMotionPhotoMode == MotionPhotoMode.stillAndVideo) {
    final outFile = File(outputPath);
    final directory = outFile.parent.path;
    final stem = outFile.uri.pathSegments.last.replaceFirst(
      RegExp(r'\.[^.]+$'),
      '',
    );
    String child(String fileName) =>
        '$directory${Platform.pathSeparator}$fileName';
    artifacts.add(
      PhotoOutputArtifact(
        child('$stem.motion.mp4'),
        PhotoOutputArtifactRole.motionVideo,
      ),
    );
    if (item.motionPhoto!.hasSeparatePrimaryVideo) {
      artifacts.add(
        PhotoOutputArtifact(
          child('$stem.primary.mp4'),
          PhotoOutputArtifactRole.primaryVideo,
        ),
      );
    }
  }
  return artifacts;
}

String? _firstExistingParentFile(String path) {
  var parent = File(path).parent;
  while (true) {
    try {
      final type = FileSystemEntity.typeSync(parent.path, followLinks: false);
      if (type == FileSystemEntityType.directory) return null;
      if (type != FileSystemEntityType.notFound) return parent.path;
    } catch (_) {
      return null;
    }
    final next = parent.parent;
    if (next.path == parent.path) return null;
    parent = next;
  }
}

/// Inventory a successful item's actual output when no explicit publication
/// history exists (legacy checkpoints). Completion modes are execution facts;
/// the current inherited resolution must not make a completed Google Motion
/// Photo look like an Apple pair that requires a MOV.
List<PhotoOutputArtifact> publishedPhotoOutputArtifactsFor(QueueItem item) {
  final outputPath = resultOutputPathFor(item);
  if (outputPath.isEmpty || resultUsesInputFor(item)) return const [];

  List<PhotoOutputArtifact> livePair(String still) {
    final bundle = livePhotoBundleDir(still);
    if (bundle != null) {
      return [
        PhotoOutputArtifact(
          bundle,
          PhotoOutputArtifactRole.liveBundle,
          isDirectory: true,
        ),
        PhotoOutputArtifact(still, PhotoOutputArtifactRole.liveBundleStill),
        PhotoOutputArtifact(
          livePhotoMoviePath(still),
          PhotoOutputArtifactRole.liveBundleMovie,
        ),
        PhotoOutputArtifact(
          '$bundle${Platform.pathSeparator}metadata.plist',
          PhotoOutputArtifactRole.liveBundleMetadata,
        ),
      ];
    }
    return [
      PhotoOutputArtifact(still, PhotoOutputArtifactRole.still),
      PhotoOutputArtifact(
        livePhotoMoviePath(still),
        PhotoOutputArtifactRole.liveMovie,
      ),
    ];
  }

  final single = [
    PhotoOutputArtifact(outputPath, PhotoOutputArtifactRole.still),
  ];
  if (item.hasAppleLivePair) {
    final mode = item.completedAppleLivePhotoMode ?? item.appleLivePhotoMode;
    return mode == AppleLivePhotoMode.appleLivePhoto
        ? livePair(outputPath)
        : single;
  }
  if (item.motionPhoto != null) {
    final mode = item.completedMotionPhotoMode ?? item.motionPhotoMode;
    final jpeg = RegExp(r'\.jpe?g$', caseSensitive: false).hasMatch(outputPath);
    if (mode == MotionPhotoMode.livePhotoPair && !jpeg) {
      return livePair(outputPath);
    }
    if (mode == MotionPhotoMode.stillAndVideo) {
      final outFile = File(outputPath);
      final directory = outFile.parent.path;
      final stem = outFile.uri.pathSegments.last.replaceFirst(
        RegExp(r'\.[^.]+$'),
        '',
      );
      String child(String fileName) =>
          '$directory${Platform.pathSeparator}$fileName';
      return [
        ...single,
        PhotoOutputArtifact(
          child('$stem.motion.mp4'),
          PhotoOutputArtifactRole.motionVideo,
        ),
        if (item.motionPhoto!.hasSeparatePrimaryVideo)
          PhotoOutputArtifact(
            child('$stem.primary.mp4'),
            PhotoOutputArtifactRole.primaryVideo,
          ),
      ];
    }
  }
  return single;
}

/// Resolve one item and compute its output inventory without comparing it to
/// the rest of the queue. [forceRerun] is part of the resulting fingerprint:
/// it deliberately turns skip-existing into an overwrite request.
PhotoItemPlan buildPhotoItemPlan(
  QueueItem item,
  ConversionConfig globalConfig, {
  String? fallbackDir,
  bool forceRerun = false,
  bool preserveTerminalOutput = true,
}) {
  final resolution = PhotoSettingsResolver.resolveForItem(globalConfig, item);
  final terminalOutput =
      preserveTerminalOutput &&
      (item.status == QueueItemStatus.converted ||
          item.status == QueueItemStatus.skippedExisting ||
          item.status == QueueItemStatus.skippedPolicy) &&
      !forceRerun &&
      !item.redoPending;
  final outputPath = terminalOutput
      ? item.outputPath
      : resolution.effectiveConfig.outputPathFor(
          item.inputPath,
          fallbackDir: fallbackDir,
          captureModeFolderName: item.captureModeFolderName,
          appleLivePhotoMode: resolution.appleLivePhotoMode,
          androidMotionFormat: resolution.androidMotionFormat,
          hasAppleLiveMovie: item.hasAppleLivePair,
          managedTransferLivePhoto: isTransferLivePhotoInput(
            item.inputPath,
            item.appleLiveMoviePath,
          ),
        );

  final effectiveItem = item;
  final artifacts = terminalOutput
      ? publishedPhotoOutputArtifactsFor(item)
      : photoOutputArtifactsFor(effectiveItem, resolution, outputPath);

  final blockers = <PhotoPlanBlock>[];
  if (!File(item.inputPath).existsSync()) {
    blockers.add(
      PhotoPlanBlock(
        PhotoPlanBlockKind.inputMissing,
        '输入文件不可用',
        path: item.inputPath,
      ),
    );
  } else if (!isSupportedPhotoInputPath(item.inputPath)) {
    blockers.add(
      PhotoPlanBlock(
        PhotoPlanBlockKind.unsupportedInput,
        '输入格式不支持',
        path: item.inputPath,
      ),
    );
  }
  if (item.admissionCheckInProgress) {
    blockers.add(
      const PhotoPlanBlock(
        PhotoPlanBlockKind.admissionChecking,
        '正在重新检查这张照片的设置',
      ),
    );
  } else if (item.admissionIssue != null) {
    blockers.add(
      PhotoPlanBlock(
        PhotoPlanBlockKind.admissionBlocked,
        item.admissionIssue!.message,
      ),
    );
  }

  if (!terminalOutput && resolution.exportsAndroidMotionPhoto) {
    if (resolution.androidMotionPlan == null &&
        !item.admissionCheckInProgress &&
        item.admissionIssue == null) {
      blockers.add(
        PhotoPlanBlock(
          PhotoPlanBlockKind.admissionChecking,
          t('正在检查动态照片', 'Checking Motion Photo'),
        ),
      );
    }
    if (File(outputPath).parent.uri.pathSegments.any(
      (part) => part.toLowerCase().endsWith('.pvt'),
    )) {
      blockers.add(
        PhotoPlanBlock(
          PhotoPlanBlockKind.admissionBlocked,
          t(
            '请选择 .pvt 实况照片包之外的输出目录。',
            'Choose a folder outside the .pvt Live Photo package.',
          ),
          path: outputPath,
        ),
      );
    }
  }

  final inputs = <String>[
    item.inputPath,
    if (item.appleLiveMoviePath != null) item.appleLiveMoviePath!,
  ];
  for (final artifact in artifacts) {
    if (artifact.isDirectory) continue;
    for (final input in inputs) {
      if (_samePath(artifact.path, input) ||
          outputWouldOverwriteInput(input, artifact.path)) {
        blockers.add(
          PhotoPlanBlock(
            PhotoPlanBlockKind.outputIsInput,
            '输出会覆盖原始照片或实况视频',
            path: artifact.path,
          ),
        );
      }
    }
  }

  final publishRoots = artifacts.where(
    (artifact) =>
        artifact.role == PhotoOutputArtifactRole.still ||
        artifact.role == PhotoOutputArtifactRole.liveBundle,
  );
  for (final root in publishRoots) {
    final parentFile = _firstExistingParentFile(root.path);
    if (parentFile != null) {
      blockers.add(
        PhotoPlanBlock(
          PhotoPlanBlockKind.outputParentIsFile,
          '输出路径的上一级不是文件夹',
          path: parentFile,
        ),
      );
    }
  }

  final plannedPublishedPath =
      resolution.preservesAppleLivePhoto &&
          resolution.effectiveConfig.livePhotoBundle
      ? livePhotoBundledPath(outputPath)
      : outputPath;
  final publishedOutputPath = terminalOutput
      ? item.outputPath
      : plannedPublishedPath;
  final outputExists =
      FileSystemEntity.typeSync(publishedOutputPath, followLinks: false) !=
      FileSystemEntityType.notFound;
  final artifactExistence = [
    for (final artifact in artifacts)
      FileSystemEntity.typeSync(artifact.path, followLinks: false) !=
          FileSystemEntityType.notFound,
  ];
  final anyArtifactExists = artifactExistence.any((exists) => exists);
  final allArtifactsExist =
      artifactExistence.isNotEmpty &&
      artifactExistence.every((exists) => exists);
  return PhotoItemPlan(
    itemId: item.id,
    inputPath: item.inputPath,
    appleLiveMoviePath: item.appleLiveMoviePath,
    resolution: resolution,
    outputPath: outputPath,
    publishedOutputPath: publishedOutputPath,
    artifacts: artifacts,
    blockers: blockers,
    forceRerun: forceRerun,
    outputExists: outputExists,
    anyArtifactExists: anyArtifactExists,
    allArtifactsExist: allArtifactsExist,
    completedTarget: item.completedTarget,
    completedAppleLivePhotoMode: item.completedAppleLivePhotoMode,
    completedMotionPhotoMode: item.completedMotionPhotoMode,
    publishedOutputPaths: item.publishedOutputPaths,
  );
}

class PhotoQueuePlanSnapshot {
  final List<PhotoItemPlan> plans;
  final Map<String, PhotoItemPlan> byItemId;

  PhotoQueuePlanSnapshot(List<PhotoItemPlan> plans)
    : plans = List.unmodifiable(plans),
      byItemId = Map.unmodifiable({
        for (final plan in plans) plan.itemId: plan,
      });

  String get fingerprint =>
      plans.map((plan) => plan.executionFingerprint()).join('\n');
}

bool _hasQueueShapeBlockers(PhotoItemPlan plan) => plan.blockers.isNotEmpty;

void _addUniqueBlock(PhotoItemPlan plan, PhotoPlanBlock block) {
  if (plan.blockers.any(
    (existing) => existing.fingerprint == block.fingerprint,
  )) {
    return;
  }
  plan.blockers.add(block);
}

List<String> protectedPhotoOutputPaths(QueueItem item) {
  if (item.legacyOutputPaths.isNotEmpty) {
    return [...item.publishedOutputPaths, ...item.legacyOutputPaths];
  }
  if (item.publishedOutputPaths.isNotEmpty) return item.publishedOutputPaths;
  // Earlier checkpoints have a result path but no publication inventory.
  // Reserve the previous result during redo without granting export rights.
  if (!item.isSuccessful && !item.hasRedoResult) return const [];
  return [
    for (final artifact in publishedPhotoOutputArtifactsFor(item))
      artifact.path,
  ];
}

/// Build and cross-check the current queue plans. Plans with source/settings
/// blockers are excluded before output conflicts are compared, so one invalid
/// independent photo never blocks another photo's single-item execution.
PhotoQueuePlanSnapshot buildPhotoQueuePlanSnapshot(
  List<QueueItem> queue,
  ConversionConfig globalConfig, {
  String? fallbackDir,
  Set<String> forceRerunIds = const {},
}) {
  final plans = [
    for (final item in queue)
      buildPhotoItemPlan(
        item,
        globalConfig,
        fallbackDir: fallbackDir,
        forceRerun: forceRerunIds.contains(item.id) || item.redoPending,
      ),
  ];
  final itemsById = {for (final item in queue) item.id: item};

  // Original inputs and already-published outputs are never available as
  // write targets. This check intentionally includes completed items whose
  // outputs would otherwise no longer participate in pending-plan duplicate
  // detection.
  for (final plan in plans) {
    if (_hasQueueShapeBlockers(plan)) continue;
    for (final other in queue) {
      if (other.id == plan.itemId) continue;
      for (final input in [
        other.inputPath,
        if (other.appleLiveMoviePath != null) other.appleLiveMoviePath!,
      ]) {
        for (final artifact in plan.artifacts) {
          if (artifact.isDirectory) continue;
          if (_samePath(artifact.path, input) ||
              outputWouldOverwriteInput(input, artifact.path)) {
            _addUniqueBlock(
              plan,
              PhotoPlanBlock(
                PhotoPlanBlockKind.protectedInput,
                '输出会覆盖另一张照片的原始文件',
                path: artifact.path,
                otherItemId: other.id,
              ),
            );
          }
        }
      }
      for (final published in protectedPhotoOutputPaths(other)) {
        final publishedIsDirectory =
            FileSystemEntity.typeSync(published, followLinks: false) ==
                FileSystemEntityType.directory ||
            published.toLowerCase().endsWith('.pvt');
        for (final artifact in plan.artifacts) {
          if (_artifactOverlapsPath(
            artifact,
            published,
            pathIsDirectory: publishedIsDirectory,
          )) {
            _addUniqueBlock(
              plan,
              PhotoPlanBlock(
                PhotoPlanBlockKind.protectedOutput,
                '输出会覆盖另一张照片已发布的成品',
                path: artifact.path,
                otherItemId: other.id,
              ),
            );
          }
        }
      }
    }
  }

  // Terminal outputs are protected as existing files, but they are not write
  // intents in this round unless an explicit redo has rebuilt their plan. A
  // pending item aiming at someone else's published output must not make
  // that completed item unexecutable; only the offender is blocked.
  final comparable = plans.where((plan) {
    if (plan.blockers.isNotEmpty) return false;
    final item = itemsById[plan.itemId];
    if (item == null) return false;
    return plan.forceRerun || _selectableStatus(item.status);
  }).toList();
  for (var i = 0; i < comparable.length; i++) {
    for (var j = i + 1; j < comparable.length; j++) {
      final a = comparable[i];
      final b = comparable[j];
      String? conflictPath;
      for (final left in a.artifacts) {
        for (final right in b.artifacts) {
          if (artifactPathsOverlap(left, right)) {
            conflictPath = left.path;
            break;
          }
        }
        if (conflictPath != null) break;
      }
      if (conflictPath == null) continue;
      for (final (plan, other) in [(a, b), (b, a)]) {
        _addUniqueBlock(
          plan,
          PhotoPlanBlock(
            PhotoPlanBlockKind.duplicateOutput,
            '输出路径与 ${itemsById[other.itemId]?.inputPath.split(RegExp(r'[/\\]')).last ?? '另一张照片'} 冲突',
            path: conflictPath,
            otherItemId: other.itemId,
          ),
        );
      }
    }
  }
  return PhotoQueuePlanSnapshot(plans);
}

OutputPlanStatus outputPlanStatusFor(PhotoItemPlan plan) {
  if (plan.blockers.any(
    (block) => block.kind == PhotoPlanBlockKind.inputMissing,
  )) {
    return OutputPlanStatus.inputMissing;
  }
  if (plan.blockers.any(
    (block) => block.kind == PhotoPlanBlockKind.outputIsInput,
  )) {
    return OutputPlanStatus.outputIsInput;
  }
  if (plan.blockers.any(
    (block) => block.kind == PhotoPlanBlockKind.outputParentIsFile,
  )) {
    return OutputPlanStatus.outputParentIsFile;
  }
  if (plan.blockers.any(
    (block) =>
        block.kind == PhotoPlanBlockKind.duplicateOutput ||
        block.kind == PhotoPlanBlockKind.protectedInput ||
        block.kind == PhotoPlanBlockKind.protectedOutput,
  )) {
    return OutputPlanStatus.duplicateOutput;
  }
  if (plan.skipsExisting) return OutputPlanStatus.skipsExistingValidOutput;
  if (plan.willOverwriteExisting) return OutputPlanStatus.willOverwriteExisting;
  return OutputPlanStatus.ready;
}

/// How the artifacts already on disk relate to one planned conversion.
/// Preflight and execution must agree on this classification: a silent
/// overwrite happens exactly when they diverge.
enum PhotoReuseClass {
  /// Nothing needs writing: the input already satisfies the request.
  inPlaceSatisfied,

  /// Every artifact exists, verifies against the request and is attributed
  /// to this item by the publication record. Execution may reuse it.
  reusable,

  /// Artifacts exist but cannot be reused. Conversion may proceed only with
  /// overwrite authorization captured when the round was confirmed.
  overwriteRequired,

  /// No artifacts exist; conversion writes freely.
  clean,
}

class PhotoExecutionTask {
  final PhotoItemPlan plan;
  final bool explicitRerun;

  /// The reuse classification captured when the round was confirmed. Execution
  /// re-verifies before acting on it, but overwrite authorization derives from
  /// this frozen verdict: only a task confirmed as [PhotoReuseClass.overwriteRequired]
  /// may replace existing artifacts.
  final PhotoReuseClass? confirmedReuseClass;

  const PhotoExecutionTask(
    this.plan, {
    this.explicitRerun = false,
    this.confirmedReuseClass,
  });

  PhotoExecutionTask withReuseClass(PhotoReuseClass reuseClass) =>
      PhotoExecutionTask(
        plan,
        explicitRerun: explicitRerun,
        confirmedReuseClass: reuseClass,
      );

  /// Overwrite was offered to the user at confirmation time and accepted with
  /// the round. Without this, execution must never replace existing artifacts.
  bool get overwriteAuthorized =>
      confirmedReuseClass == PhotoReuseClass.overwriteRequired;

  String get itemId => plan.itemId;
  bool get forceRerun => plan.forceRerun || explicitRerun;
  String get outputPath => plan.outputPath;
  ConversionConfig get config => plan.effectiveConfig;
  RequestedLayers get requestedLayers => plan.requestedLayers;

  String get fingerprint => '${plan.executionFingerprint()}|$explicitRerun';
}

bool _selectableStatus(QueueItemStatus status) =>
    status == QueueItemStatus.pending ||
    status == QueueItemStatus.failed ||
    status == QueueItemStatus.cancelled;

/// Candidate IDs a batch would attempt before admission/output filtering.
List<String> batchCandidateIds(List<QueueItem> queue) => [
  for (final item in queue)
    if (_selectableStatus(item.status)) item.id,
];

/// Select executable batch tasks in current queue order. Failed and cancelled
/// items are candidates without mutating them before user confirmation.
List<PhotoExecutionTask> selectBatchTasks(
  List<QueueItem> queue,
  PhotoQueuePlanSnapshot snapshot, {
  Set<String> explicitRerunIds = const <String>{},
}) {
  final tasks = <PhotoExecutionTask>[];
  for (final item in queue) {
    final explicit = explicitRerunIds.contains(item.id);
    if (!_selectableStatus(item.status) && !explicit) continue;
    final plan = snapshot.byItemId[item.id];
    if (plan == null || !plan.executable) continue;
    tasks.add(
      PhotoExecutionTask(plan, explicitRerun: item.redoPending || explicit),
    );
  }
  return tasks;
}

/// Select exactly one item by stable queue ID. Successful/skipped items are
/// eligible only when [explicitRerun] is true.
PhotoExecutionTask? selectSingleTask(
  QueueItem item,
  PhotoQueuePlanSnapshot snapshot, {
  bool explicitRerun = false,
}) {
  final successful =
      item.status == QueueItemStatus.converted ||
      item.status == QueueItemStatus.skippedExisting ||
      item.status == QueueItemStatus.skippedPolicy;
  if (item.status == QueueItemStatus.running) return null;
  if (successful && !explicitRerun) return null;
  if (!successful && !_selectableStatus(item.status)) return null;
  final plan = snapshot.byItemId[item.id];
  if (plan == null || !plan.executable) return null;
  return PhotoExecutionTask(
    plan,
    explicitRerun: explicitRerun || item.redoPending || plan.forceRerun,
  );
}

/// Deterministic round dispatcher. Tests can complete IDs in any order while
/// production consumes the same queue-order sequence.
class PhotoExecutionSchedule {
  final List<String> order;
  int _cursor = 0;
  final Set<String> _running = <String>{};

  PhotoExecutionSchedule(List<String> order) : order = List.unmodifiable(order);

  List<String> dispatch(int availableSlots) {
    final result = <String>[];
    while (availableSlots - result.length > 0 && _cursor < order.length) {
      final id = order[_cursor++];
      _running.add(id);
      result.add(id);
    }
    return result;
  }

  void complete(String id) {
    _running.remove(id);
  }

  /// Drop every not-yet-dispatched ID after cancellation and return them in
  /// round order. Already running tasks remain tracked until completion.
  List<String> cancelNotStarted() {
    final remaining = order.sublist(_cursor);
    _cursor = order.length;
    return remaining;
  }

  int get runningCount => _running.length;
  bool get exhausted => _cursor >= order.length && _running.isEmpty;
  List<String> get notStarted => order.sublist(_cursor);
  Set<String> get running => Set.unmodifiable(_running);
}

/// Outputs eligible for round-scoped auto-save: newly converted in exactly
/// this round. Skip-existing and historical completed items are excluded even
/// though they remain visible in the queue.
List<QueueItem> newlyConvertedItemsForRound(
  List<QueueItem> queue,
  PhotoExecutionRound round,
) => [
  for (final item in queue)
    if (round.convertedIds.contains(item.id) &&
        item.status == QueueItemStatus.converted)
      item,
];

class PhotoExecutionRoundStats {
  final int total;
  final int converted;
  final int skippedExisting;
  final int skippedPolicy;
  final int failed;
  final int cancelled;

  const PhotoExecutionRoundStats({
    required this.total,
    required this.converted,
    required this.skippedExisting,
    required this.skippedPolicy,
    required this.failed,
    required this.cancelled,
  });

  int get skipped => skippedExisting + skippedPolicy;
  int get finished => converted + skipped + failed + cancelled;
}

/// Outcome accounting for exactly the tasks confirmed into one round.
class PhotoExecutionRound {
  final List<PhotoExecutionTask> tasks;
  final bool batch;
  final DateTime startedAt;
  final Set<String> convertedIds = <String>{};
  final Set<String> skippedExistingIds = <String>{};
  final Set<String> skippedPolicyIds = <String>{};
  final Set<String> failedIds = <String>{};
  final Set<String> cancelledIds = <String>{};
  bool cancelRequested = false;
  bool finished = false;

  PhotoExecutionRound({
    required List<PhotoExecutionTask> tasks,
    required this.batch,
    DateTime? startedAt,
  }) : tasks = List.unmodifiable(tasks),
       startedAt = startedAt ?? DateTime.now();

  Set<String> get itemIds => tasks.map((task) => task.itemId).toSet();

  Map<String, PhotoExecutionTask> get tasksById => {
    for (final task in tasks) task.itemId: task,
  };

  bool contains(String itemId) => itemIds.contains(itemId);

  void recordOutcome(String itemId, QueueItemStatus status) {
    if (!contains(itemId)) return;
    for (final set in [
      convertedIds,
      skippedExistingIds,
      skippedPolicyIds,
      failedIds,
      cancelledIds,
    ]) {
      set.remove(itemId);
    }
    switch (status) {
      case QueueItemStatus.converted:
        convertedIds.add(itemId);
      case QueueItemStatus.skippedExisting:
        skippedExistingIds.add(itemId);
      case QueueItemStatus.skippedPolicy:
        skippedPolicyIds.add(itemId);
      case QueueItemStatus.failed:
        failedIds.add(itemId);
      case QueueItemStatus.cancelled:
        cancelledIds.add(itemId);
      case QueueItemStatus.pending:
      case QueueItemStatus.running:
        break;
    }
  }

  PhotoExecutionRoundStats get stats => PhotoExecutionRoundStats(
    total: tasks.length,
    converted: convertedIds.length,
    skippedExisting: skippedExistingIds.length,
    skippedPolicy: skippedPolicyIds.length,
    failed: failedIds.length,
    cancelled: cancelledIds.length,
  );
}
