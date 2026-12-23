import 'dart:io';
import 'dart:isolate';

import 'package:archive/archive_io.dart';
import 'package:flutter/services.dart';
import 'package:gal/gal.dart';

import '../ffi/xdremux_ffi.dart';
import '../l10n/l10n.dart';
import '../models/app_models.dart';
import 'file_action_service.dart';

/// Primary path of the result the user may act on now. While a redo is
/// pending this is the captured previous artifact; [QueueItem.outputPath] may
/// already describe the future re-planned output instead. Policy and in-place
/// skips have no separate product, so their actionable result is the input.
String resultOutputPathFor(QueueItem item) {
  if (item.hasRedoResult) return item.redoResultPath!;
  return item.actionUsesInput ? item.inputPath : item.outputPath;
}

/// Whether result actions target the original input rather than a converted
/// output, including a policy/in-place skip captured for a pending redo.
bool resultUsesInputFor(QueueItem item) =>
    item.hasRedoResult ? item.redoResultUsesInput : item.actionUsesInput;

bool _usesCompletedOutputFacts(QueueItem item) =>
    item.isSuccessful || item.hasRedoResult;

/// File actions are allowed only when the result is either the original input
/// or has explicit publication provenance. The publication list is cumulative,
/// so it proves ownership even though it may contain older generations too.
bool canUseOutputResult(QueueItem item) {
  if (resultUsesInputFor(item)) return true;
  if (item.publishedOutputPaths.isEmpty) return false;
  final published = Set<String>.of(item.publishedOutputPaths);
  final current = currentOutputFilePaths(item);
  return current.isNotEmpty &&
      current.every((path) => published.contains(path));
}

/// Gallery import reads the still and companion as separate files. Pause that
/// save while the same item is running so a Live Photo remake cannot mix an
/// old still with a newly published movie. Open/share stay available, and a
/// save that already started keeps its registered snapshot.
bool canSaveOutputToGallery(QueueItem item) =>
    canUseOutputResult(item) && item.status != QueueItemStatus.running;

/// A Live Photo is an output bundle, never just the still at outputPath.
bool hasLivePhotoOutput(QueueItem item) {
  if (resultUsesInputFor(item)) return false;
  final outputPath = resultOutputPathFor(item);
  final jpegOutput = RegExp(
    r'\.jpe?g$',
    caseSensitive: false,
  ).hasMatch(outputPath);
  final completedFacts = _usesCompletedOutputFacts(item);
  if (item.hasAppleLivePair) {
    final mode = completedFacts
        ? item.completedAppleLivePhotoMode ?? item.appleLivePhotoMode
        : item.appleLivePhotoMode;
    return mode == AppleLivePhotoMode.appleLivePhoto;
  }
  if (item.motionPhoto == null || jpegOutput) return false;
  final mode = completedFacts
      ? item.completedMotionPhotoMode ?? item.motionPhotoMode
      : item.motionPhotoMode;
  return mode == MotionPhotoMode.livePhotoPair;
}

String livePhotoMoviePath(String still) =>
    still.replaceFirst(RegExp(r'\.[^./\\]+$'), '.mov');

/// The `.pvt` Live Photo bundle directory holding [still], or null when the
/// pair sits loose in the output directory.
String? livePhotoBundleDir(String still) {
  final parent = File(still).parent.path;
  return parent.toLowerCase().endsWith('.pvt') ? parent : null;
}

/// The planned flat output path of a bundled still:
/// `<dir>/<stem>.pvt/<stem>.heic` -> `<dir>/<stem>.heic`.
String livePhotoFlatPath(String still) {
  final bundle = livePhotoBundleDir(still);
  if (bundle == null) return still;
  return '${File(bundle).parent.path}${still.substring(bundle.length)}';
}

/// Where a still planned at [flat] lands once bundled:
/// `<dir>/<stem>.heic` -> `<dir>/<stem>.pvt/<stem>.heic`.
String livePhotoBundledPath(String flat) {
  final cut = flat.lastIndexOf(RegExp(r'[/\\]')) + 1;
  final name = flat.substring(cut);
  final stem = name.replaceFirst(RegExp(r'\.[^.]+$'), '');
  final separator = cut > 0 ? flat[cut - 1] : Platform.pathSeparator;
  return '${flat.substring(0, cut)}$stem.pvt$separator$name';
}

List<String> originalTransferPaths(QueueItem item) => [
  item.inputPath,
  if (item.hasAppleLivePair) item.appleLiveMoviePath!,
];

String _withoutOutputExtension(String path) =>
    path.replaceFirst(RegExp(r'\.[^./\\]+$'), '');

