import 'dart:io';

import 'package:flutter/foundation.dart';

import '../ffi/xdremux_ffi.dart';
import '../models/app_models.dart';
import 'background_ffi.dart';

class PhotoDetailsSnapshot {
  final PhotoDetailsModel details;
  final String fileSizeMb;
  final bool fileExists;
  final String? fileError;

  const PhotoDetailsSnapshot({
    required this.details,
    required this.fileSizeMb,
    required this.fileExists,
    this.fileError,
  });
}

class PhotoDetailsService {
  /// Inspect EXIF shooting parameters and HDR GainMap properties of a photo.
  static PhotoDetailsModel inspect(String path) {
    try {
      final report = inspectReport(path);
      return PhotoDetailsModel.fromJson(report);
    } catch (e) {
      return PhotoDetailsModel(success: false, errorMessage: e.toString());
    }
  }

  /// Raw inspect used by [BackgroundFfi.run]. Throws when the native library
  /// cannot be opened so the helper can retry on the root isolate.
  static Map<String, dynamic> inspectReport(String path) {
    return XdRemuxFFI.inspectPhotoDetails(path);
  }

  @visibleForTesting
  static Future<PhotoDetailsSnapshot> Function(String path)?
  loadOverrideForTesting;

  @visibleForTesting
  static Duration debugLoadDelay = Duration.zero;

  @visibleForTesting
  static void resetForTesting() {
    loadOverrideForTesting = null;
    debugLoadDelay = Duration.zero;
  }

  /// Load file facts and metadata off the tap path. Inspect still falls back
  /// to the root isolate when a background FFI load fails.
  static Future<PhotoDetailsSnapshot> load(String path) async {
    final override = loadOverrideForTesting;
    if (override != null) {
      if (debugLoadDelay > Duration.zero) {
        await Future<void>.delayed(debugLoadDelay);
      }
      return override(path);
    }
    if (debugLoadDelay > Duration.zero) {
      await Future<void>.delayed(debugLoadDelay);
    }

    var exists = false;
    var fileSizeMb = '-';
    String? fileError;
    try {
      exists = await File(path).exists();
      if (!exists) {
        fileError = 'Input file unavailable: $path';
      } else {
        final length = await File(path).length();
        fileSizeMb = (length / (1024 * 1024)).toStringAsFixed(2);
      }
    } catch (e) {
      fileError = e.toString();
    }

    PhotoDetailsModel details;
    try {
      final report = await BackgroundFfi.run(
        () => inspectReport(path),
        label: 'inspect-photo-details',
      );
      details = PhotoDetailsModel.fromJson(report);
    } catch (e) {
      details = PhotoDetailsModel(success: false, errorMessage: e.toString());
    }
    if (fileError != null && details.success) {
      details = PhotoDetailsModel(success: false, errorMessage: fileError);
    } else if (fileError != null &&
        (details.errorMessage == null || details.errorMessage!.isEmpty)) {
      details = PhotoDetailsModel(success: false, errorMessage: fileError);
    }
    return PhotoDetailsSnapshot(
      details: details,
      fileSizeMb: fileSizeMb,
      fileExists: exists,
      fileError: fileError,
    );
  }
}
