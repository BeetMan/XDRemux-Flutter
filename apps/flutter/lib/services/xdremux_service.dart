import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../ffi/xdremux_ffi.dart';
import '../platform_x.dart';
import '../models/app_models.dart';
import '../l10n/l10n.dart';
import 'conversion_backend.dart';

/// Higher-level service that wraps raw FFI calls and manages settings.
class XdRemuxService {
  XdRemuxService._();

  static const MethodChannel _backendChannel = MethodChannel(
    'xdremux/swift-backend',
  );
  static final Map<ConversionBackend, ConversionBackendAdapter> _backends = {
    ConversionBackend.rust: RustConversionBackend(),
    ConversionBackend.swift: SwiftConversionBackend(),
  };
  static final Set<String> _cancelledRequests = <String>{};

  // -----------------------------------------------------------------------
  // Backend capabilities and common conversion contract
  // -----------------------------------------------------------------------

  static Future<BackendCapabilities> getBackendCapabilities() async {
    final defaults = BackendCapabilities.forCurrentPlatform();
    if (!defaults.swiftVisible) return defaults;

    try {
      final raw = await _backendChannel.invokeMethod<Object?>(
        'getCapabilities',
      );
      if (raw is! Map) return defaults;
      final map = raw.map((key, value) => MapEntry(key.toString(), value));
      return defaults.copyWith(
        swiftAvailable: map['swiftAvailable'] == true,
        swiftStandardHdr: map['swiftStandardHdr'] == true,
        swiftAppleFeatures: map['swiftAppleFeatures'] == true,
        swiftPhotographicStyles: map['swiftPhotographicStyles'] == true,
        swiftPortrait: map['swiftPortrait'] == true,
        swiftPortraitResearch: map['swiftPortraitResearch'] == true,
        swiftUnavailableReason:
            map['swiftUnavailableReason'] as String? ??
            defaults.swiftUnavailableReason,
        swiftAppleFeaturesUnavailableReason:
            map['swiftAppleFeaturesUnavailableReason'] as String? ??
            defaults.swiftAppleFeaturesUnavailableReason,
      );
    } on MissingPluginException {
      return defaults;
    } on PlatformException {
      return defaults;
    } catch (_) {
      return defaults;
    }
  }

  /// Read-only probe for OPPO rear Portrait depth variants on every platform.
  /// The Rust core owns the parser so picker, drag/drop, and share intake all
  /// receive the same `rear.depth` eligibility result.
  static Future<Map<String, dynamic>> diagnosePortrait(String inputPath) async {
    try {
      return await Isolate.run(() => XdRemuxFFI.diagnosePortrait(inputPath));
    } catch (error) {
      // Keep a native fallback for older Apple bundles while the new Rust FFI
      // symbol is rolling out. New builds always use the portable Rust path.
      if (!Platform.isMacOS && !Platform.isIOS) {
        return <String, dynamic>{
          'schema': 'xdremux-portrait-depth-diagnostic-v1',
          'available': false,
          'safeToTransform': false,
          'classification': 'diagnostic-error',
          'error': error.toString(),
        };
      }
      try {
        final raw = await _backendChannel.invokeMethod<Object?>(
          'diagnosePortrait',
          <String, Object?>{'inputPath': inputPath},
        );
        if (raw is Map) {
          return raw.map((key, value) => MapEntry(key.toString(), value));
        }
      } on MissingPluginException {
        // Fall through to a structured error below.
      } on PlatformException catch (nativeError) {
        return <String, dynamic>{
          'schema': 'xdremux-portrait-depth-diagnostic-v1',
          'available': false,
          'safeToTransform': false,
          'classification': 'native-diagnostic-error',
          'error': nativeError.message ?? nativeError.code,
        };
      }
      return <String, dynamic>{
        'schema': 'xdremux-portrait-depth-diagnostic-v1',
        'available': false,
        'safeToTransform': false,
        'classification': 'native-bridge-unavailable',
        'error': error.toString(),
      };
    }
  }

