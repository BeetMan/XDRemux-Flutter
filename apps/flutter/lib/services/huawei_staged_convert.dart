import 'dart:io';

typedef HuaweiPortraitRemuxFn = Map<String, dynamic> Function(
  String inputPath,
  String stagedPath,
);
typedef HuaweiVerifyPortraitFn = bool Function(String stagedPath);
typedef HuaweiAttachStyleLayersFn = Map<String, dynamic> Function(
  String inputPath,
  String outputPath,
  int grainSeed,
  int styleFlags,
);

class HuaweiStageMessages {
  const HuaweiStageMessages({
    this.portraitVerifyFailed = 'Huawei portrait output verification failed',
    this.portraitAttachFailedPrefix = 'Huawei portrait styles attach failed',
    this.portraitLostAfterStyles = 'Portrait data was lost while attaching styles',
    this.portraitConvertFailed = 'Huawei portrait conversion failed',
    this.hdrStylesFailedPrefix = 'Huawei HDR styles attach failed',
    this.hdrExtractFailedPrefix = 'Huawei still extraction failed',
  });

  final String portraitVerifyFailed;
  final String portraitAttachFailedPrefix;
  final String portraitLostAfterStyles;
  final String portraitConvertFailed;
  final String hdrStylesFailedPrefix;
  final String hdrExtractFailedPrefix;
}

String _hiddenSiblingPath(String outputPath, String tag) {
  final outFile = File(outputPath);
  final parent = outFile.parent;
  if (!parent.existsSync()) {
    parent.createSync(recursive: true);
  }
  final parts = outputPath.split(RegExp(r'[/\\]')).where((s) => s.isNotEmpty).toList();
  final baseName = parts.isNotEmpty ? parts.last : 'output.heic';
  final unique = '${pid}_${DateTime.now().microsecondsSinceEpoch}';
  return '${parent.path}${Platform.pathSeparator}.xdremux_${tag}_${unique}_$baseName';
}

Future<void> _deleteIfExists(String path) async {
  try {
    final f = File(path);
    if (f.existsSync()) {
      await f.delete();
    }
  } catch (_) {}
}

/// Atomically replaces [outputPath] with [stagedPath], rolling back an existing
/// target from a sibling backup if the final move fails.
Future<void> commitStagedFile(String stagedPath, String outputPath) async {
  final outFile = File(outputPath);
  final parent = outFile.parent;
  if (!parent.existsSync()) {
    parent.createSync(recursive: true);
  }
  final stagedFile = File(stagedPath);
  if (!stagedFile.existsSync()) {
    throw FileSystemException('staged output missing before commit', stagedPath);
  }
  if (!outFile.existsSync()) {
    await stagedFile.rename(outputPath);
    return;
  }
  final backupPath = _hiddenSiblingPath(outputPath, 'backup');
  final backupFile = File(backupPath);
  await outFile.rename(backupPath);
  try {
    await stagedFile.rename(outputPath);
  } catch (_) {
    if (backupFile.existsSync() && !outFile.existsSync()) {
      try {
        await backupFile.rename(outputPath);
      } catch (_) {}
    }
    rethrow;
  }
  await _deleteIfExists(backupPath);
}

/// Runs Huawei portrait remux + verification + optional Styles attachment in a
/// hidden staging file and returns the staged path for root-isolate commit.
Future<Map<String, dynamic>> convertHuaweiPortraitStaged({
  required String inputPath,
  required String outputPath,
  required int grainSeed,
  required int styleFlags,
  required HuaweiPortraitRemuxFn remuxPortrait,
  required HuaweiVerifyPortraitFn verifyPortrait,
  required HuaweiAttachStyleLayersFn attachStyleLayers,
  HuaweiStageMessages messages = const HuaweiStageMessages(),
}) async {
  final stagedPath = _hiddenSiblingPath(outputPath, 'stage');
  var keepStaged = false;
  try {
    final report = remuxPortrait(inputPath, stagedPath);
    if (report['success'] != true) {
      return <String, dynamic>{
        'success': false,
        'outputValid': false,
        'errorMessage': report['error'] ?? messages.portraitConvertFailed,
      };
    }
    if (!verifyPortrait(stagedPath)) {
      return <String, dynamic>{
        'success': false,
        'outputValid': false,
        'errorMessage': messages.portraitVerifyFailed,
      };
    }
    if (styleFlags != 0) {
      final attached = attachStyleLayers(
        stagedPath,
        stagedPath,
        grainSeed,
        styleFlags,
      );
      if (attached['status'] == 'error') {
        return <String, dynamic>{
          'success': false,
          'outputValid': false,
          'errorMessage':
              '${messages.portraitAttachFailedPrefix}: ${attached['message'] ?? ''}',
        };
      }
      if (!verifyPortrait(stagedPath)) {
        return <String, dynamic>{
          'success': false,
          'outputValid': false,
          'errorMessage': messages.portraitLostAfterStyles,
        };
      }
    }
    keepStaged = true;
    return <String, dynamic>{
      'success': true,
      'outputValid': true,
      'stagedPath': stagedPath,
    };
  } catch (e) {
    return <String, dynamic>{
      'success': false,
      'outputValid': false,
      'errorMessage': '${messages.portraitConvertFailed}: $e',
    };
  } finally {
    if (!keepStaged) {
      await _deleteIfExists(stagedPath);
    }
  }
}

