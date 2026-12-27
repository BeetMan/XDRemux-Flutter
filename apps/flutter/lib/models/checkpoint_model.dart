/// Checkpoint model for batch conversion resume support (M6).
///
/// Uses JSONL format: first line is header, subsequent lines are per-file items.
library;

import 'dart:convert';

import 'app_models.dart';

T? _enumByName<T extends Enum>(List<T> values, String? name) {
  if (name == null) return null;
  for (final value in values) {
    if (value.name == name) return value;
  }
  return null;
}

// ---------------------------------------------------------------------------
// CheckpointHeader
// ---------------------------------------------------------------------------

class CheckpointHeader {
  final String configHash;
  final int totalJobs;
  final DateTime startedAt;
  final String appVersion;

  CheckpointHeader({
    required this.configHash,
    required this.totalJobs,
    required this.startedAt,
    required this.appVersion,
  });

  Map<String, dynamic> toJson() => {
    'type': 'header',
    'configHash': configHash,
    'totalJobs': totalJobs,
    'startedAt': startedAt.toIso8601String(),
    'appVersion': appVersion,
  };

  factory CheckpointHeader.fromJson(Map<String, dynamic> json) {
    return CheckpointHeader(
      configHash: json['configHash'] as String? ?? '',
      totalJobs: json['totalJobs'] as int? ?? 0,
      startedAt:
          DateTime.tryParse(json['startedAt'] as String? ?? '') ??
          DateTime.now(),
      appVersion: json['appVersion'] as String? ?? '',
    );
  }
}

// ---------------------------------------------------------------------------
// CheckpointItemStatus
// ---------------------------------------------------------------------------

enum CheckpointItemStatus {
  pending,
  converted,
  skippedExisting,
  skippedPolicy,
  failed;

  String get wire => name;

  static CheckpointItemStatus fromWire(String? s) {
    return CheckpointItemStatus.values.firstWhere(
      (e) => e.name == s,
      orElse: () => CheckpointItemStatus.pending,
    );
  }
}

// ---------------------------------------------------------------------------
// CheckpointItem
// ---------------------------------------------------------------------------

class CheckpointItem {
  final String inputPath;
  String outputPath;
  CheckpointItemStatus status;
  final int inputSize;
  final int inputMtimeMs;
  String? error;
  final String? policyReason;
  DateTime? finishedAt;

  /// Classification metadata so a restored queue item keeps its capture-mode
  /// grouping and HDR family without re-classifying.
  final String? captureModeKey;
  final String? captureModeFolderName;
  final String? classificationStatus;
  final String? hdrKind;
  final int sourceStyles;
  final bool sourcePortrait;
  String? completedTarget;
  final String? family;
  final bool huaweiHdr;
  final bool huaweiHasXtstyle;
  final Map<String, dynamic>? huaweiPortrait;

  /// Motion Photo detection result (null when not a Motion Photo) and the
  /// per-card handling mode, so restore reproduces the exact queue state.
  final Map<String, dynamic>? motionPhoto;
  String motionPhotoMode;

  /// Verified Apple Live Photo companion video and chosen Google Motion Photo
  /// export target, persisted so resuming restores the exact pair & format.
  final String? appleLiveMoviePath;
  final String? queueId;
  String appleLivePhotoMode;

  /// Per-photo conversion-options snapshot. Null means the photo inherits the
  /// current global target/quality/Apple editing defaults.
  final PhotoOptions? photoOptions;

  /// Explicit Apple Live Photo selection. Null means inheritance; a non-null
  /// `followOutputTarget` is itself an explicit choice. Records written before
  /// per-photo settings did not have this key: their legacy concrete mode is
  /// migrated to a fixed override so the restored queue keeps its old behavior.
  final AppleLivePhotoModeSelection? appleLivePhotoModeOverride;

  /// Explicit embedded Motion Photo mode override; null means inheritance.
  final MotionPhotoMode? motionPhotoModeOverride;
  final AndroidMotionOptions? androidMotionOverride;

  /// Admission assessment persisted separately from execution errors so a
  /// settings edit can clear exactly the stale refusal it caused.
  PhotoAdmissionIssue? admissionIssue;

  /// Whether this item carries an explicit re-conversion intent that must
  /// bypass skip-existing until a new output is published.
  bool redoPending;

  /// Primary file of the successful result retained while a redo is pending.
  /// Null means there is no addressable previous result (or a legacy record
  /// whose ownership cannot be reconstructed safely).
  String? redoResultPath;
  bool redoResultUsesInput;

