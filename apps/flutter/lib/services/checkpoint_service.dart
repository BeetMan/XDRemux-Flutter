/// Checkpoint persistence service for batch conversion resume (M6).
///
/// Checkpoint file is stored in the app's application support directory
/// as `xdremux_checkpoint.jsonl`.
library;

import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

import '../models/app_models.dart';
import '../models/checkpoint_model.dart';
import 'output_export_service.dart'
    show hasLivePhotoOutput, livePhotoBundleDir, livePhotoBundledPath;
import 'photo_execution.dart'
    show protectedPhotoOutputPaths, publishedPhotoOutputArtifactsFor;
import 'transfer/transfer_queue.dart';
import 'transfer/transfer_storage.dart';
import 'transfer/transfer_copy.dart';

class CheckpointService {
  CheckpointService._();

  static const _fileName = 'xdremux_checkpoint.jsonl';
  static const _materializedInputDirName = 'xdremux_checkpoint_inputs';
  static File? _checkpointFile;

  @visibleForTesting
  static Future<void> get pendingWritesForTesting => _saveChain;

  /// Test-only hook: drop the cached checkpoint location and pending writes
  /// so a mocked documents directory in the next test is honored.
  @visibleForTesting
  static void resetForTesting() {
    _checkpointFile = null;
    _saveChain = Future<void>.value();
  }

  // ---------------------------------------------------------------------------
  // File location
  // ---------------------------------------------------------------------------

  static Future<File> _getFile() async {
    if (_checkpointFile != null) return _checkpointFile!;
    final dir = await getApplicationSupportDirectory();
    _checkpointFile = File('${dir.path}${Platform.pathSeparator}$_fileName');
    return _checkpointFile!;
  }

  // ---------------------------------------------------------------------------
  // Input materialization
  // ---------------------------------------------------------------------------

  static Future<Directory> _inputDirectory() async {
    final supportDir = await getApplicationSupportDirectory();
    return Directory(
      '${supportDir.path}${Platform.pathSeparator}$_materializedInputDirName',
    ).create(recursive: true);
  }

  static String _inputName(String originalName) {
    final safeName = originalName.replaceAll(
      RegExp(r'[<>:"/\\|?*\x00-\x1F]'),
      '_',
    );
    return safeName.isEmpty ? 'input.heic' : safeName;
  }

  /// An Android photo grant has no local file yet. Stream it straight into a
  /// private snapshot, using the same per-URI output identity as cached picks.
  static Future<String> reserveGalleryInput(Uri uri, String displayName) async {
    final dir = await _inputDirectory();
    final key = _stableInputKey(uri.toString());
    final bucket = await dir.createTemp('pick-${key}_');
    return '${bucket.path}${Platform.pathSeparator}${_inputName(displayName)}';
  }

  /// Keep picker/cache-backed inputs alive for checkpoint resume.
  ///
  /// File pickers on iOS and Android commonly return a path under the OS
  /// temporary directory. That path can disappear when the app is killed,
  /// leaving a checkpoint that points at an unreadable source. Only temporary
  /// inputs are copied; real user paths stay in place so EXIF/GPS and output
  /// directory behavior remain unchanged.
  static Future<String> materializeTemporaryInput(
    String inputPath, {
    Uri? documentUri,
  }) async {
    final source = File(inputPath);
    if (!source.existsSync()) return inputPath;

    final tempDir = await getTemporaryDirectory();
    if (!_isWithin(inputPath, tempDir.path)) return inputPath;

    try {
      final stat = await source.stat();
      final dir = await _inputDirectory();
      final originalName = inputPath.split(RegExp(r'[/\\]')).last;
      final safeName = _inputName(originalName);
      final pick = pickedInputBucket(inputPath);
      // A re-picked document should find its earlier output, but never
      // replace the bytes of a queued snapshot of that document.
      final key = _stableInputKey(
        pick != null && documentUri != null
            ? documentUri.toString()
            : '$inputPath|${stat.size}|${stat.modified.millisecondsSinceEpoch}',
      );
      final bucketName = pick == null ? key : 'pick-${key}_$pick';
      final bucket = Directory(
        '${dir.path}${Platform.pathSeparator}$bucketName',
      );
      await bucket.create(recursive: true);
      final destination = File(
        '${bucket.path}${Platform.pathSeparator}$safeName',
      );

      if (!destination.existsSync() ||
          await destination.length() != stat.size) {
        await source.copy(destination.path);
      }
      return destination.path;
    } catch (_) {
      // The picker path remains usable for the current run even if the
      // persistent copy cannot be made. The caller will surface a missing
      // source on a later resume rather than failing file selection now.
      return inputPath;
    }
  }