  /// Runs the macOS-only, explicitly experimental Portrait research module.
  /// It generates Apple Portrait candidates and never performs OPPO writeback
  /// or output-mode conversion.
  static Future<Map<String, dynamic>> researchPortrait({
    required List<String> inputPaths,
    required String outputDirectory,
    List<String> variants = const <String>[
      'p20',
      'p50',
      'p80',
      'uniform:0.005',
    ],
  }) async {
    if (!Platform.isMacOS && !Platform.isIOS) {
      return <String, dynamic>{
        'schema': 'xdremux-portrait-calibration-research-v1',
        'researchOnly': true,
        'safeToTransform': false,
        'error': t(
          'Apple 人像模式研究仅支持 macOS/iOS。',
          'Apple Portrait research is only supported on macOS/iOS.',
        ),
      };
    }
    try {
      final raw = await _backendChannel
          .invokeMethod<Object?>('researchPortrait', <String, Object?>{
            'inputPaths': inputPaths,
            'outputDirectory': outputDirectory,
            'variants': variants,
          });
      if (raw is! Map) {
        return <String, dynamic>{
          'schema': 'xdremux-portrait-calibration-research-v1',
          'researchOnly': true,
          'safeToTransform': false,
          'error': t(
            'Apple 人像模式研究报告无效',
            'Invalid Apple Portrait research report',
          ),
        };
      }
      return raw.map((key, value) => MapEntry(key.toString(), value));
    } on MissingPluginException {
      return <String, dynamic>{
        'schema': 'xdremux-portrait-calibration-research-v1',
        'researchOnly': true,
        'safeToTransform': false,
        'error': t(
          'macOS Apple 人像模式研究桥接不可用。',
          'macOS Apple Portrait research bridge unavailable.',
        ),
      };
    } on PlatformException catch (error) {
      return <String, dynamic>{
        'schema': 'xdremux-portrait-calibration-research-v1',
        'researchOnly': true,
        'safeToTransform': false,
        'error': error.message ?? error.code,
      };
    }
  }

  static Future<BackendConversionResult> convertWithBackend(
    ConversionRequest request,
  ) async {
    final capabilities = await getBackendCapabilities();
    if (request.applePhotographicStyles || request.applePortrait) {
      if (request.applePhotographicStyles &&
          request.backend == ConversionBackend.swift &&
          !capabilities.swiftPhotographicStyles) {
        return BackendConversionResult.failure(
          request.backend,
          capabilities.swiftAppleFeaturesUnavailableReason.isEmpty
              ? t(
                  'Apple 照片摄影风格当前未通过能力验证。',
                  'Apple Photographic Styles did not pass the capability check.',
                )
              : capabilities.swiftAppleFeaturesUnavailableReason,
        );
      }
      if (request.applePortrait &&
          request.backend == ConversionBackend.swift &&
          !capabilities.swiftPortrait) {
        return BackendConversionResult.failure(
          request.backend,
          capabilities.swiftAppleFeaturesUnavailableReason.isEmpty
              ? t(
                  'Apple 人像模式当前未通过能力验证。',
                  'Apple Portrait did not pass the capability check.',
                )
              : capabilities.swiftAppleFeaturesUnavailableReason,
        );
      }
    }
    if (!capabilities.isAvailable(request.backend)) {
      return BackendConversionResult.failure(
        request.backend,
        capabilities.statusFor(request.backend),
      );
    }
    return _backends[request.backend]!.convert(request);
  }

  static BackendProgress readProgress(ConversionRequest request) {
    return _backends[request.backend]!.readProgress(request);
  }

  static Future<bool> verifyOutputForBackend(
    ConversionBackend backend,
    String path, {
    OutputContainer outputContainer = OutputContainer.heic,
    bool applePhotographicStyles = false,
    bool applePhotographicStyles3 = false,
    bool applePortrait = false,
  }) {
    return _backends[backend]!.verifyOutput(
      path,
      outputContainer: outputContainer,
      applePhotographicStyles: applePhotographicStyles,
      applePhotographicStyles3: applePhotographicStyles3,
      applePortrait: applePortrait,
    );
  }