/// Files produced by the item's latest successful execution, derived from the
/// completion facts rather than from the cumulative protection inventory.
///
/// [QueueItem.publishedOutputPaths] intentionally keeps earlier generations
/// so queue mates cannot overwrite them. Those historical paths are proof of
/// ownership/provenance, not necessarily part of the result the user sees
/// now: after an Apple Live Photo is redone as a Google single file, for
/// example, its old MOV must not be attached to the new JPEG again.
List<String> currentOutputFilePaths(QueueItem item) {
  if (resultUsesInputFor(item)) return [item.inputPath];
  final outputPath = resultOutputPathFor(item);
  if (outputPath.isEmpty) return const [];
  if (hasLivePhotoOutput(item)) {
    return [outputPath, livePhotoMoviePath(outputPath)];
  }
  if (item.motionPhoto != null) {
    final mode = _usesCompletedOutputFacts(item)
        ? item.completedMotionPhotoMode ?? item.motionPhotoMode
        : item.motionPhotoMode;
    if (mode == MotionPhotoMode.stillAndVideo) {
      final stem = _withoutOutputExtension(outputPath);
      return [
        outputPath,
        '$stem.motion.mp4',
        if (item.motionPhoto!.hasSeparatePrimaryVideo) '$stem.primary.mp4',
      ];
    }
  }
  return [outputPath];
}

/// Every file a converted [item] consists of: the still plus its MOV for a
/// Live Photo (the `.pvt` folder when bundled), otherwise the output and any
/// split videos from the same execution.
List<String> outputTransferPaths(QueueItem item) {
  if (!hasLivePhotoOutput(item)) return currentOutputFilePaths(item);
  final outputPath = resultOutputPathFor(item);
  final bundle = livePhotoBundleDir(outputPath);
  if (bundle != null) return [bundle];
  final movie = livePhotoMoviePath(outputPath);
  return [outputPath, if (File(movie).existsSync()) movie];
}

/// Apple share sheets send a `.pvt` directory as a package (AirDrop delivers
/// it as one Live Photo); elsewhere the share path only takes files.
bool sharesLivePhotoBundleDirectly(String operatingSystem) =>
    operatingSystem == 'ios' || operatingSystem == 'macos';

/// Zips a `.pvt` bundle into one shareable file and returns its path.
typedef LivePhotoBundleArchiver = Future<String> Function(String bundleDir);

/// Zip of [bundleDir] at deflate level 0 (HEIC/MOV are already compressed;
/// archive 4.x still labels such entries Deflate) in a fresh temp directory.
/// Entries keep the `<name>.pvt/` prefix, so unzipping on a Mac yields the
/// bundle that Photos imports as one Live Photo.
Future<String> zipLivePhotoBundle(String bundleDir) async {
  final name = Directory(
    bundleDir,
  ).uri.pathSegments.lastWhere((s) => s.isNotEmpty);
  final out = await Directory.systemTemp.createTemp('xdremux-pvt-share-');
  final zipPath = '${out.path}${Platform.pathSeparator}$name.zip';
  try {
    await Isolate.run(() async {
      final encoder = ZipFileEncoder()
        ..create(zipPath, level: ZipFileEncoder.store);
      await encoder.addDirectory(
        Directory(bundleDir),
        filter: (entity, _) =>
            entity.uri.pathSegments
                .lastWhere((s) => s.isNotEmpty)
                .startsWith('.')
            ? ZipFileOperation.skip
            : ZipFileOperation.include,
      );
      await encoder.close();
    });
    return zipPath;
  } catch (_) {
    try {
      await out.delete(recursive: true);
    } on FileSystemException {}
    rethrow;
  }
}

/// Zip one multi-file converted result for platforms whose share contract only
/// accepts a single path. Entries use their plain file names; a numeric suffix
/// disambiguates same-name files from different directories.
Future<String> zipOutputFilesForShare(List<String> paths) async {
  final firstSegments = File(
    paths.first,
  ).uri.pathSegments.where((part) => part.isNotEmpty);
  final firstName = firstSegments.isEmpty ? 'output' : firstSegments.last;
  final stem = firstName.replaceFirst(RegExp(r'\.[^.]+$'), '');
  final out = await Directory.systemTemp.createTemp('xdremux-files-share-');
  final zipPath = '${out.path}${Platform.pathSeparator}$stem-files.zip';
  final sourcePaths = List<String>.of(paths);
  try {
    await Isolate.run(() async {
      final encoder = ZipFileEncoder()
        ..create(zipPath, level: ZipFileEncoder.store);
      final used = <String>{};
      for (final path in sourcePaths) {
        final file = File(path);
        final segments = file.uri.pathSegments.where((part) => part.isNotEmpty);
        final originalName = segments.isEmpty ? 'output' : segments.last;
        var name = originalName;
        final dot = originalName.lastIndexOf('.');
        final base = dot > 0 ? originalName.substring(0, dot) : originalName;
        final extension = dot > 0 ? originalName.substring(dot) : '';
        for (var index = 2; !used.add(name); index++) {
          name = '$base-$index$extension';
        }
        await encoder.addFile(file, name);
      }
      await encoder.close();
    });
    return zipPath;
  } catch (_) {
    try {
      await out.delete(recursive: true);
    } catch (_) {}
    rethrow;
  }
}