  /// Modes and paths that describe the last real published output. These are
  /// execution facts, not edits, so inherited items remain inherited.
  String? completedAppleLivePhotoMode;
  String? completedMotionPhotoMode;
  AndroidMotionReceipt? completedAndroidMotion;
  PhotoOptions? completedPhotoOptions;
  final List<String> publishedOutputPaths;
  List<String> legacyOutputPaths;

  CheckpointItem({
    required this.inputPath,
    required this.outputPath,
    this.status = CheckpointItemStatus.pending,
    this.inputSize = 0,
    this.inputMtimeMs = 0,
    this.error,
    this.policyReason,
    this.finishedAt,
    this.captureModeKey,
    this.captureModeFolderName,
    this.classificationStatus,
    this.hdrKind,
    this.sourceStyles = 0,
    this.sourcePortrait = false,
    this.completedTarget,
    this.family,
    this.huaweiHdr = false,
    this.huaweiHasXtstyle = false,
    this.huaweiPortrait,
    this.motionPhoto,
    this.motionPhotoMode = 'livePhotoPair',
    this.appleLiveMoviePath,
    this.queueId,
    this.appleLivePhotoMode = 'googleHeic',
    this.photoOptions,
    this.appleLivePhotoModeOverride,
    this.motionPhotoModeOverride,
    this.androidMotionOverride,
    this.admissionIssue,
    this.redoPending = false,
    this.redoResultPath,
    this.redoResultUsesInput = false,
    this.completedAppleLivePhotoMode,
    this.completedMotionPhotoMode,
    this.completedAndroidMotion,
    this.completedPhotoOptions,
    List<String>? publishedOutputPaths,
    this.legacyOutputPaths = const [],
  }) : publishedOutputPaths = List<String>.of(
         publishedOutputPaths ?? const <String>[],
       );

  Map<String, dynamic> toJson() => {
    'type': 'item',
    'inputPath': inputPath,
    'outputPath': outputPath,
    'status': status.wire,
    'inputSize': inputSize,
    'inputMtimeMs': inputMtimeMs,
    if (error != null) 'error': error,
    if (policyReason != null) 'policyReason': policyReason,
    if (finishedAt != null) 'finishedAt': finishedAt!.toIso8601String(),
    if (captureModeKey != null) 'captureModeKey': captureModeKey,
    if (captureModeFolderName != null)
      'captureModeFolderName': captureModeFolderName,
    if (classificationStatus != null)
      'classificationStatus': classificationStatus,
    if (hdrKind != null) 'hdrKind': hdrKind,
    if (sourceStyles != 0) 'sourceStyles': sourceStyles,
    if (sourcePortrait) 'sourcePortrait': true,
    if (completedTarget != null) 'completedTarget': completedTarget,
    if (family != null) 'family': family,
    if (huaweiHdr) 'huaweiHdr': true,
    if (huaweiHasXtstyle) 'huaweiHasXtstyle': true,
    if (huaweiPortrait != null) 'huaweiPortrait': huaweiPortrait,
    if (motionPhoto != null) 'motionPhoto': motionPhoto,
    'motionPhotoMode': motionPhotoMode,
    // Always emit the per-photo schema keys, even when null. Their
    // presence marks a new-format record, so null unambiguously means
    // "inherit" instead of "old record without per-photo settings".
    'photoOptions': photoOptions?.toJson(),
    'motionPhotoModeOverride': motionPhotoModeOverride?.name,
    if (androidMotionOverride != null)
      'androidMotionOverride': androidMotionOverride!.toJson(),
    if (completedAndroidMotion != null)
      'completedAndroidMotion': completedAndroidMotion!.toJson(),
    'appleLivePhotoModeOverride': appleLivePhotoModeOverride?.name,
    'admissionIssue': admissionIssue?.toJson(),
    'redoPending': redoPending,
    if (redoResultPath != null) 'redoResultPath': redoResultPath,
    if (redoResultPath != null) 'redoResultUsesInput': redoResultUsesInput,
    if (completedAppleLivePhotoMode != null)
      'completedAppleLivePhotoMode': completedAppleLivePhotoMode,
    if (completedMotionPhotoMode != null)
      'completedMotionPhotoMode': completedMotionPhotoMode,
    if (completedPhotoOptions != null)
      'completedPhotoOptions': completedPhotoOptions!.toJson(),
    'publishedOutputPaths': publishedOutputPaths,
    if (legacyOutputPaths.isNotEmpty) 'legacyOutputPaths': legacyOutputPaths,
    if (queueId != null) 'queueId': queueId,
    if (appleLiveMoviePath != null) 'appleLiveMoviePath': appleLiveMoviePath,
    if (appleLiveMoviePath != null) 'appleLivePhotoMode': appleLivePhotoMode,
  };