  /// Request cancellation for a backend request. Rust cannot interrupt an
  /// in-flight FFI call yet, so the coordinator guarantees only that its
  /// eventual result is not reported as converted. Swift receives the same
  /// request id over MethodChannel for native cancellation when available.
  static void cancel(String requestId) {
    _cancelledRequests.add(requestId);
    for (final backend in _backends.values) {
      backend.cancel(requestId);
    }
  }

  static bool takeCancellation(String requestId) {
    return _cancelledRequests.remove(requestId);
  }

  static bool isCancelled(String requestId) {
    return _cancelledRequests.contains(requestId);
  }

  // -----------------------------------------------------------------------
  // Version
  // -----------------------------------------------------------------------

  static Future<String> getVersion() async => XdRemuxFFI.version();

  // -----------------------------------------------------------------------
  // Inspect
  // -----------------------------------------------------------------------

  static Future<Map<String, dynamic>> inspect(String inputPath) async {
    final result = XdRemuxFFI.inspect(inputPath);
    try {
      return {
        'success': result.success,
        'mode': result.mode.toDartStringOrNull(),
        'family': result.family.toDartStringOrNull(),
        'edrScale': result.edrScale,
        'gainMapMax': result.gainMapMax,
        'errorMessage': result.errorMessage.toDartStringOrNull(),
      };
    } finally {
      XdRemuxFFI.freeResult(result);
    }
  }

  static Future<Map<String, dynamic>> inspectHuawei(String inputPath) async =>
      inspectHuaweiSync(inputPath);

  /// Synchronous body of [inspectHuawei], safe to call from any isolate.
  static Map<String, dynamic> inspectHuaweiSync(String inputPath) {
    try {
      return XdRemuxFFI.inspectHuawei(inputPath);
    } catch (error) {
      // Older platform bundles may not have the new diagnostic symbol yet.
      // Recognition is advisory, so never reject an otherwise supported file.
      return <String, dynamic>{
        'schema': 'xdremux-huawei-heic-v1',
        'status': 'diagnostic-unavailable',
        'isHuaweiHdr': false,
        'applePhotosHdrCompatible': false,
        'recommendedAction': 'inspect',
        'error': error.toString(),
      };
    }
  }

  static Future<Map<String, dynamic>> remuxHuaweiPortrait(
    String inputPath,
    String outputPath,
  ) async {
    try {
      return XdRemuxFFI.remuxHuaweiPortrait(inputPath, outputPath);
    } catch (error) {
      return <String, dynamic>{
        'success': false,
        'error': error.toString(),
      };
    }
  }

  // -----------------------------------------------------------------------
  // Capture-mode classification
  // -----------------------------------------------------------------------

  static Future<Map<String, dynamic>> classify(String inputPath) async {
    // Keep this FFI call on the root isolate. Android release builds can fail
    // when the dynamically loaded Rust library is opened from a spawned
    // isolate, which makes the file picker appear to add nothing. Queue
    // imports and the organize scan use [classifySync] through ImportProbe
    // and OrganizeScanProbe, which fall back to the root isolate when a
    // spawned one cannot load the library.
    return classifySync(inputPath);
  }

  /// Synchronous body of [classify], safe to call from any isolate.
  static Map<String, dynamic> classifySync(String inputPath) {
    final result = XdRemuxFFI.classify(inputPath);
    try {
      return {
        'modeKey': result.modeKey.toDartStringOrNull(),
        'folderName': result.folderName.toDartStringOrNull(),
        'status': result.status.toDartStringOrNull(),
        'rawUserComment': result.rawUserComment.toDartStringOrNull(),
        'tagFlags': result.hasTagFlags ? result.tagFlags : null,
        'unknownFlags': result.unknownFlags,
        'hdrKind': result.hdrKind.toDartStringOrNull(),
        'family': result.family.toDartStringOrNull(),
      };
    } finally {
      XdRemuxFFI.freeClassificationResult(result);
    }
  }