/// Moves a verified Live Photo or Motion Photo into place together with its
/// companion, restoring any previous output if a move fails.
void publishLivePhotoOutput(
  Directory stage,
  List<(FileSystemEntity, String)> outputs, {
  bool overwriteAuthorized = true,
}) {
  final backups = <(FileSystemEntity, String)>[];
  final published = <FileSystemEntity>[];
  try {
    for (final (source, target) in outputs) {
      final type = FileSystemEntity.typeSync(target, followLinks: false);
      if (type == FileSystemEntityType.notFound) continue;
      if (!overwriteAuthorized) {
        throw FileSystemException('Overwrite was not confirmed', target);
      }
      final FileSystemEntity old;
      if (source is Directory && type == FileSystemEntityType.directory) {
        old = Directory(target);
      } else if (source is File && type == FileSystemEntityType.file) {
        old = File(target);
      } else {
        throw FileSystemException('Unexpected Live Photo output type', target);
      }
      final backup = old.renameSync(
        '${stage.path}${Platform.pathSeparator}backup-${backups.length}',
      );
      backups.add((backup, target));
    }
    for (final (source, target) in outputs) {
      published.add(source.renameSync(target));
    }
  } catch (_) {
    for (final output in published.reversed) {
      output.deleteSync(recursive: output is Directory);
    }
    for (final (backup, target) in backups.reversed) {
      backup.renameSync(target);
    }
    rethrow;
  }
}

enum GalleryExportKind { image, independentPair, livePhoto }

class GalleryExportResult {
  final GalleryExportKind kind;
  final int savedResources;
  final int expectedResources;
  final String? errorMessage;
  const GalleryExportResult(
    this.kind,
    this.savedResources,
    this.expectedResources, [
    this.errorMessage,
  ]);
  bool get success =>
      savedResources == expectedResources && errorMessage == null;
  bool get partial => savedResources > 0 && !success;

  String get message {
    if (!success) {
      final prefix = partial
          ? t(
              '仅保存了部分文件，实况未完整保存。',
              'Only some files were saved; the Live Photo export is incomplete.',
            )
          : t('保存失败。', 'Save failed.');
      return '$prefix ${errorMessage ?? ""}';
    }
    return switch (kind) {
      GalleryExportKind.image => t('已保存到相册', 'Saved to gallery'),
      GalleryExportKind.livePhoto => t(
        '已保存为 Live Photo',
        'Saved as a Live Photo',
      ),
      GalleryExportKind.independentPair => t(
        'HEIF + MOV 已保存为两个独立文件；Android 相册不会因此显示为 Apple Live Photo。传输时请一同发送原文件。',
        'HEIF + MOV saved as two separate files, not an Android Live Photo. Transfer both originals together.',
      ),
    };
  }
}

/// Small injectable platform boundary; production uses the same destination
/// for single-item, automatic and manual batch saves.
abstract interface class OutputExportDestination {
  String get operatingSystem;
  Future<bool> galleryPermission();
  Future<void> saveImage(String path, String? album);
  Future<void> saveVideo(String path, String? album);
  Future<void> saveLivePhoto(String still, String movie);
  Future<void> share(List<String> paths, {required bool originals});
}

class NativeOutputExportDestination implements OutputExportDestination {
  const NativeOutputExportDestination();
  static const _livePhotoChannel = MethodChannel('xdremux/live-photo');
  @override
  String get operatingSystem => Platform.operatingSystem;
  @override
  Future<bool> galleryPermission() async =>
      await FileActionService.hasGalleryPermission() ||
      await FileActionService.requestGalleryPermission();
  @override
  Future<void> saveImage(String path, String? album) =>
      Gal.putImage(path, album: album ?? 'XDRemux');
  @override
  Future<void> saveVideo(String path, String? album) =>
      Gal.putVideo(path, album: album ?? 'XDRemux');
  @override
  Future<void> saveLivePhoto(String still, String movie) async {
    final ok = await _livePhotoChannel.invokeMethod<bool>('saveLivePhoto', {
      'stillPath': still,
      'videoPath': movie,
    });
    if (ok != true) {
      throw StateError(
        t(
          '系统未确认 Live Photo 保存成功',
          'Photos did not confirm the Live Photo save',
        ),
      );
    }
  }