  static bool _isWithin(String child, String parent) {
    String normalize(String value) {
      var result = value.replaceAll('\\', '/');
      while (result.length > 1 && result.endsWith('/')) {
        result = result.substring(0, result.length - 1);
      }
      return result.toLowerCase();
    }

    final c = normalize(child);
    final p = normalize(parent);
    return c == p || c.startsWith('$p/');
  }

  static String _stableInputKey(String text) {
    // FNV-1a keeps the materialized filename deterministic across app
    // launches without adding a crypto dependency.
    var hash = 0xcbf29ce484222325;
    for (final codeUnit in text.codeUnits) {
      hash ^= codeUnit;
      hash = (hash * 0x100000001b3) & 0xffffffffffffffff;
    }
    return hash.toRadixString(16).padLeft(16, '0');
  }

  /// Persist the queue edit before releasing the files that it owned.
  static Future<void> releaseQueueInputs(
    Iterable<String> paths, {
    Future<void> Function()? persist,
  }) => TransferQueue.withInputAccess(() async {
    await persist?.call();
    for (final path in paths) {
      await _cleanupSingleMaterializedInput(path);
    }
  });

  static Future<void> cleanupMaterializedInputs(
    Checkpoint checkpoint, {
    Set<String> retainedPaths = const {},
  }) => TransferQueue.withInputAccess(() async {
    for (final item in checkpoint.items) {
      await _cleanupSingleMaterializedInput(
        item.inputPath,
        retainedPaths: retainedPaths,
      );
    }
  });

  static Future<void> cleanupSingleMaterializedInput(String inputPath) =>
      releaseQueueInputs([inputPath]);

  static Future<void> _cleanupSingleMaterializedInput(
    String inputPath, {
    Set<String> retainedPaths = const {},
  }) async {
    try {
      final supportDir = await getApplicationSupportDirectory();
      final dir = Directory(
        '${supportDir.path}${Platform.pathSeparator}$_materializedInputDirName',
      );
      if (!_isWithin(inputPath, dir.path)) return;
      final retained = {...retainedPaths, ...TransferQueue.retainedInputPaths};
      if (retained.contains(inputPath)) return;
      if (transferReceiptIdForInput(inputPath) != null) {
        await cleanReleasedTransferCopy(inputPath, retained);
        return;
      }
      final file = File(inputPath);
      if (file.existsSync()) await file.delete();
      final parent = file.parent;
      if (parent.existsSync() && parent.listSync().isEmpty) {
        await parent.delete();
      }
    } catch (_) {}
  }

  /// Remove all persistent picker copies.
  static Future<void> cleanupAllMaterializedInputs() =>
      TransferQueue.withInputAccess(_cleanupAllMaterializedInputs);
  static Future<void> _cleanupAllMaterializedInputs() async {
    try {
      final supportDir = await getApplicationSupportDirectory();
      final dir = Directory(
        '${supportDir.path}${Platform.pathSeparator}$_materializedInputDirName',
      );
      if (dir.existsSync()) {
        // Transfer buckets have durable receipt/ACK records and may be mid-copy.
        // Queue removal cleans their specific paths; clear-all only owns picker copies.
        for (final child in dir.listSync(followLinks: false)) {
          final name = child.path.split(RegExp(r'[/\\]')).last;
          if (name.startsWith('transfer-')) continue;
          if (child is Directory) await child.delete(recursive: true);
        }
        if (dir.listSync().isEmpty) await dir.delete();
      }
    } catch (_) {}
  }

