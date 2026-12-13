import '../ffi/xdremux_ffi.dart';
import '../models/app_models.dart';
import 'background_ffi.dart';
import 'conversion_backend.dart';
import 'motion_photo_service.dart';
import 'xdremux_service.dart';

/// The layers the current settings add to a photo.
class RequestedLayers {
  const RequestedLayers({
    this.styles = false,
    this.styles3 = false,
    this.portrait = false,
    this.outputMode = 'apple',
    this.oppoCompat = 0,
    this.oppoCameraTail = 0,
  });

  /// What [config] asks a conversion to add. Styles 3 is built on Styles 2,
  /// so asking for it asks for both.
  factory RequestedLayers.of(ConversionConfig config) => RequestedLayers(
        styles: config.applePhotographicStyles ||
            config.applePhotographicStyles3,
        styles3: config.applePhotographicStyles3,
        portrait: config.applePortrait,
        outputMode: config.outputMode == OutputMode.apple ? 'apple' : 'oppo',
        oppoCompat: config.oppoCompatibility.rustValue,
        oppoCameraTail: config.oppoCameraTail.rustValue,
      );

  /// Photographic Styles (the 2023 styles item), alone or with Styles 3.
  final bool styles;

  /// Photographic Styles 3: the texture styles item and semantic mattes.
  final bool styles3;

  /// Apple Portrait.
  final bool portrait;

  /// Output mode and the OPPO routing and camera-tail options, as a run
  /// would use them. Apple output ignores the two OPPO options.
  final String outputMode;
  final int oppoCompat;
  final int oppoCameraTail;

  /// The core's read-only plan for [path] under these settings: whether a run
  /// converts it and, if not, why. Empty when the core cannot report one.
  Map<String, dynamic> planOf(String path) {
    final oppo = outputMode != 'apple';
    try {
      return XdRemuxFFI.planOutput(
        path,
        outputMode: outputMode,
        oppoCompatibility: RustConversionBackend.oppoCompatName(oppo ? oppoCompat : 0),
        oppoCameraTail: RustConversionBackend.oppoCameraTailName(oppo ? oppoCameraTail : 0),
        applePhotographicStyles: styles,
        applePhotographicStyles3: styles3,
        applePortrait: portrait,
      );
    } catch (_) {
      // A core without the plan entry keeps the previous admission.
      return <String, dynamic>{};
    }
  }
}

/// Metadata the queue needs for one input photo, read off the UI isolate.
class ImportProbeResult {
  const ImportProbeResult({
    required this.isIsoOutput,
    required this.isRequestedOutput,
    required this.classification,
    required this.huaweiReport,
    this.motionReport,
    this.plan,
  });

  /// The input is a complete ISO gain-map file, so it reads as one of this
  /// app's outputs. An iPhone original is one as well.
  final bool isIsoOutput;

  /// The input already is the result the current settings ask for: either
  /// they add no layer, or every layer they add is already in the file.
  final bool isRequestedOutput;

  /// [XdRemuxService.classify] fields (capture mode, HDR kind, family).
  final Map<String, dynamic> classification;

  /// [XdRemuxService.inspectHuawei] report; empty for non-HEIF inputs.
  final Map<String, dynamic> huaweiReport;

  /// Raw Motion Photo report, or null when inspection failed.
  final Map<String, dynamic>? motionReport;

  /// The core's plan under the probed settings (see [RequestedLayers.planOf]).
  final Map<String, dynamic>? plan;

  /// Motion Photo summary, or null for a still photo or a failed inspection.
  MotionPhotoSummary? get motionPhoto {
    final report = motionReport;
    if (report == null) return null;
    try {
      return MotionPhotoService.summaryFromReport(report);
    } catch (_) {
      return null;
    }
  }
}

/// Runs the per-photo import probes (verify, classify, Huawei inspect and
/// Motion Photo inspect) together on one background isolate.
///
/// Each probe reads and parses the whole file, so on the root isolate a batch
/// of 20–30 picked photos blocked the UI for seconds.
class ImportProbe {
  ImportProbe._();

  /// Probe [path]. [checkConverted] skips the output checks, e.g. for an
  /// original donor resolved from a converted file. [layers] is what the
  /// current settings add; it decides whether the file already is their
  /// result.
  static Future<ImportProbeResult> run(
    String path, {
    bool checkConverted = true,
    RequestedLayers layers = const RequestedLayers(),
  }) {
    return BackgroundFfi.run(
      () => probeSync(
        path,
        checkConverted: checkConverted,
        layers: layers,
      ),
      label: 'import-probe',
    );
  }

  /// Synchronous body of [run]; the same FFI calls, in the same order, that
  /// the queue intake used to make on the root isolate.
  static ImportProbeResult probeSync(
    String path, {
    bool checkConverted = true,
    RequestedLayers layers = const RequestedLayers(),
  }) {
    // Reading a file as an output does not make it the requested result. An
    // iPhone original reads as one and still lacks the Styles a request asks
    // for; such a photo is queued, and the run adds what is missing.
    final isoOutput = checkConverted && XdRemuxFFI.verifyOutput(path);
    final requestedOutput = isoOutput &&
        XdRemuxFFI.carriesRequestedOutput(
          path,
          applePhotographicStyles: layers.styles,
          applePhotographicStyles3: layers.styles3,
          applePortrait: layers.portrait,
        );
    final classification = XdRemuxService.classifySync(path);
    final lower = path.toLowerCase();
    final isHeic = lower.endsWith('.heic') || lower.endsWith('.heif');
    final huaweiReport = isHeic
        ? XdRemuxService.inspectHuaweiSync(path)
        : const <String, dynamic>{};
    Map<String, dynamic>? motionReport;
    try {
      motionReport = XdRemuxFFI.motionPhotoInspect(path);
    } catch (_) {
      // Best-effort, like the previous fire-and-forget inspection: a failure
      // leaves the item a static photo.
    }
    return ImportProbeResult(
      isIsoOutput: isoOutput,
      isRequestedOutput: requestedOutput,
      classification: classification,
      huaweiReport: huaweiReport,
      motionReport: motionReport,
      plan: layers.planOf(path),
    );
  }
}