  @override
  Future<void> share(List<String> paths, {required bool originals}) =>
      FileActionService.shareFiles(paths, asOriginalFiles: originals);
}

typedef LivePhotoValidator = Future<bool> Function(String still, String movie);

/// Validates a whole `.pvt` directory bundle (metadata.plist XML v1 + layout +
/// pair content identifiers). Shared with share, gallery save and export UI.
typedef LivePhotoBundleValidator = Future<bool> Function(String bundleDir);

class GalleryExportBatchResult {
  final List<GalleryExportResult> results;
  GalleryExportBatchResult(List<GalleryExportResult> results)
    : results = List.unmodifiable(results);
  int get saved => results.where((r) => r.success).length;
  int get failed => results.length - saved;
  int get partial => results.where((r) => r.partial).length;
  String get message {
    final summary = t(
      '$saved 项完整保存，$failed 项未完整保存',
      '$saved items fully saved, $failed incomplete',
    );
    final detail = partial > 0
        ? t('（其中 $partial 项仅保存部分文件）', ' ($partial partially saved)')
        : '';
    final separate =
        results.any((r) => r.kind == GalleryExportKind.independentPair)
        ? t(
            '；配对项在 Android 相册中是 HEIF + MOV 两个独立文件。',
            '; Android pairs are separate HEIF + MOV files.',
          )
        : '';
    final firstError = results
        .where((r) => !r.success)
        .firstOrNull
        ?.errorMessage;
    return '$summary$detail$separate${firstError == null ? "" : "\n$firstError"}';
  }
}

class OutputExportService {
  final OutputExportDestination destination;
  final LivePhotoValidator _validatePair;
  final LivePhotoBundleValidator _validateBundle;
  final LivePhotoBundleArchiver _archiveBundle;

  OutputExportService({
    this.destination = const NativeOutputExportDestination(),
    LivePhotoValidator? validatePair,
    LivePhotoBundleValidator? validateBundle,
    LivePhotoBundleArchiver? archiveBundle,
  }) : _validatePair = validatePair ?? _nativeValidate,
       _validateBundle = validateBundle ?? validateLivePhotoBundleInIsolate,
       _archiveBundle = archiveBundle ?? zipLivePhotoBundle;

  static Future<bool> _nativeValidate(String still, String movie) =>
      Isolate.run(() => XdRemuxFFI.livePhotoPairValid(still, movie));

  Future<List<String>> filesFor(QueueItem item) async {
    if (!item.isSuccessful && !item.hasRedoResult) {
      throw StateError(
        t('此项尚未成功转换', 'This item has not converted successfully'),
      );
    }
    final still = resultUsesInputFor(item)
        ? item.inputPath
        : resultOutputPathFor(item);
    final paired = hasLivePhotoOutput(item);
    final List<String> paths;
    paths = paired
        ? [still, livePhotoMoviePath(still)]
        : currentOutputFilePaths(item);
    if (!resultUsesInputFor(item) && item.publishedOutputPaths.isNotEmpty) {
      // Publication history is cumulative so older generations stay
      // protected. The current inventory must nevertheless be contained in
      // it; otherwise ownership is uncertain and exporting could pick up a
      // foreign same-name file. This applies to Live Photo movies as well as
      // split Motion Photo videos.
      final published = Set<String>.of(item.publishedOutputPaths);
      if (paths.any((path) => !published.contains(path))) {
        throw StateError(
          t(
            '上次成品发布记录无效，请重新转换。',
            'The previous publication record is invalid; convert again.',
          ),
        );
      }
    }
    // Validate the complete bundle before any gallery write or share action.
    for (final path in paths) {
      final file = File(path);
      if (!await file.exists() || await file.length() == 0) {
        throw StateError(
          t(
            '输出文件缺失或为空：$path；请重新转换。',
            'Missing or empty output: $path; convert again.',
          ),
        );
      }
    }
    final bundle = paired ? livePhotoBundleDir(still) : null;
    if (bundle != null) {
      // The native check includes the pair IDs and counts all media members.
      // Another export can see different files in the same directory.
      if (!await _validateBundle(bundle)) {
        throw StateError(
          t(
            '.pvt 包缺少有效 metadata.plist 或整包校验未通过，请重新转换。',
            'The .pvt bundle lacks a valid metadata.plist or failed validation; convert again.',
          ),
        );
      }
    } else if (paired && !await _validatePair(paths[0], paths[1])) {
      throw StateError(
        t(
          'HEIF 与 MOV 配对校验失败，请重新转换；不会只导出静图。',
          'HEIF/MOV pair verification failed; convert again. No still-only fallback.',
        ),
      );
    }
    return paths;
  }