  // ---------------------------------------------------------------------------
  // Config hash (for signature-based resume validation)
  // ---------------------------------------------------------------------------

  /// Compute a simple hash of the conversion config that affects output.
  /// If config changes significantly, the checkpoint may be invalidated.
  static String computeConfigHash(ConversionConfig config) {
    final payload = jsonEncode({
      'family': config.family.name,
      'backend': config.backend.name,
      'outputMode': config.outputMode.name,
      'outputContainer': config.outputContainer.name,
      'jpegQuality': config.jpegQuality,
      'oppoCompatibility': config.oppoCompatibility.name,
      'applePhotographicStyles': config.applePhotographicStyles,
      'applePhotographicStyles3': config.applePhotographicStyles3,
      'applePortrait': config.applePortrait,
      if (config.outputTarget == OutputTarget.appleHeic && config.gainMap444)
        'gainMap444': true,
      'appleLivePhotoDefaultPolicy': config.appleLivePhotoDefaultPolicy.name,
      'outputDirectory': config.outputDirectory,
      'fileNameSuffix': config.fileNameSuffix,
    });
    // Simple hash: use Dart's built-in hashCode (sufficient for change detection)
    return payload.hashCode.toUnsigned(32).toRadixString(16).padLeft(8, '0');
  }

  // ---------------------------------------------------------------------------
  // Save
  // ---------------------------------------------------------------------------

  /// Save checkpoint to disk (atomic write via temp file + rename).
  ///
  /// Saves are serialized: parallel conversions complete in bursts, and two
  /// concurrent saves sharing one tmp path made the loser fail the rename
  /// (unhandled PathNotFoundException). Chaining keeps writes atomic and
  /// races impossible.
  static Future<void> _saveChain = Future.value();

  static Future<void> save(
    Checkpoint checkpoint, {
    bool requirePersistence = false,
  }) {
    final task = _saveChain.then(
      (_) => _saveNow(checkpoint, requirePersistence),
    );
    // Keep the chain alive even if one save fails.
    _saveChain = task.catchError((_) {});
    return task;
  }

  static Future<void> _saveNow(
    Checkpoint checkpoint,
    bool requirePersistence,
  ) async {
    final file = await _getFile();
    await file.parent.create(recursive: true);
    final tmpPath = '${file.path}.tmp';
    final tmpFile = File(tmpPath);
    try {
      await tmpFile.writeAsString(checkpoint.toJsonl(), flush: true);
      await tmpFile.rename(file.path);
    } on FileSystemException {
      if (requirePersistence) rethrow;
    } finally {
      if (await tmpFile.exists()) await tmpFile.delete();
    }
  }

  /// Incremental save: update a single item's status and persist.
  /// This is called after each file completes to minimize data loss on crash.
  static Future<void> saveIncremental(Checkpoint checkpoint) async {
    await save(checkpoint);
  }

  // ---------------------------------------------------------------------------
  // Load
  // ---------------------------------------------------------------------------

  /// Load existing checkpoint if present. Returns null if no checkpoint
  /// or if the file is corrupted.
  static Future<Checkpoint?> load() async {
    final file = await _getFile();
    if (!file.existsSync()) return null;

    try {
      final content = await file.readAsString();
      // The checkpoint lives in <home>/Library/Application Support on iOS.
      return Checkpoint.fromJsonl(
        content,
        iosHome: Platform.isIOS ? file.parent.parent.parent.path : null,
      );
    } catch (_) {
      return null;
    }
  }

  /// Check if a resumable checkpoint exists.
  static Future<bool> hasCheckpoint() async {
    final file = await _getFile();
    return file.existsSync();
  }

