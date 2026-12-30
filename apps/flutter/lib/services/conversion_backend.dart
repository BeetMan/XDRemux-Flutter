import 'dart:async';
import 'dart:isolate';

import 'package:flutter/services.dart';

import '../ffi/xdremux_ffi.dart';
import '../models/app_models.dart';
import '../l10n/l10n.dart';

/// One conversion request shared by all backend implementations.
class ConversionRequest {
  final String id;
  final ConversionBackend backend;
  final OutputMode outputMode;
  final OutputContainer outputContainer;
  final int jpegQuality;
  final String inputPath;
  final String outputPath;
  final int oppoCompat;
  final int oppoCameraTail;
  final bool applePhotographicStyles;
  final bool applePortrait;
  final String heifDecoder;
  final bool gainMap444;
  final bool applePhotographicStyles3;
  final Styles3Options styles3Options;
  final AppleWatermarkPolicy appleWatermarkPolicy;
  final String? hevcEncoder;
  final int progressHandle;

  const ConversionRequest({
    required this.id,
    required this.backend,
    this.outputMode = OutputMode.oppo,
    this.outputContainer = OutputContainer.heic,
    this.jpegQuality = 95,
    required this.inputPath,
    required this.outputPath,
    required this.oppoCompat,
    required this.oppoCameraTail,
    this.applePhotographicStyles = false,
    this.applePortrait = false,
    this.heifDecoder = 'libheif',
    this.gainMap444 = false,
    this.applePhotographicStyles3 = false,
    this.styles3Options = const Styles3Options(),
    this.appleWatermarkPolicy = AppleWatermarkPolicy.preserve,
    this.hevcEncoder,
    this.progressHandle = 0,
  });
}

/// Backend-neutral progress snapshot.
class BackendProgress {
  final int stage;
  final int current;
  final int total;

  const BackendProgress({this.stage = 0, this.current = 0, this.total = 0});
}

/// Backend-neutral conversion result and error/cancellation state.
class BackendConversionResult {
  final ConversionBackend backend;
  final bool success;
  final bool cancelled;
  final bool? outputValid;
  final String? mode;
  final String? family;
  final double edrScale;
  final double gainMapMax;
  final String? styles3Inference;
  final int? styles3PeopleCount;
  final String? errorMessage;

  const BackendConversionResult({
    required this.backend,
    required this.success,
    this.cancelled = false,
    this.outputValid,
    this.mode,
    this.family,
    this.edrScale = 0,
    this.gainMapMax = 0,
    this.styles3Inference,
    this.styles3PeopleCount,
    this.errorMessage,
  });

  factory BackendConversionResult.failure(
    ConversionBackend backend,
    String message, {
    bool cancelled = false,
  }) {
    return BackendConversionResult(
      backend: backend,
      success: false,
      cancelled: cancelled,
      errorMessage: message,
    );
  }

  BackendConversionResult copyWith({
    bool? success,
    bool? cancelled,
    bool? outputValid,
    String? styles3Inference,
    int? styles3PeopleCount,
    String? errorMessage,
  }) {
    return BackendConversionResult(
      backend: backend,
      success: success ?? this.success,
      cancelled: cancelled ?? this.cancelled,
      outputValid: outputValid ?? this.outputValid,
      mode: mode,
      family: family,
      edrScale: edrScale,
      gainMapMax: gainMapMax,
      styles3Inference: styles3Inference ?? this.styles3Inference,
      styles3PeopleCount: styles3PeopleCount ?? this.styles3PeopleCount,
      errorMessage: errorMessage ?? this.errorMessage,
    );
  }

  Map<String, dynamic> toMap() => {
    'success': success,
    'cancelled': cancelled,
    'outputValid': outputValid,
    'mode': mode,
    'family': family,
    'edrScale': edrScale,
    'gainMapMax': gainMapMax,
    if (styles3Inference != null) 'styles3Inference': styles3Inference,
    if (styles3PeopleCount != null) 'styles3PeopleCount': styles3PeopleCount,
    'errorMessage': errorMessage,
    'backend': backend.name,
  };
}

/// Internal adapter contract. New backends must provide the same request,
/// progress, cancellation, error, and output-validation surface.
abstract class ConversionBackendAdapter {
  ConversionBackend get backend;

  Future<BackendConversionResult> convert(ConversionRequest request);

  BackendProgress readProgress(ConversionRequest request);

  /// Whether the file already is the result of a request for these layers.
  ///
  /// A queue asks before it skips a photo, and again before it accepts what
  /// a run wrote.
  Future<bool> verifyOutput(
    String path, {
    OutputContainer outputContainer = OutputContainer.heic,
    bool applePhotographicStyles = false,
    bool applePhotographicStyles3 = false,
    bool applePortrait = false,
  });