  // -----------------------------------------------------------------------
  // Convert (runs in background isolate to keep UI responsive)
  // -----------------------------------------------------------------------

  static Future<Map<String, dynamic>> convert(
    String inputPath,
    String outputPath, {
    int oppoCompat = 0,
    int oppoCameraTail = 255,
    int progressHandle = 0,
  }) {
    return convertWithBackend(
      ConversionRequest(
        id: 'rust-${DateTime.now().microsecondsSinceEpoch}',
        backend: ConversionBackend.rust,
        inputPath: inputPath,
        outputPath: outputPath,
        oppoCompat: oppoCompat,
        oppoCameraTail: oppoCameraTail,
        progressHandle: progressHandle,
      ),
    ).then((result) => result.toMap());
  }

  // -----------------------------------------------------------------------
  // Verify output
  // -----------------------------------------------------------------------

  static Future<bool> verifyOutput(String path) async {
    return verifyOutputForBackend(ConversionBackend.rust, path);
  }

  /// Reconcile an iPhone return file with its original OPPO donor.
  /// All platforms use the portable Rust HEIF codec to restore the donor's
  /// visible watermark and OPPO metadata/footer when requested, so the
  /// output is byte-behavior identical across macOS/iOS/Android/Windows.
  /// (The Rust core ships with x265 on every platform, including iOS.)
  static Future<Map<String, dynamic>> writebackReturnedPhoto({
    String? originalPath,
    required String returnedPath,
    required String outputPath,
    required OutputMode outputMode,
    bool restoreWatermark = true,
  }) async {
    final report = await Isolate.run(
      () => XdRemuxFFI.writebackReturnedPhoto(
        originalPath: originalPath,
        returnedPath: returnedPath,
        outputPath: outputPath,
        outputMode: outputMode.name,
        restoreWatermark: restoreWatermark,
      ),
    );
    if (report['success'] != true || report['outputValid'] == false) {
      throw StateError(
        report['errorMessage']?.toString() ?? 'Rust writeback failed',
      );
    }
    return report;
  }

  // -----------------------------------------------------------------------
  // Thumbnails
  // -----------------------------------------------------------------------

  /// Generate a thumbnail PNG/JPEG data from a HEIC/JPG input file.
  ///
  /// macOS/iOS/Android/Windows/OHOS: native decode (ImageIO / Android
  /// ImageDecoder / Windows WIC / Harmony ImageKit) of the full-resolution
  /// HEIC primary image, so the photo wall is the picture itself. The Rust
  /// Fallback renders primary SDR pixels in a background isolate, including
  /// the opt-in libheif chroma decoder. Never display gain-map fragments.
  static Future<Uint8List?> generateThumbnail(
    String inputPath, {
    int maxPixelSize = 320,
  }) async {
    maxPixelSize = maxPixelSize.clamp(1, 2048);
    if (Platform.isMacOS ||
        Platform.isIOS ||
        Platform.isAndroid ||
        Platform.isWindows ||
        PlatformX.isOhos) {
      try {
        const channel = MethodChannel('xdremux/thumbnail');
        final bytes = await channel.invokeMethod<Uint8List>('render', {
          'path': inputPath,
          'maxPixelSize': maxPixelSize,
        });
        if (bytes != null && bytes.isNotEmpty) return bytes;
      } catch (e) {
        debugPrint('generateThumbnail native error: $e');
      }
      // Native render returned empty (e.g. no HEIF extension on Windows) or
      // threw — fall through to the FFI embedded-thumbnail path.
    }
    try {
      final size = maxPixelSize;
      return await Isolate.run(() => XdRemuxFFI.renderThumbnail(inputPath, maxPixelSize: size));
    } catch (e) {
      debugPrint('generateThumbnail FFI error: $e');
      return null;
    }
  }

  // -----------------------------------------------------------------------
  // Thumbnail cache (in-memory, keyed by inputPath + maxPixelSize)
  // -----------------------------------------------------------------------

