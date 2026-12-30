import '../ffi/xdremux_ffi.dart';
import '../models/app_models.dart';
import 'background_ffi.dart';
import 'conversion_backend.dart';
import 'motion_photo_service.dart';
import 'xdremux_service.dart';

/// Stable fingerprint of the core-affecting request. JPEG quality is
/// deliberately absent: changing only quality reuses the same probe/plan.
String requestedLayersFingerprint(RequestedLayers layers) => [
  layers.styles,
  layers.styles3,
  if (layers.styles3) ...layers.styles3Options.request.values,
  layers.portrait,
  layers.heifDecoder,
  layers.outputMode,
  layers.outputContainer.name,
  layers.oppoCompat,
  layers.oppoCameraTail,
].join('|');

/// Mirror of the execution-time layer degradation: when an Apple Live
/// source already carries the requested editing layers, the run exports
/// them unchanged instead of asking the core to stack a second graph (which
/// it refuses outright). Admission must therefore plan the same effective
/// request. Google Motion exports never carry editing requests — their
/// resolution strips them before probing — so the execution guard on the
/// motion mode is implied by [layers] itself.
RequestedLayers degradeRequestedLayersForSource(
  RequestedLayers layers, {
  required bool hasAppleLivePair,
  required String? hdrKind,
  required int sourceStyles,
  required bool sourcePortrait,
}) {
  if (!hasAppleLivePair ||
      layers.outputContainer != OutputContainer.heic ||
      hdrKind != 'iso') {
    return layers;
  }
  final stylesCovered =
      !layers.portableRedo && sourceStyles >= (layers.styles3 ? 3 : 2);
  final stylesRedundant = layers.styles && stylesCovered;
  final portraitRedundant = layers.portrait && sourcePortrait;
  if (!stylesRedundant && !portraitRedundant) return layers;
  return RequestedLayers(
    styles: layers.styles && !stylesCovered,
    styles3: layers.styles3 && !stylesCovered,
    styles3Options: layers.styles3Options,
    portrait: layers.portrait && !sourcePortrait,
    heifDecoder: layers.heifDecoder,
    outputMode: layers.outputMode,
    outputContainer: layers.outputContainer,
    oppoCompat: layers.oppoCompat,
    oppoCameraTail: layers.oppoCameraTail,
  );
}

/// The layers the current settings add to a photo.
class RequestedLayers {
  const RequestedLayers({
    this.styles = false,
    this.styles3 = false,
    this.styles3Options = const Styles3Options(),
    this.portrait = false,
    this.heifDecoder = 'libheif',
    this.outputMode = 'apple',
    this.outputContainer = OutputContainer.heic,
    this.oppoCompat = 0,
    this.oppoCameraTail = 0,
  });

  /// What [config] asks a conversion to add. Styles 3 is built on Styles 2,
  /// so asking for it asks for both.
  factory RequestedLayers.of(ConversionConfig config) => RequestedLayers(
        styles: config.outputContainer == OutputContainer.heic &&
            (config.applePhotographicStyles ||
                config.applePhotographicStyles3),
        styles3: config.outputContainer == OutputContainer.heic &&
            config.applePhotographicStyles3,
        styles3Options: config.styles3Options,
        portrait: config.outputContainer == OutputContainer.heic &&
            config.applePortrait,
        heifDecoder: config.heifDecoder,
        outputMode: config.outputMode == OutputMode.apple ? 'apple' : 'oppo',
        outputContainer: config.outputContainer,
        oppoCompat: config.oppoCompatibility.rustValue,
        oppoCameraTail: config.outputContainer == OutputContainer.jpeg
            ? 255
            : config.oppoCameraTail.rustValue,
      );

  /// Photographic Styles (the 2023 styles item), alone or with Styles 3.
  final bool styles;

  /// Photographic Styles 3: the texture styles item and semantic mattes.
  final bool styles3;
  final Styles3Options styles3Options;
  bool get portableRedo => styles3 && styles3Options.portable;

  /// Apple Portrait.
  final bool portrait;

  /// Output mode, container, and the OPPO routing and camera-tail options, as
  /// a run would use them. Apple output ignores the two OPPO options.
  final String heifDecoder;
  final String outputMode;
  final OutputContainer outputContainer;
  final int oppoCompat;
  final int oppoCameraTail;