  // iOS can move the data container during an update. Only relocate files
  // in our picker, transfer and output directories, never a Files provider URL.
  static final _iosContainer = RegExp(
    r'^.*/Containers/Data/Application/[0-9A-Fa-f-]{36}/'
    r'(?=Library/Application Support/xdremux_(?:checkpoint_inputs|transfer_outputs)/|Documents/output/)',
  );

  factory CheckpointItem.fromJson(
    Map<String, dynamic> json, {
    String? iosHome,
  }) {
    String resolvePath(String path) =>
        iosHome == null || path.startsWith('$iosHome/')
        ? path
        : path.replaceFirst(_iosContainer, '$iosHome/');
    String? pathField(String key) {
      final path = json[key] as String?;
      return path == null ? null : resolvePath(path);
    }

    final hasPerPhotoSchema =
        json.containsKey('photoOptions') ||
        json.containsKey('appleLivePhotoModeOverride') ||
        json.containsKey('motionPhotoModeOverride');
    final AppleLivePhotoModeSelection? appleLiveOverride;
    final MotionPhotoMode? motionOverride;
    if (hasPerPhotoSchema) {
      appleLiveOverride = AppleLivePhotoModeSelection.tryParse(
        json['appleLivePhotoModeOverride'] as String?,
      );
      motionOverride = _enumByName(
        MotionPhotoMode.values,
        json['motionPhotoModeOverride'] as String?,
      );
    } else {
      // Legacy records wrote concrete defaults even for ordinary stills. Only
      // a corresponding source makes one of those modes a real per-item choice.
      final legacyAppleMode = _enumByName(
        AppleLivePhotoMode.values,
        json['appleLivePhotoMode'] as String?,
      );
      final appleLiveMoviePath = json['appleLiveMoviePath'] as String?;
      appleLiveOverride =
          appleLiveMoviePath != null && appleLiveMoviePath.isNotEmpty
          ? AppleLivePhotoModeSelection.fromMode(legacyAppleMode)
          : null;
      motionOverride = json['motionPhoto'] is Map
          ? _enumByName(
              MotionPhotoMode.values,
              json['motionPhotoMode'] as String?,
            )
          : null;
    }
    final photoOptionsJson = json['photoOptions'];
    final photoOptions = photoOptionsJson is Map
        ? PhotoOptions.fromJson(Map<String, dynamic>.from(photoOptionsJson))
        : null;

    return CheckpointItem(
      inputPath: pathField('inputPath') ?? '',
      outputPath: pathField('outputPath') ?? '',
      status: CheckpointItemStatus.fromWire(json['status'] as String?),
      inputSize: json['inputSize'] as int? ?? 0,
      inputMtimeMs: json['inputMtimeMs'] as int? ?? 0,
      error: json['error'] as String?,
      policyReason: json['policyReason'] as String?,
      finishedAt: json['finishedAt'] != null
          ? DateTime.tryParse(json['finishedAt'] as String)
          : null,
      captureModeKey: json['captureModeKey'] as String?,
      captureModeFolderName: json['captureModeFolderName'] as String?,
      classificationStatus: json['classificationStatus'] as String?,
      hdrKind: json['hdrKind'] as String?,
      sourceStyles: json['sourceStyles'] as int? ?? 0,
      sourcePortrait: json['sourcePortrait'] == true,
      completedTarget: json['completedTarget'] as String?,
      family: json['family'] as String?,
      huaweiHdr: json['huaweiHdr'] as bool? ?? false,
      huaweiHasXtstyle: json['huaweiHasXtstyle'] as bool? ?? false,
      huaweiPortrait: json['huaweiPortrait'] != null
          ? Map<String, dynamic>.from(json['huaweiPortrait'] as Map)
          : null,
      motionPhoto: json['motionPhoto'] != null
          ? Map<String, dynamic>.from(json['motionPhoto'] as Map)
          : null,
      motionPhotoMode: json['motionPhotoMode'] as String? ?? 'livePhotoPair',
      appleLiveMoviePath: pathField('appleLiveMoviePath'),
      queueId: json['queueId'] as String?,
      appleLivePhotoMode: json['appleLivePhotoMode'] as String? ?? 'googleHeic',
      photoOptions: photoOptions,
      appleLivePhotoModeOverride: appleLiveOverride,
      motionPhotoModeOverride: motionOverride,
      androidMotionOverride: json['androidMotionOverride'] is Map
          ? AndroidMotionOptions.fromJson(
              Map<String, dynamic>.from(json['androidMotionOverride']),
            )
          : null,
      completedAndroidMotion: json['completedAndroidMotion'] is Map
          ? AndroidMotionReceipt.fromJson(
              Map<String, dynamic>.from(json['completedAndroidMotion']),
            )
          : null,
      admissionIssue: json['admissionIssue'] is Map
          ? PhotoAdmissionIssue.fromJson(
              Map<String, dynamic>.from(json['admissionIssue'] as Map),
            )
          : null,
      redoPending: json['redoPending'] == true,
      redoResultPath: pathField('redoResultPath'),
      redoResultUsesInput: json['redoResultUsesInput'] == true,
      completedAppleLivePhotoMode:
          json['completedAppleLivePhotoMode'] as String?,
      completedMotionPhotoMode: json['completedMotionPhotoMode'] as String?,
      completedPhotoOptions: json['completedPhotoOptions'] is Map
          ? PhotoOptions.fromJson(
              Map<String, dynamic>.from(json['completedPhotoOptions'] as Map),
            )
          : null,
      publishedOutputPaths: [
        for (final path in json['publishedOutputPaths'] as List? ?? const [])
          resolvePath(path.toString()),
      ],
      legacyOutputPaths: [
        for (final path in json['legacyOutputPaths'] as List? ?? const [])
          resolvePath(path.toString()),
      ],
    );
  }

