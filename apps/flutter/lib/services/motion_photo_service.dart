import 'dart:io';
import 'dart:isolate';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

import '../ffi/xdremux_ffi.dart';
import 'background_ffi.dart';
import '../models/app_models.dart';

/// Thin async wrapper over the Rust Motion Photo FFI.
///
/// Detection is best-effort: malformed inputs and unsupported files resolve
/// to null (treated as ordinary photos) so a broken file never blocks the
/// main conversion flow.
class MotionPhotoService {
  MotionPhotoService._();

  /// Compose off the UI thread in an isolated staging directory. Never let
  /// the FFI's source-based filenames overwrite the original in its folder.
  ///
  /// With [bundle], the pair goes into `<dir>/<stem>.pvt/` (Apple's Live Photo
  /// bundle) instead of next to [outputPath], and the loose converted still at
  /// [outputPath] is removed. Returns the still path of the finished pair.
  static Future<String> composeLivePhoto(
    String inputPath,
    String outputPath, {
    bool bundle = false,
    String? publishOutputPath,
  }) async {
    final publishStillPath = publishOutputPath ?? outputPath;
    final movTarget = publishStillPath.replaceAll(RegExp(r'\.[^.]+$'), '.mov');
    for (final target in [publishStillPath, movTarget]) {
      if (File(inputPath).absolute.path == File(target).absolute.path ||
          (File(target).existsSync() &&
              FileSystemEntity.identicalSync(inputPath, target))) {
        throw StateError('Live Photo output must not overwrite the source');
      }
    }
    final temp = await getTemporaryDirectory();
    // On macOS this is ~/Library/Caches/<bundle id>, which need not exist
    // (nothing else may have created it yet, or caches were cleared), and
    // createTemp does not create missing parents.
    await temp.create(recursive: true);
    final staging = await temp.createTemp('xdremux-live-');
    try {
      final report = await Isolate.run(
        () => XdRemuxFFI.makeLivePhoto(inputPath, outputPath, staging.path),
      );
      if (report['success'] != true) {
        throw StateError(
          '${report['errorMessage'] ?? 'Live Photo compose failed'}',
        );
      }
      final still = report['stillPath'] as String?;
      final movie = report['videoPath'] as String?;
      // Rust checked the pair before writing it and read both files back
      // before reporting success, so there is nothing left to validate here.
      if (still == null ||
          movie == null ||
          !File(still).existsSync() ||
          !File(movie).existsSync()) {
        throw StateError('Live Photo pair is missing');
      }
      if (bundle) {
        final bundlePath = publishStillPath.replaceAll(RegExp(r'\.[^.]+$'), '.pvt');
        // Rust re-checks the pair, swaps the bundle in and reads it back; if
        // that check fails it restores the previous bundle. A retry replaces
        // the previous bundle of the same name.
        final report = await Isolate.run(
          () => XdRemuxFFI.makeLivePhotoBundle(still, movie, bundlePath),
        );
        final bundledStill = report['stillPath'] as String?;
        if (report['success'] != true || bundledStill == null) {
          throw StateError(
            '${report['errorMessage'] ?? 'Live Photo bundle failed'}',
          );
        }
        // The converted still now lives inside the bundle (with the pairing
        // MakerNote); drop the unpaired intermediate copy. The bundle is
        // already published, so failing to delete must not fail the item.
        try {
          if (File(outputPath).existsSync()) await File(outputPath).delete();
        } catch (e) {
          debugPrint('[XDRemux][motion] could not remove $outputPath: $e');
        }
        return bundledStill;
      }
      // Rust copies the pair over the converted still and its sibling MOV,
      // reads both back and checks them before reporting success; on failure
      // it removes what it wrote and puts the converted still back. A retry
      // replaces the sibling MOV, rather than creating a numbered file that
      // checkpoint restoration would not be able to locate.
      final published = await Isolate.run(
        () => XdRemuxFFI.publishLivePhotoPair(
          still,
          movie,
          publishStillPath,
          movTarget,
          replace: true,
        ),
      );
      if (published['success'] != true) {
        throw StateError(
          '${published['errorMessage'] ?? 'Live Photo publication failed'}',
        );
      }
      return publishStillPath;
    } finally {
      // Published or not, a leftover staging directory only wastes space in
      // the temporary folder; it must not change the item's result.
      try {
        await staging.delete(recursive: true);
      } catch (e) {
        debugPrint('[XDRemux][motion] could not remove ${staging.path}: $e');
      }
    }
  }

  /// The flat Live Photo MOV next to [outputPath] when it pairs with the
  /// still there, else null. Converting the item again replaces that still,
  /// so its MOV would stay behind unpaired. A MOV that does not pair with the
  /// still is not this item's to delete.
  static Future<String?> pairedMovieOf(String outputPath) async {
    final movie = outputPath.replaceAll(RegExp(r'\.[^.]+$'), '.mov');
    if (movie == outputPath ||
        !File(outputPath).existsSync() ||
        !File(movie).existsSync()) {
      return null;
    }
    final paired = await Isolate.run(
      () => XdRemuxFFI.livePhotoPairValid(outputPath, movie),
    );
    return paired ? movie : null;
  }

  /// Inspect [path] and return a summary when it is a Motion Photo.
  static Future<MotionPhotoSummary?> inspect(String path) async {
    try {
      final report = await BackgroundFfi.run(
        () => XdRemuxFFI.motionPhotoInspect(path),
        label: 'motion-inspect',
      );
      return summaryFromReport(report);
    } catch (e) {
      debugPrint('[XDRemux][motion] inspect failed for $path: $e');
      return null;
    }
  }