  static final Map<String, Uint8List?> _thumbnailCache = {};
  static int _thumbnailCacheBytes = 0;
  static int _thumbnailEpoch = 0;
  static const _thumbnailCacheByteLimit = 32 * 1024 * 1024;

  /// In-flight thumbnail generations, so concurrent requests for the same file
  /// (e.g. after dragging in many photos at once) share one decode instead of
  /// spawning N identical WIC decodes that contend on the platform channel.
  static final Map<String, Future<Uint8List?>> _thumbnailInFlight = {};

  /// Queue tests must not depend on the host OS providing a native renderer.
  /// Production leaves this null and uses the native/FFI pipeline as usual.
  @visibleForTesting
  static Future<Uint8List?> Function(String path, int maxPixelSize)?
      thumbnailRendererForTesting;

  /// Throttle concurrent native decodes. Dragging in 20 HEICs fires 20
  /// `getThumbnail` calls at once; running them all concurrently makes the
  /// photo wall janky while every thumbnail decodes on the same channel.
  static int _thumbnailActive = 0;
  static final List<Future<void> Function()> _thumbnailQueue = [];
  // Native decode is off the platform thread (background thread in the C++
  // handler), so a modest cap is enough to keep HEVC decoding from saturating
  // the CPU; it no longer needs to protect the UI thread.
  static const int _thumbnailMaxConcurrent = 8;

  static Future<Uint8List?> _scheduleThumbnail(
    Future<Uint8List?> Function() job,
  ) {
    if (_thumbnailActive < _thumbnailMaxConcurrent) {
      _thumbnailActive++;
      return _runThumbnailJob(job);
    }
    final completer = Completer<Uint8List?>();
    _thumbnailQueue.add(() async {
      try {
        completer.complete(await _runThumbnailJob(job));
      } catch (e, stack) {
        completer.completeError(e, stack);
      }
    });
    return completer.future;
  }

  static Future<Uint8List?> _runThumbnailJob(
    Future<Uint8List?> Function() job,
  ) async {
    try {
      return await job();
    } finally {
      _thumbnailActive--;
      // Pop the next queued job, if any.
      if (_thumbnailQueue.isNotEmpty) {
        final next = _thumbnailQueue.removeAt(0);
        _thumbnailActive++;
        next();
      }
    }
  }

  /// Cached thumbnail for a file. Generates on first call and caches the result.
  static Future<Uint8List?> getThumbnail(
    String inputPath, {
    int maxPixelSize = 320,
  }) async {
    maxPixelSize = maxPixelSize.clamp(1, 2048);
    var fingerprint = '';
    try {
      final stat = await File(inputPath).stat();
      fingerprint = '${stat.size}:${stat.modified.microsecondsSinceEpoch}';
    } catch (_) {}
    final key = '$inputPath@$maxPixelSize@$fingerprint';
    if (_thumbnailCache.containsKey(key)) return _thumbnailCache[key];
    final inflight = _thumbnailInFlight[key];
    if (inflight != null) return inflight;

    final epoch = _thumbnailEpoch;
    final renderer = thumbnailRendererForTesting;
    final future =
        _scheduleThumbnail(
          () => renderer != null
              ? renderer(inputPath, maxPixelSize)
              : generateThumbnail(inputPath, maxPixelSize: maxPixelSize),
        ).then((r) {
          if (r != null && epoch == _thumbnailEpoch && r.length <= _thumbnailCacheByteLimit) {
            while (_thumbnailCache.isNotEmpty && (_thumbnailCache.length >= 128 ||
                _thumbnailCacheBytes + r.length > _thumbnailCacheByteLimit)) {
              _thumbnailCacheBytes -= _thumbnailCache.remove(_thumbnailCache.keys.first)?.length ?? 0;
            }
            _thumbnailCache[key] = r;
            _thumbnailCacheBytes += r.length;
          }
          _thumbnailInFlight.remove(key);
          return r;
        });
    _thumbnailInFlight[key] = future;
    return future;
  }