  // ---------------------------------------------------------------------------
  // Delete
  // ---------------------------------------------------------------------------

  /// Delete behind any already queued saves.
  static Future<void> delete() {
    final task = _saveChain.then((_) async {
      final file = await _getFile();
      if (await file.exists()) await file.delete();
    });
    _saveChain = task.catchError((_) {});
    return task;
  }

  static Future<void> discardUncommittedSave() {
    final task = _saveChain.then((_) async {
      final file = File('${(await _getFile()).path}.tmp');
      if (await file.exists()) await file.delete();
    });
    _saveChain = task.catchError((_) {});
    return task;
  }

  // ---------------------------------------------------------------------------
  // Resume validation
  // ---------------------------------------------------------------------------

  /// Validate whether a checkpoint item's source file is still valid
  /// (exists, same size, same mtime). Returns false if the file has
  /// changed since the checkpoint was created.
  static bool isSourceUnchanged(CheckpointItem item) {
    try {
      final file = File(item.inputPath);
      final movie = item.appleLiveMoviePath;
      if (isTransferLivePhotoInput(item.inputPath, movie)) {
        final marker = File(
          '${file.parent.path}${Platform.pathSeparator}receipt.json',
        );
        final data = jsonDecode(marker.readAsStringSync()) as Map;
        final members = transferCopyMembers(data);
        final video = File(movie!);
        return members.length == 2 &&
            data['id'] == transferReceiptIdForInput(item.inputPath) &&
            members[0].name == file.uri.pathSegments.last &&
            members[1].name == video.uri.pathSegments.last &&
            file.lengthSync() == members[0].size &&
            video.lengthSync() == members[1].size;
      }
      if (!file.existsSync()) return false;
      final stat = file.statSync();
      return stat.size == item.inputSize &&
          stat.modified.millisecondsSinceEpoch == item.inputMtimeMs;
    } catch (_) {
      return false;
    }
  }

  /// Create checkpoint items from the current queue, capturing file metadata.
  static List<CheckpointItem> createItemsFromQueue(List<QueueItem> queue) {
    return queue.map((item) {
      int size = 0;
      int mtimeMs = 0;
      try {
        final file = File(item.inputPath);
        if (file.existsSync()) {
          final stat = file.statSync();
          size = stat.size;
          mtimeMs = stat.modified.millisecondsSinceEpoch;
        }
      } catch (_) {}

      return CheckpointItem(
        inputPath: item.inputPath,
        outputPath: item.outputPath,
        status: switch (item.status) {
          QueueItemStatus.converted => CheckpointItemStatus.converted,
          QueueItemStatus.skippedExisting =>
            CheckpointItemStatus.skippedExisting,
          QueueItemStatus.skippedPolicy => CheckpointItemStatus.skippedPolicy,
          QueueItemStatus.failed => CheckpointItemStatus.failed,
          _ => CheckpointItemStatus.pending,
        },
        policyReason: item.policyReason,
        error: item.errorMessage,
        finishedAt: item.finishedAt,
        inputSize: size,
        inputMtimeMs: mtimeMs,
        captureModeKey: item.captureModeKey,
        captureModeFolderName: item.captureModeFolderName,
        classificationStatus: item.classificationStatus,
        hdrKind: item.hdrKind,
        sourceStyles: item.sourceStyles,
        sourcePortrait: item.sourcePortrait,
        completedTarget: item.completedTarget?.name,
        family: item.family,
        huaweiHdr: item.huaweiHdr,
        huaweiHasXtstyle: item.huaweiHasXtstyle,
        huaweiPortrait: item.huaweiPortrait,
        motionPhoto: item.motionPhoto?.toJson(),
        motionPhotoMode: item.motionPhotoMode.name,
        appleLiveMoviePath: item.appleLiveMoviePath,
        queueId: item.id,
        appleLivePhotoMode: item.appleLivePhotoMode.name,
        photoOptions: item.photoOptions,
        appleLivePhotoModeOverride: item.appleLivePhotoModeOverride,
        motionPhotoModeOverride: item.motionPhotoModeOverride,
        androidMotionOverride: item.androidMotionOverride,
        completedAndroidMotion: item.completedAndroidMotion,
        admissionIssue: item.admissionIssue,
        redoPending: item.redoPending,
        redoResultPath: item.redoResultPath,
        redoResultUsesInput: item.redoResultUsesInput,
        completedAppleLivePhotoMode: item.completedAppleLivePhotoMode?.name,
        completedMotionPhotoMode: item.completedMotionPhotoMode?.name,
        completedPhotoOptions: item.completedPhotoOptions,
        publishedOutputPaths: item.publishedOutputPaths,
        legacyOutputPaths: item.legacyOutputPaths,
      );
    }).toList();
  }