  /// Whether this item is terminal and needs no recovery work. A policy skip
  /// is not a conversion success, but it is intentionally complete for resume
  /// purposes and must not keep an otherwise finished checkpoint alive.
  bool get isDone =>
      status == CheckpointItemStatus.converted ||
      status == CheckpointItemStatus.skippedExisting ||
      status == CheckpointItemStatus.skippedPolicy;
}

// ---------------------------------------------------------------------------
// Checkpoint (aggregate)
// ---------------------------------------------------------------------------

class Checkpoint {
  final CheckpointHeader header;
  final List<CheckpointItem> items;

  Checkpoint({required this.header, required this.items});

  /// Serialize to JSONL string (header on first line, items on subsequent lines).
  String toJsonl() {
    final buffer = StringBuffer();
    // Resuming appends queue items to an existing checkpoint, so the declared
    // count is taken from the items written here. Transfer storage cleanup
    // treats a count mismatch as a torn file and refuses to delete anything.
    buffer.writeln(jsonEncode({...header.toJson(), 'totalJobs': items.length}));
    for (final item in items) {
      buffer.writeln(jsonEncode(item.toJson()));
    }
    return buffer.toString();
  }

  /// Parse from JSONL string.
  static Checkpoint? fromJsonl(String content, {String? iosHome}) {
    final lines = content
        .split('\n')
        .where((l) => l.trim().isNotEmpty)
        .toList();
    if (lines.isEmpty) return null;

    try {
      final headerJson = jsonDecode(lines.first) as Map<String, dynamic>;
      if (headerJson['type'] != 'header') return null;
      final header = CheckpointHeader.fromJson(headerJson);

      final items = <CheckpointItem>[];
      for (int i = 1; i < lines.length; i++) {
        final itemJson = jsonDecode(lines[i]) as Map<String, dynamic>;
        if (itemJson['type'] == 'item') {
          items.add(CheckpointItem.fromJson(itemJson, iosHome: iosHome));
        }
      }

      return Checkpoint(header: header, items: items);
    } catch (_) {
      return null;
    }
  }

  /// Number of successfully completed items.
  int get completedCount => items.where((i) => i.isDone).length;

  /// Number of failed items.
  int get failedCount =>
      items.where((i) => i.status == CheckpointItemStatus.failed).length;

  /// Number of pending (not yet attempted) items.
  int get pendingCount =>
      items.where((i) => i.status == CheckpointItemStatus.pending).length;

  /// Whether all items are done with zero failures.
  bool get allSuccess => items.isNotEmpty && items.every((i) => i.isDone);

  /// Whether the checkpoint has any failures.
  bool get hasFailures => failedCount > 0;
}