  /// Invalidate all cached thumbnails (e.g. after clearing queue).
  static void clearThumbnailCache() {
    _thumbnailCache.clear();
    _thumbnailCacheBytes = 0;
    _thumbnailEpoch++;
    // Let pending jobs complete: dropping queued jobs strands their Futures.
  }

  // -----------------------------------------------------------------------
  // Settings persistence
  // -----------------------------------------------------------------------

  static const _keyLanguage = 'language';
  static const _keyFamily = 'family';
  static const _keyBackend = 'backend';
  static const _keyOutputMode = 'outputMode';
  static const _keyOutputContainer = 'outputContainer';
  static const _keyJpegQuality = 'jpegQuality';
  static const _keyOutputDirectory = 'outputDirectory';
  static const _keyOppoCompat = 'oppoCompatibility';
  static const _keyOppoCameraTail = 'oppoCameraTail';
  static const _keyApplePhotographicStyles = 'applePhotographicStyles';
  static const _keyApplePhotographicStyles3 = 'applePhotographicStyles3';
  static const _keyStyles3Backend = 'inferenceBackend';
  static const _keyModelsDir = 'modelsDir';
  static const _keyModelProfile = 'modelProfile';
  static const _keyApplePortrait = 'applePortrait';
  static const _keyHeifDecoder = 'heifDecoder';
  static const _keyGainMap444 = 'gainMap444';
  static const _keySkipExisting = 'skipExisting';
  static const _keyMaxConcurrentJobs = 'maxConcurrentJobs';
  static const _keyFileNameSuffix = 'fileNameSuffix';
  static const _keyCategorizeOutputByMode = 'categorizeOutputByMode';
  static const _keyHardwareEncode = 'hardwareEncode';
  static const _keyAndroidMotionTarget = 'androidMotionTarget';
  static const _keyMotionFormat = 'motionFormat';
  static const _keyMotionPhotoDefaultMode = 'motionPhotoDefaultMode';
  static const _keyAppleLivePhotoDefaultPolicy = 'appleLivePhotoDefaultPolicy';
  static const _keyLivePhotoBundle = 'livePhotoBundle';

  static Future<ConversionConfig> loadConfig() async {
    final prefs = await SharedPreferences.getInstance();
    return ConversionConfig(
      language: AppLanguage.values.firstWhere(
        (e) => e.name == prefs.getString(_keyLanguage),
        orElse: () => AppLanguage.chinese,
      ),
      family: Family.values.firstWhere(
        (e) => e.name == prefs.getString(_keyFamily),
        orElse: () => Family.auto,
      ),
      backend: ConversionBackend.rust,
      outputMode: OutputMode.values.firstWhere(
        (e) => e.name == prefs.getString(_keyOutputMode),
        orElse: () => OutputMode.oppo,
      ),
      outputContainer: OutputContainer.values.firstWhere(
        (e) => e.name == prefs.getString(_keyOutputContainer),
        orElse: () => OutputContainer.heic,
      ),
      jpegQuality: (prefs.getInt(_keyJpegQuality) ?? 95).clamp(50, 100),
      outputDirectory: prefs.getString(_keyOutputDirectory),
      oppoCompatibility: OppoCompatMode.values.firstWhere(
        (e) => e.name == prefs.getString(_keyOppoCompat),
        orElse: () => OppoCompatMode.on,
      ),
      oppoCameraTail: OppoCameraTailMode.values.firstWhere(
        (e) => e.name == prefs.getString(_keyOppoCameraTail),
        orElse: () => OppoCameraTailMode.automatic,
      ),
      applePhotographicStyles:
          prefs.getBool(_keyApplePhotographicStyles) ?? false,
      applePhotographicStyles3:
          prefs.getBool(_keyApplePhotographicStyles3) ?? false,
      styles3Options: Styles3Options.fromJson({
        _keyStyles3Backend: prefs.getString(_keyStyles3Backend),
        _keyModelsDir: prefs.getString(_keyModelsDir),
        _keyModelProfile: prefs.getString(_keyModelProfile),
      }),
      applePortrait: prefs.getBool(_keyApplePortrait) ?? false,
      heifDecoder: prefs.getString(_keyHeifDecoder) ?? 'libheif',
      gainMap444: prefs.getBool(_keyGainMap444) ?? false,
      skipExisting: prefs.getBool(_keySkipExisting) ?? true,
      maxConcurrentJobs: prefs.getInt(_keyMaxConcurrentJobs) ?? 4,
      fileNameSuffix: prefs.getString(_keyFileNameSuffix) ?? '_iso',
      categorizeOutputByMode:
          prefs.getBool(_keyCategorizeOutputByMode) ?? false,
      hardwareEncode: prefs.getBool(_keyHardwareEncode) ?? false,
      androidMotion: AndroidMotionOptions.fromJson({
        _keyAndroidMotionTarget: prefs.getString(_keyAndroidMotionTarget),
        _keyMotionFormat: prefs.getString(_keyMotionFormat),
      }),
      motionPhotoDefaultMode: MotionPhotoMode.values.firstWhere(
        (e) => e.name == prefs.getString(_keyMotionPhotoDefaultMode),
        orElse: () => MotionPhotoMode.livePhotoPair,
      ),
      appleLivePhotoDefaultPolicy: AppleLivePhotoDefaultPolicy.values.firstWhere(
        (e) => e.name == prefs.getString(_keyAppleLivePhotoDefaultPolicy),
        orElse: () => AppleLivePhotoDefaultPolicy.auto,
      ),
      livePhotoBundle: prefs.getBool(_keyLivePhotoBundle) ?? false,
    );
  }