  /// Rebuild one queue item from a checkpoint record using the current global
  /// defaults. Completed items keep the actual output path written by the run;
  /// pending/failed items are re-planned so inherited settings pick up the
  /// latest global defaults while explicit per-photo overrides remain frozen.
  static QueueItem queueItemFromCheckpoint(
    CheckpointItem cpItem,
    ConversionConfig config, {
    required String fallbackId,
    String? fallbackDir,
  }) {
    final status = switch (cpItem.status) {
      CheckpointItemStatus.converted => QueueItemStatus.converted,
      CheckpointItemStatus.skippedExisting => QueueItemStatus.skippedExisting,
      CheckpointItemStatus.skippedPolicy => QueueItemStatus.skippedPolicy,
      CheckpointItemStatus.failed => QueueItemStatus.failed,
      CheckpointItemStatus.pending => QueueItemStatus.pending,
    };
    final mpJson = cpItem.motionPhoto;
    final item = QueueItem(
      id: cpItem.queueId ?? fallbackId,
      inputPath: cpItem.inputPath,
      outputPath: cpItem.outputPath,
      status: status,
      errorMessage: cpItem.error,
      policyReason: cpItem.policyReason,
      finishedAt: cpItem.finishedAt,
      captureModeKey: cpItem.captureModeKey,
      captureModeFolderName: cpItem.captureModeFolderName,
      classificationStatus: cpItem.classificationStatus,
      hdrKind: cpItem.hdrKind,
      sourceStyles: cpItem.sourceStyles,
      sourcePortrait: cpItem.sourcePortrait,
      completedTarget: OutputTarget.values
          .where((target) => target.name == cpItem.completedTarget)
          .firstOrNull,
      family: cpItem.family,
      huaweiHdr: cpItem.huaweiHdr,
      huaweiHasXtstyle: cpItem.huaweiHasXtstyle,
      huaweiPortrait: cpItem.huaweiPortrait,
      motionPhoto: mpJson == null ? null : MotionPhotoSummary.fromJson(mpJson),
      motionPhotoMode: MotionPhotoMode.values.firstWhere(
        (mode) => mode.name == cpItem.motionPhotoMode,
        orElse: () => MotionPhotoMode.livePhotoPair,
      ),
      motionPhotoModeOverride: cpItem.motionPhotoModeOverride,
      androidMotionOverride: cpItem.androidMotionOverride,
      completedAndroidMotion: cpItem.completedAndroidMotion,
      appleLiveMoviePath: cpItem.appleLiveMoviePath,
      appleLivePhotoMode: AppleLivePhotoMode.values.firstWhere(
        (mode) => mode.name == cpItem.appleLivePhotoMode,
        orElse: () => AppleLivePhotoMode.googleHeic,
      ),
      appleLivePhotoModeOverride: cpItem.appleLivePhotoModeOverride,
      photoOptions: cpItem.photoOptions,
      admissionIssue: cpItem.admissionIssue,
      redoPending: cpItem.redoPending,
      redoResultPath: cpItem.redoResultPath,
      redoResultUsesInput: cpItem.redoResultUsesInput,
      completedAppleLivePhotoMode: AppleLivePhotoMode.values
          .where((mode) => mode.name == cpItem.completedAppleLivePhotoMode)
          .firstOrNull,
      completedMotionPhotoMode: MotionPhotoMode.values
          .where((mode) => mode.name == cpItem.completedMotionPhotoMode)
          .firstOrNull,
      completedPhotoOptions: cpItem.completedPhotoOptions,
      publishedOutputPaths: List<String>.of(cpItem.publishedOutputPaths),
    );

    item.legacyOutputPaths = cpItem.legacyOutputPaths;
    // Older checkpoints only stored the concrete mode. Freeze it before a
    // change to the next conversion can replace the cached mode.
    if (status == QueueItemStatus.converted ||
        status == QueueItemStatus.skippedExisting) {
      if (item.motionPhoto != null) {
        item.completedMotionPhotoMode ??= item.motionPhotoMode;
      }
      if (item.hasAppleLivePair) {
        item.completedAppleLivePhotoMode ??= item.appleLivePhotoMode;
      }
      // Resolve the flat planned name before reserving the recovered bundle.
      if (hasLivePhotoOutput(item) &&
          livePhotoBundleDir(item.outputPath) == null &&
          !File(item.outputPath).existsSync()) {
        final bundled = livePhotoBundledPath(item.outputPath);
        if (File(bundled).existsSync()) {
          item.outputPath = bundled;
          if (item.legacyOutputPaths.isNotEmpty) {
            item.legacyOutputPaths = {
              ...item.legacyOutputPaths,
              for (final artifact in publishedPhotoOutputArtifactsFor(item))
                artifact.path,
            }.toList();
          }
        }
      }
    }
    if (item.legacyOutputPaths.isEmpty && item.publishedOutputPaths.isEmpty) {
      item.legacyOutputPaths = protectedPhotoOutputPaths(item);
    }
    if (status == QueueItemStatus.pending || status == QueueItemStatus.failed) {
      final resolution = resolveAndApplyPhotoSettings(config, item);
      item.outputPath = resolution.effectiveConfig.outputPathFor(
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
    }
    return item;
  }

  /// Update a checkpoint item's status after conversion.
  static void updateItemStatus(
    Checkpoint checkpoint,
    QueueItem result,
    CheckpointItemStatus status,
  ) {
    for (final item in checkpoint.items) {
      final matches = item.queueId != null
          ? item.queueId == result.id
          : item.inputPath == result.inputPath;
      if (matches) {
        item.status = status;
        item.outputPath = result.outputPath;
        item.error = result.errorMessage;
        if (result.completedAndroidMotion != null) {
          item.completedTarget = null;
          item.completedPhotoOptions = null;
        } else {
          item.completedTarget =
              result.completedTarget?.name ?? item.completedTarget;
          item.completedPhotoOptions =
              result.completedPhotoOptions ?? item.completedPhotoOptions;
        }
        // A pending item may have inherited new defaults since batch start.
        item.appleLivePhotoMode = result.appleLivePhotoMode.name;
        item.motionPhotoMode = result.motionPhotoMode.name;
        item.admissionIssue = result.admissionIssue;
        item.redoPending = result.redoPending;
        item.redoResultPath = result.redoResultPath;
        item.redoResultUsesInput = result.redoResultUsesInput;
        item.completedAppleLivePhotoMode =
            result.completedAppleLivePhotoMode?.name ??
            item.completedAppleLivePhotoMode;
        item.completedAndroidMotion = result.completedAndroidMotion;
        item.completedMotionPhotoMode =
            result.completedMotionPhotoMode?.name ??
            item.completedMotionPhotoMode;
        item.legacyOutputPaths = result.legacyOutputPaths;
        item.publishedOutputPaths
          ..clear()
          ..addAll(result.publishedOutputPaths);
        item.finishedAt = DateTime.now();
        break;
      }
    }
  }
}