  /// The core's read-only plan for [path] under these settings: whether a run
  /// converts it and, if not, why. Empty when the core cannot report one.
  Map<String, dynamic> planOf(String path) {
    final oppo = outputMode != 'apple';
    try {
      return XdRemuxFFI.planOutput(
        path,
        heifDecoder: heifDecoder,
        outputMode: outputMode,
        outputContainer: outputContainer.wire,
        oppoCompatibility: RustConversionBackend.oppoCompatName(oppo ? oppoCompat : 0),
        oppoCameraTail: RustConversionBackend.oppoCameraTailName(
          outputContainer == OutputContainer.jpeg
              ? 255
              : (oppo ? oppoCameraTail : 0),
        ),
        applePhotographicStyles: styles,
        applePhotographicStyles3: styles3,
        styles3Options: styles3Options,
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
    this.appleLiveDiscovery,
    this.plan,
    this.requestFingerprint = '',
  });

  bool get hasAppleLivePair =>
      appleLiveDiscovery?['found'] == true &&
      (appleLiveDiscovery?['moviePath'] as String?)?.isNotEmpty == true;

  // A pair or embedded video can still be exported even if the still
  // already contains every requested editing layer.
  bool get isExistingStill =>
      isIsoOutput && !hasAppleLivePair && motionPhoto == null;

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

  /// Apple Live Photo companion video discovery/verification result for HEIC
  /// stills (`found: true, moviePath: ...` or `mismatch`/`conflict`).
  final Map<String, dynamic>? appleLiveDiscovery;

  /// The core's plan under the probed settings (see [RequestedLayers.planOf]).
  final Map<String, dynamic>? plan;

  /// Fingerprint of the layer request that produced [plan].
  final String requestFingerprint;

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
    String? explicitAppleLiveMoviePath,
  }) {
    return BackgroundFfi.run(
      () => probeSync(
        path,
        checkConverted: checkConverted,
        layers: layers,
        explicitAppleLiveMoviePath: explicitAppleLiveMoviePath,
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
    String? explicitAppleLiveMoviePath,
  }) {
    // Reading a file as an output does not make it the requested result. An
    // iPhone original reads as one and still lacks the Styles a request asks
    // for; such a photo is queued, and the run adds what is missing.
    // When exporting dual-layer HDR JPEG, a HEIC input is never already the
    // requested JPEG result.
    final isJpegTarget = layers.outputContainer == OutputContainer.jpeg;
    final isoOutput =
        checkConverted &&
        (isJpegTarget
            ? XdRemuxFFI.verifyHdrJpegOutput(path)
            : XdRemuxFFI.verifyOutput(path));
    // Conversion may synthesize an identity gain map for SDR JPEG. Only
    // report layers present in the source on the queue card.
    final details = XdRemuxFFI.inspectPhotoDetails(path);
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
    Map<String, dynamic>? appleLiveDiscovery;
    if (isHeic) {
      try {
        if (explicitAppleLiveMoviePath != null &&
            explicitAppleLiveMoviePath.isNotEmpty) {
          final verified = XdRemuxFFI.verifyAppleLivePair(
            path,
            explicitAppleLiveMoviePath,
          );
          if (verified['paired'] == true) {
            appleLiveDiscovery = <String, dynamic>{
              'found': true,
              'moviePath': explicitAppleLiveMoviePath,
              'presentationTimestampUs': verified['presentationTimestampUs'],
              'presentationTimestampSource':
                  verified['presentationTimestampSource'],
            };
          } else {
            appleLiveDiscovery = <String, dynamic>{
              'found': false,
              'mismatch': true,
              'code': verified['code'],
              'candidatePath': explicitAppleLiveMoviePath,
              'errorMessage': verified['errorMessage'],
            };
          }
        } else {
          appleLiveDiscovery = XdRemuxFFI.discoverAppleLiveMovie(path);
        }
      } catch (_) {
        // Best-effort companion discovery; never blocks still import.
      }
    }
    // Execution exports the editing layers a source already carries
    // unchanged instead of stacking a second graph (the core refuses that
    // outright), so admission must plan the same effective request. Google
    // Motion exports never arrive here with editing layers requested: their
    // resolution strips them before probing.
    final discoveredApplePair =
        appleLiveDiscovery?['found'] == true &&
        (appleLiveDiscovery?['moviePath'] as String?)?.isNotEmpty == true;
    final sourceStyles = details['applePhotographicStyles'] == true
        ? (XdRemuxFFI.verifyStyles3Output(path) ? 3 : 2)
        : 0;
    final planLayers = degradeRequestedLayersForSource(
      layers,
      hasAppleLivePair: discoveredApplePair,
      hdrKind: details['hdrKind'] as String?,
      sourceStyles: sourceStyles,
      sourcePortrait: details['applePortrait'] == true,
    );
    final plan = planLayers.planOf(path);
    final classification = plan['classification'] is Map
        ? Map<String, dynamic>.from(plan['classification'] as Map)
        : XdRemuxService.classifySync(path);
    classification['hdrKind'] = switch (details['hdrKind']) {
      final String kind => kind,
      _ when details['hdrParseError'] != null => 'unknown',
      _ when classification['hdrKind'] == 'iso' => 'iso',
      _ when details['width'] != null && details['height'] != null => 'sdr',
      _ => null,
    };
    classification['sourcePortrait'] = details['applePortrait'] == true;
    if (sourceStyles != 0) {
      classification['sourceStyles'] = sourceStyles;
    }
    final requestedOutput =
        isoOutput &&
        (isJpegTarget ||
            ((!layers.styles || details['applePhotographicStyles'] == true) &&
                (!layers.styles3 || classification['sourceStyles'] == 3) &&
                (!layers.portrait || XdRemuxFFI.verifyPortraitOutput(path)))) &&
        plan['requestSatisfied'] == true;
    return ImportProbeResult(
      isIsoOutput: isoOutput,
      isRequestedOutput: requestedOutput,
      classification: classification,
      huaweiReport: huaweiReport,
      motionReport: motionReport,
      appleLiveDiscovery: appleLiveDiscovery,
      plan: plan,
      requestFingerprint: requestedLayersFingerprint(layers),
    );
  }
}