  /// Cancellation is best-effort until the native backend exposes a true
  /// interruption primitive. The coordinator still prevents a cancelled
  /// request from being reported as converted.
  void cancel(String requestId);
}

/// Adapter for the existing Rust FFI path. Its conversion arguments and
/// progress handles are intentionally unchanged from the v0.2.x path.
class RustConversionBackend implements ConversionBackendAdapter {
  final Set<String> _cancelledRequests = <String>{};
  final Map<String, int> _activeHandles = <String, int>{};

  /// The option names the core's pipeline and plan share.
  static String oppoCompatName(int value) => _oppoCompatName(value);

  static String oppoCameraTailName(int value) => _oppoCameraTailName(value);

  static String _oppoCompatName(int value) => switch (value.clamp(0, 6)) {
    0 => 'off',
    1 => 'auto',
    2 => 'on',
    3 => 'tail',
    4 => 'iso',
    5 => 'isoNoLocal',
    6 => 'isoGraph',
    _ => 'off',
  };

  static String _oppoCameraTailName(int value) => switch (value) {
    255 => 'automatic',
    0 => 'off',
    1 => 'watermark',
    2 => 'compact',
    3 => 'preserve',
    4 => 'preserveWithoutPortrait',
    5 => 'preserveWithoutPortraitOrPrivateHdr',
    6 => 'preserveWithoutPrivateUhdr',
    7 => 'preserveWithoutPrivateHdr',
    8 => 'preserveNoUhdr',
    9 => 'preserveNoHdr',
    _ => 'automatic',
  };

  @override
  ConversionBackend get backend => ConversionBackend.rust;