  static Future<void> saveConfig(ConversionConfig config) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_keyLanguage, config.language.name);
    await prefs.setString(_keyFamily, config.family.name);
    await prefs.setString(_keyBackend, config.backend.name);
    await prefs.setString(_keyOutputMode, config.outputMode.name);
    await prefs.setString(_keyOutputContainer, config.outputContainer.name);
    await prefs.setInt(_keyJpegQuality, config.jpegQuality.clamp(50, 100));
    if (config.outputDirectory != null) {
      await prefs.setString(_keyOutputDirectory, config.outputDirectory!);
    } else {
      await prefs.remove(_keyOutputDirectory);
    }
    await prefs.setString(_keyOppoCompat, config.oppoCompatibility.name);
    await prefs.setString(_keyOppoCameraTail, config.oppoCameraTail.name);
    await prefs.setBool(
      _keyApplePhotographicStyles,
      config.applePhotographicStyles,
    );
    await prefs.setBool(
      _keyApplePhotographicStyles3,
      config.applePhotographicStyles3,
    );
    await prefs.setBool(_keyApplePortrait, config.applePortrait);
    await prefs.setString(
      _keyStyles3Backend,
      config.styles3Options.backend.name,
    );
    await prefs.setString(_keyModelsDir, config.styles3Options.modelsDir);
    await prefs.setString(_keyModelProfile, config.styles3Options.modelProfile);
    await prefs.setString(_keyHeifDecoder, config.heifDecoder);
    await prefs.setBool(_keyGainMap444, config.gainMap444);
    await prefs.setBool(_keySkipExisting, config.skipExisting);
    await prefs.setInt(_keyMaxConcurrentJobs, config.maxConcurrentJobs);
    await prefs.setString(_keyFileNameSuffix, config.fileNameSuffix);
    await prefs.setBool(
      _keyCategorizeOutputByMode,
      config.categorizeOutputByMode,
    );
    await prefs.setBool(_keyHardwareEncode, config.hardwareEncode);
    await prefs.setString(
      _keyMotionPhotoDefaultMode,
      config.motionPhotoDefaultMode.name,
    );
    await prefs.setString(
      _keyAppleLivePhotoDefaultPolicy,
      config.appleLivePhotoDefaultPolicy.name,
    );
    await prefs.setString(
      _keyAndroidMotionTarget,
      config.androidMotion.target.wire,
    );
    await prefs.setString(_keyMotionFormat, config.androidMotion.format.name);
    await prefs.setBool(_keyLivePhotoBundle, config.livePhotoBundle);
  }
}