/// Runs Huawei HDR still extraction/copy + optional Styles attachment in a
/// hidden staging file and returns the staged path for root-isolate commit.
///
/// Only container-layout incompatibility (`stage == 'styles2'`) returns
/// `{'fallback': true}` so Styles 3 inference/readback failures report explicit
/// failure without silently falling back or clobbering `outputPath`.
Future<Map<String, dynamic>> convertHuaweiHdrStaged({
  required String inputPath,
  required String outputPath,
  required int stillBytes,
  required int grainSeed,
  required int styleFlags,
  required HuaweiAttachStyleLayersFn attachStyleLayers,
  HuaweiStageMessages messages = const HuaweiStageMessages(),
}) async {
  final stagedPath = _hiddenSiblingPath(outputPath, 'stage');
  var keepStaged = false;
  try {
    final inFile = File(inputPath);
    final stagedFile = File(stagedPath);
    if (stillBytes > 0 && stillBytes < inFile.lengthSync()) {
      final raf = await inFile.open(mode: FileMode.read);
      try {
        final bytes = await raf.read(stillBytes);
        await stagedFile.writeAsBytes(bytes, flush: true);
      } finally {
        await raf.close();
      }
    } else {
      await inFile.copy(stagedPath);
    }

    if (styleFlags != 0) {
      final attached = attachStyleLayers(
        stagedPath,
        stagedPath,
        grainSeed,
        styleFlags,
      );
      if (attached['status'] == 'error') {
        final stage = attached['stage'];
        if (stage == 'styles2') {
          return <String, dynamic>{'fallback': true};
        }
        return <String, dynamic>{
          'success': false,
          'outputValid': false,
          'errorMessage':
              '${messages.hdrStylesFailedPrefix}: ${attached['message'] ?? ''}',
        };
      }
      final added = attached['added'];
      final alreadyComplete = attached['status'] == 'already-complete';
      final grafted = alreadyComplete ||
          (added is List &&
              (added.contains('styles-native') ||
                  (!added.contains('styles') &&
                      !added.contains('maker-note-skipped') &&
                      (added.contains('texture') ||
                          added.contains('mattes') ||
                          added.contains('mattes-person')))));
      if (!grafted) {
        return <String, dynamic>{'fallback': true};
      }
    }

    keepStaged = true;
    return <String, dynamic>{
      'success': true,
      'outputValid': true,
      'stagedPath': stagedPath,
    };
  } catch (e) {
    return <String, dynamic>{
      'success': false,
      'outputValid': false,
      'errorMessage': '${messages.hdrExtractFailedPrefix}: $e',
    };
  } finally {
    if (!keepStaged) {
      await _deleteIfExists(stagedPath);
    }
  }
}

/// Finalizes a Huawei staged worker result on the root isolate after checking
/// cancellation, ensuring cancelled runs discard any staged output without
/// touching [outputPath].
Future<Map<String, dynamic>> finalizeHuaweiStagedResult({
  required Map<String, dynamic> workerResult,
  required String outputPath,
  required bool cancelled,
  String cancelledMessage = 'Cancelled',
}) async {
  final stagedPath = workerResult['stagedPath'] as String?;
  try {
    if (cancelled) {
      return <String, dynamic>{
        'success': false,
        'outputValid': false,
        'cancelled': true,
        'errorMessage': cancelledMessage,
      };
    }
    if (workerResult['fallback'] == true) {
      return Map<String, dynamic>.from(workerResult);
    }
    if (workerResult['success'] != true ||
        stagedPath == null ||
        stagedPath.isEmpty) {
      return Map<String, dynamic>.from(workerResult);
    }
    try {
      await commitStagedFile(stagedPath, outputPath);
    } catch (e) {
      return <String, dynamic>{
        'success': false,
        'outputValid': false,
        'errorMessage': e.toString(),
      };
    }
    final committed = Map<String, dynamic>.from(workerResult)
      ..remove('stagedPath');
    committed['outputValid'] = true;
    return committed;
  } finally {
    if (stagedPath != null && stagedPath.isNotEmpty) {
      await _deleteIfExists(stagedPath);
    }
  }
}