  /// Summary of a raw `xdremux_motion_photo_inspect` report, or null when the
  /// file is not a Motion Photo. Throws on a malformed report.
  static MotionPhotoSummary? summaryFromReport(Map<String, dynamic> report) {
    if (report['isMotionPhoto'] != true) return null;
    final stillStart = (report['stillStart'] as num?)?.toInt() ?? 0;
    final stillEnd = (report['stillEnd'] as num?)?.toInt() ?? 0;
    final videoStart = (report['videoStart'] as num?)?.toInt() ?? 0;
    final videoEnd = (report['videoEnd'] as num?)?.toInt() ?? 0;
    final meta = report['oppoMetadata'];
    final streams = report['isDualStream'] == true
        ? 2
        : (meta is Map ? (meta['streamCount'] as num?)?.toInt() ?? 1 : 1);
    return MotionPhotoSummary(
      kind: report['sourceKind'] as String? ?? 'unknown',
      stillBytes: stillEnd - stillStart,
      videoBytes: videoEnd - videoStart,
      streamCount: streams,
      videoWidth: (report['videoWidth'] as num?)?.toInt(),
      videoHeight: (report['videoHeight'] as num?)?.toInt(),
      durationMs: (report['durationMs'] as num?)?.toInt(),
      fps: (report['fps'] as num?)?.toDouble(),
      frameCount: (report['frameCount'] as num?)?.toInt(),
      videoCodec: report['videoCodec'] as String?,
      hasAudio: report['hasAudio'] as bool? ?? false,
      audioCodec: report['audioCodec'] as String?,
      audioChannels: (report['audioChannels'] as num?)?.toInt(),
      audioSampleRate: (report['audioSampleRate'] as num?)?.toInt(),
      audioDurationMs: (report['audioDurationMs'] as num?)?.toInt(),
      presentationTimestampUs: (report['presentationTimestampUs'] as num?)
          ?.toInt(),
      presentationSource: report['presentationSource'] as String?,
      primaryBytes: (report['primaryBytes'] as num?)?.toInt(),
      secondaryBytes: (report['secondaryBytes'] as num?)?.toInt(),
      secondaryWidth: (report['secondaryWidth'] as num?)?.toInt(),
      secondaryHeight: (report['secondaryHeight'] as num?)?.toInt(),
      secondaryFps: (report['secondaryFps'] as num?)?.toDouble(),
    );
  }

  /// Export the video stream(s) of a Motion Photo next to [outputPath].
  ///
  /// Writes `<output stem>.motion.mp4` (full video range) and, for OPPO
  /// dual-stream files, `<output stem>.primary.mp4` (high-quality stream).
  /// Returns the written file names. Throws on failure; the caller decides
  /// whether to surface the error or degrade silently.
  ///
  /// [overwriteAuthorized] must carry the round's frozen overwrite verdict:
  /// without it, a target that appears after the preflight check — while
  /// the still is still converting — is never silently replaced; the export
  /// fails instead so the user can re-confirm against the new state.
  static Future<List<String>> exportVideos(
    String inputPath,
    String outputPath, {
    bool overwriteAuthorized = false,
  }) async {
    final temp = await getTemporaryDirectory();
    final splitDir = Directory(
      '${temp.path}${Platform.pathSeparator}motion_split_'
      '${DateTime.now().microsecondsSinceEpoch}',
    );
    try {
      final report = XdRemuxFFI.motionPhotoSplit(inputPath, splitDir.path);
      if (report['success'] != true) {
        throw report['errorMessage'] ?? 'split failed';
      }
      final outFile = File(outputPath);
      final stem = outFile.uri.pathSegments.last.replaceAll(
        RegExp(r'\.[^.]+$'),
        '',
      );
      final written = <String>[];
      final candidates = <String, String>{
        'videoPath': '$stem.motion.mp4',
        'primaryVideoPath': '$stem.primary.mp4',
      };
      for (final entry in candidates.entries) {
        final src = report[entry.key] as String?;
        if (src == null || src.isEmpty) continue;
        final srcFile = File(src);
        // The split offered this stream, so it is part of the requested
        // product: failing to write it — missing extraction output or a
        // copy error — is an export failure, not a skippable condition.
        if (!srcFile.existsSync()) {
          throw StateError(
            'split output missing for ${entry.value}',
          );
        }
        final destDir = outFile.parent.path;
        final desired = entry.value;
        // The artifact inventory preflight confirms against already accounts
        // for these exact paths: overwrite authorization covers them, so the
        // export writes the canonical names instead of multiplying numbered
        // copies on every retry.
        final target = '$destDir${Platform.pathSeparator}$desired';
        if (!overwriteAuthorized &&
            FileSystemEntity.typeSync(target, followLinks: false) !=
                FileSystemEntityType.notFound) {
          throw StateError(
            'output appeared during conversion and overwrite was not confirmed: $desired',
          );
        }
        await srcFile.copy(target);
        written.add(target);
      }
      return written;
    } finally {
      if (splitDir.existsSync()) {
        try {
          splitDir.deleteSync(recursive: true);
        } catch (_) {}
      }
    }
  }

  /// Extract the still image of a Motion Photo to a temporary file and
  /// return its path. Used by the Apple/OPPO workflow where the donor must
  /// be the still image (watermark graph, EXIF and ProXDR metadata all live
  /// in the still byte range).
  static Future<String> extractStillToTemp(String inputPath) async {
    final temp = await getTemporaryDirectory();
    final dir = Directory('${temp.path}${Platform.pathSeparator}motion_still');
    await dir.create(recursive: true);
    final report = XdRemuxFFI.motionPhotoSplit(inputPath, dir.path);
    if (report['success'] != true) {
      throw report['errorMessage'] ?? 'split failed';
    }
    final still = report['stillPath'] as String?;
    if (still == null || !File(still).existsSync()) {
      throw 'still extraction produced no file';
    }
    return still;
  }
}