  @override
  Future<BackendConversionResult> convert(ConversionRequest request) async {
    if (_cancelledRequests.remove(request.id)) {
      return BackendConversionResult.failure(
        backend,
        t('转换已取消', 'Conversion cancelled'),
        cancelled: true,
      );
    }

    final gainMap444 = request.outputMode == OutputMode.apple &&
        request.outputContainer == OutputContainer.heic &&
        request.gainMap444;
    final effectiveOppoCompat = request.outputMode == OutputMode.apple
        ? 0
        : request.oppoCompat;
    final effectiveOppoCameraTail = request.outputMode == OutputMode.apple
        ? 0
        : request.oppoCameraTail;
    // Photographic Styles 3 builds on the 2023 styles item (the actual
    // style-editing UI driver), so emit it whenever PS3 output is requested.
    final effectiveStyles =
        request.applePhotographicStyles || request.applePhotographicStyles3;
    // Photographic Styles 3 and dual-layer HDR JPEG both use the unified Rust
    // pipeline so conversion, readback verification, and atomic publication
    // happen in one transactional pass.
    if ((request.heifDecoder == 'libheif' && XdRemuxFFI.hasLibheif) ||
        request.applePhotographicStyles3 ||
        request.outputContainer == OutputContainer.jpeg) {
      if (request.progressHandle != 0) {
        _activeHandles[request.id] = request.progressHandle;
      }
      final isJpeg = request.outputContainer == OutputContainer.jpeg;
      final result = await (() async {
        try {
          return await Isolate.run(() {
            final report = XdRemuxFFI.convertPipeline(
              request.inputPath,
              request.outputPath,
              outputMode: request.outputMode == OutputMode.apple ? 'apple' : 'oppo',
              outputContainer: request.outputContainer.wire,
              jpegQuality: request.jpegQuality,
              oppoCompatibility: _oppoCompatName(effectiveOppoCompat),
              oppoCameraTail: _oppoCameraTailName(
                isJpeg ? 255 : effectiveOppoCameraTail,
              ),
              applePhotographicStyles: isJpeg ? false : effectiveStyles,
              heifDecoder: request.heifDecoder,
              gainMap444: gainMap444,
              applePhotographicStyles3:
                  isJpeg ? false : request.applePhotographicStyles3,
              styles3Options: request.styles3Options,
              applePortrait: isJpeg ? false : request.applePortrait,
              hevcEncoder: request.hevcEncoder,
              progressHandle: request.progressHandle,
            );
            final cancelled = report['cancelled'] == true;
            final success = report['success'] == true;
            return BackendConversionResult(
              backend: ConversionBackend.rust,
              success: success,
              cancelled: cancelled,
              outputValid: report['outputValid'] as bool?,
              mode: report['mode'] as String?,
              family: report['family'] as String?,
              edrScale: (report['edrScale'] as num?)?.toDouble() ?? 0,
              gainMapMax: (report['gainMapMax'] as num?)?.toDouble() ?? 0,
              styles3Inference: report['styles3Inference'] as String?,
              styles3PeopleCount: (report['styles3PeopleCount'] as num?)?.toInt(),
              errorMessage: cancelled
                  ? t('转换已取消', 'Conversion cancelled')
                  : report['errorMessage'] as String?,
            );
          });
        } finally {
          _activeHandles.remove(request.id);
        }
      })();
      if (_cancelledRequests.remove(request.id) || result.cancelled) {
        return result.copyWith(
          success: false,
          cancelled: true,
          errorMessage: t('转换已取消', 'Conversion cancelled'),
        );
      }
      return result;
    }

    // Ordinary export and Styles 2 stay on the existing single-layer convert
    // path and never start Styles 3 texture inference.
    final result = await Isolate.run(() {
      final ffiResult = request.progressHandle != 0
          ? XdRemuxFFI.convertWithProgress(
              request.inputPath,
              request.outputPath,
              progressHandle: request.progressHandle,
              oppoCompat: effectiveOppoCompat,
              oppoCameraTail: effectiveOppoCameraTail,
              applePhotographicStyles: effectiveStyles,
              gainMap444: gainMap444,
              applePhotographicStyles3: request.applePhotographicStyles3,
              applePortrait: request.applePortrait,
            )
          : XdRemuxFFI.convert(
              request.inputPath,
              request.outputPath,
              oppoCompat: effectiveOppoCompat,
              oppoCameraTail: effectiveOppoCameraTail,
              applePhotographicStyles: effectiveStyles,
              gainMap444: gainMap444,
              applePhotographicStyles3: request.applePhotographicStyles3,
              applePortrait: request.applePortrait,
            );
      try {
        return BackendConversionResult(
          backend: ConversionBackend.rust,
          success: ffiResult.success,
          mode: ffiResult.mode.toDartStringOrNull(),
          family: ffiResult.family.toDartStringOrNull(),
          edrScale: ffiResult.edrScale,
          gainMapMax: ffiResult.gainMapMax,
          errorMessage: ffiResult.errorMessage.toDartStringOrNull(),
        );
      } finally {
        XdRemuxFFI.freeResult(ffiResult);
      }
    });

    if (_cancelledRequests.remove(request.id)) {
      return result.copyWith(
        success: false,
        cancelled: true,
        errorMessage: t('转换已取消', 'Conversion cancelled'),
      );
    }
    if (!result.success) return result;

    final outputValid = await verifyOutput(
      request.outputPath,
      applePhotographicStyles: effectiveStyles,
      applePortrait: request.applePortrait,
    );    if (!outputValid) {
      return result.copyWith(
        success: false,
        outputValid: false,
        errorMessage: effectiveStyles
            ? t(
                'Rust 输出缺少 Apple 照片可调摄影风格数据',
                'Rust output is missing Apple Photographic Styles data',
              )
            : request.applePortrait
            ? t('Rust 输出缺少 Apple 人像模式数据', 'Rust output is missing Apple Portrait data')
            : t('Rust 输出验证失败', 'Rust output verification failed'),
      );
    }

    // Photographic Styles 3 is now handled inside the single-pass pipeline above.
    return result.copyWith(outputValid: true);
  }

  @override
  BackendProgress readProgress(ConversionRequest request) {
    if (request.progressHandle == 0) return const BackendProgress();
    final (stage, current, total) = XdRemuxFFI.readProgressFor(
      request.progressHandle,
    );
    return BackendProgress(stage: stage, current: current, total: total);
  }

  @override
  Future<bool> verifyOutput(
    String path, {
    OutputContainer outputContainer = OutputContainer.heic,
    bool applePhotographicStyles = false,
    bool applePhotographicStyles3 = false,
    bool applePortrait = false,
  }) async {
    if (outputContainer == OutputContainer.jpeg) {
      return XdRemuxFFI.verifyHdrJpegOutput(path);
    }
    return XdRemuxFFI.carriesRequestedOutput(
      path,
      applePhotographicStyles: applePhotographicStyles,
      applePhotographicStyles3: applePhotographicStyles3,
      applePortrait: applePortrait,
    );
  }

  @override
  void cancel(String requestId) {
    _cancelledRequests.add(requestId);
    final handle = _activeHandles[requestId];
    if (handle != null && handle != 0) {
      XdRemuxFFI.progressCancel(handle);
    }
  }
}

/// Adapter for the embedded Swift Library contract.
///
/// The native channel intentionally has no CLI fallback. Availability is
/// reported by the native capability probe and conversion stays on the shared
/// request/result contract.
class SwiftConversionBackend implements ConversionBackendAdapter {
  static const MethodChannel _channel = MethodChannel('xdremux/swift-backend');

  static const EventChannel _progressChannel = EventChannel(
    'xdremux/swift-backend/progress',
  );