  Future<GalleryExportResult> save(QueueItem item, {String? album}) async {
    final paired = hasLivePhotoOutput(item);
    final iosPair = paired && destination.operatingSystem == 'ios';
    final kind = iosPair
        ? GalleryExportKind.livePhoto
        : paired
        ? GalleryExportKind.independentPair
        : GalleryExportKind.image;
    var expected = paired ? 2 : 1;
    var saved = 0;
    try {
      final paths = await filesFor(item);
      expected = paired ? 2 : paths.length;
      if (iosPair) {
        // PhotoKit requests add-only permission itself and writes both
        // resources in one transaction. Never call Gal.putImage afterwards.
        await destination.saveLivePhoto(paths[0], paths[1]);
        saved = 2;
      } else {
        if (!['android', 'ios'].contains(destination.operatingSystem)) {
          throw UnsupportedError(
            t(
              '此平台请使用文件分享导出原件',
              'Use file sharing to export originals on this platform',
            ),
          );
        }
        if (!await destination.galleryPermission()) {
          throw StateError(t('未获得相册写入权限', 'Gallery write permission denied'));
        }
        if (paired) {
          await destination.saveImage(paths[0], album);
          saved = 1;
          await destination.saveVideo(paths[1], album);
          saved = 2;
        } else {
          for (final path in paths) {
            if (RegExp(r'\.(mp4|mov)$', caseSensitive: false).hasMatch(path)) {
              await destination.saveVideo(path, album);
            } else {
              await destination.saveImage(path, album);
            }
            saved++;
          }
        }
      }
      return GalleryExportResult(kind, saved, expected);
    } catch (e) {
      // Android MediaStore has no cross-image/video transaction in gal. Keep
      // any saved original and report partial failure; never delete user media.
      return GalleryExportResult(kind, saved, expected, e.toString());
    }
  }

  Future<void> share(QueueItem item) async {
    final paths = await filesFor(item);
    final bundle = hasLivePhotoOutput(item)
        ? livePhotoBundleDir(paths.first)
        : null;
    if (bundle != null) {
      // Android/Windows/Linux/OHOS share sheets cannot send a directory; zip
      // the bundle there so the HEIF + MOV pair stays together.
      final shared = sharesLivePhotoBundleDirectly(destination.operatingSystem)
          ? bundle
          : await _archiveBundle(bundle);
      await destination.share([shared], originals: true);
      return;
    }
    // OpenHarmony's share channel accepts exactly one file. Package split
    // results instead of surfacing a platform error after the sheet action.
    // Native share copies that ZIP into its own cache before returning, so
    // the Dart temp directory can be removed after success or failure.
    Directory? shareScratch;
    try {
      final List<String> sharedPaths;
      if (destination.operatingSystem == 'ohos' && paths.length > 1) {
        final zipPath = await zipOutputFilesForShare(paths);
        shareScratch = File(zipPath).parent;
        sharedPaths = [zipPath];
      } else {
        sharedPaths = paths;
      }
      // Do not swallow missing MOV / platform / presentation errors, and do not
      // call a displayed share sheet a completed transfer.
      await destination.share(sharedPaths, originals: hasLivePhotoOutput(item));
    } finally {
      final scratch = shareScratch;
      if (scratch != null) {
        try {
          await scratch.delete(recursive: true);
        } catch (_) {}
      }
    }
  }

  Future<GalleryExportBatchResult> saveBatch(
    Iterable<QueueItem> items, {
    String? Function(QueueItem)? albumFor,
  }) async {
    final results = <GalleryExportResult>[];
    for (final item in items.toList()) {
      results.add(await save(item, album: albumFor?.call(item)));
    }
    return GalleryExportBatchResult(results);
  }
}

/// Validate a whole `.pvt` bundle off the UI isolate. Shared with the transfer
/// page so batch `.pvt` selection never reads the still/MOV on the platform
/// thread.
Future<bool> validateLivePhotoBundleInIsolate(String bundleDir) =>
    Isolate.run(() => XdRemuxFFI.livePhotoBundleValid(bundleDir));