  StreamSubscription<Object?>? _progressSubscription;
  final Map<String, BackendProgress> _progressByRequest = {};

  @override
  ConversionBackend get backend => ConversionBackend.swift;

  @override
  Future<BackendConversionResult> convert(ConversionRequest request) async {
    _ensureProgressStream();
    try {
      final raw = await _channel.invokeMethod<Object?>('convert', {
        'requestId': request.id,
        'inputPath': request.inputPath,
        'outputPath': request.outputPath,
        'outputMode': request.outputMode.name,
        'oppoCompat': request.oppoCompat,
        'oppoCameraTail': request.oppoCameraTail,
        'applePhotographicStyles': request.applePhotographicStyles,
        'applePortrait': request.applePortrait,
        'appleWatermarkPolicy': request.appleWatermarkPolicy.name,
      });
      final result = _parseResult(raw);
      if (!result.success) return result;

      // Swift output validation is deliberately a Swift-side operation. It
      // will later include Apple metadata/manifest checks rather than using
      // the Rust validator as a proxy.
      final valid = await verifyOutput(
        request.outputPath,
        applePhotographicStyles: request.applePhotographicStyles,
        applePortrait: request.applePortrait,
      );
      if (!valid) {
        return result.copyWith(
          success: false,
          outputValid: false,
          errorMessage: t('Swift 后端输出验证失败', 'Swift backend output verification failed'),
        );
      }
      return result.copyWith(outputValid: true);
    } on MissingPluginException {
      return BackendConversionResult.failure(
        backend,
        t(
          'Swift 后端未连接：当前构建未嵌入 Swift Core。',
          'Swift backend not connected: this build does not embed Swift Core.',
        ),
      );
    } on PlatformException catch (error) {
      return BackendConversionResult.failure(
        backend,
        error.message ?? t('Swift 后端调用失败（${error.code}）', 'Swift backend call failed (${error.code})'),
      );
    } catch (error) {
      return BackendConversionResult.failure(
        backend,
        t('Swift 后端调用失败：$error', 'Swift backend call failed: $error'),
      );
    }
  }

  BackendConversionResult _parseResult(Object? raw) {
    if (raw is! Map) {
      return BackendConversionResult.failure(
        backend,
        t('Swift 后端返回了无效结果', 'Swift backend returned an invalid result'),
      );
    }
    final map = raw.map((key, value) => MapEntry(key.toString(), value));
    return BackendConversionResult(
      backend: backend,
      success: map['success'] == true,
      cancelled: map['cancelled'] == true,
      outputValid: map['outputValid'] is bool
          ? map['outputValid'] as bool
          : null,
      mode: map['mode'] is String ? map['mode'] as String : null,
      family: map['family'] is String ? map['family'] as String : null,
      edrScale: (map['edrScale'] as num?)?.toDouble() ?? 0,
      gainMapMax: (map['gainMapMax'] as num?)?.toDouble() ?? 0,
      errorMessage: map['errorMessage'] is String
          ? map['errorMessage'] as String
          : null,
    );
  }

  @override
  BackendProgress readProgress(ConversionRequest request) {
    return _progressByRequest[request.id] ?? const BackendProgress();
  }

  @override
  Future<bool> verifyOutput(
    String path, {
    OutputContainer outputContainer = OutputContainer.heic,
    bool applePhotographicStyles = false,
    bool applePhotographicStyles3 = false,
    bool applePortrait = false,
  }) async {
    if (outputContainer == OutputContainer.jpeg) return false;
    // Photographic Styles 3 is written by the Rust engine only, so the
    // Swift channel is never asked about it.
    try {
      return await _channel.invokeMethod<bool>('verifyOutput', {
            'path': path,
            'applePhotographicStyles': applePhotographicStyles,
            'applePortrait': applePortrait,
          }) ??
          false;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }

  @override
  void cancel(String requestId) {
    unawaited(
      _channel
          .invokeMethod<void>('cancel', {'requestId': requestId})
          .catchError((_) {}),
    );
  }

  void _ensureProgressStream() {
    if (_progressSubscription != null) return;
    _progressSubscription = _progressChannel.receiveBroadcastStream().listen((
      event,
    ) {
      if (event is! Map) return;
      final map = event.map((key, value) => MapEntry(key.toString(), value));
      final requestId = map['requestId'] as String?;
      if (requestId == null) return;
      _progressByRequest[requestId] = BackendProgress(
        stage: (map['stage'] as num?)?.toInt() ?? 0,
        current: (map['current'] as num?)?.toInt() ?? 0,
        total: (map['total'] as num?)?.toInt() ?? 0,
      );
    }, onError: (_) {});
  }
}
