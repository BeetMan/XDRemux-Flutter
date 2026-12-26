import 'dart:async';
import 'dart:convert';
import 'dart:ffi' as ffi;
import 'dart:io';
import 'dart:isolate';
import 'dart:ui' as ui;

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:receive_sharing_intent/receive_sharing_intent.dart';
import 'package:url_launcher/url_launcher.dart';

import 'models/app_models.dart';
import 'l10n/l10n.dart';
import 'models/checkpoint_model.dart';
import 'apple_oppo_workflow_page.dart';
import 'organize_page.dart';
import 'services/foreground_service.dart';
import 'services/notification_service.dart';
import 'services/tray_service.dart';
import 'services/update_service.dart';
import 'services/apple_oppo_workflow_service.dart';
import 'services/xdremux_service.dart';
import 'services/checkpoint_service.dart';
import 'services/transfer/transfer_models.dart';
import 'services/transfer/transfer_queue.dart';
import 'services/transfer/transfer_controller.dart';
import 'services/transfer/transfer_desktop_lifecycle.dart';
import 'transfer_page.dart';
import 'services/file_action_service.dart';
import 'services/output_export_service.dart';
import 'services/output_overlap.dart';
import 'services/hardware_encoder.dart';
import 'services/motion_photo_service.dart';
import 'services/huawei_photo_policy.dart';
import 'services/huawei_staged_convert.dart';
import 'services/import_probe.dart';
import 'services/plan_admission.dart';
import 'services/background_ffi.dart';
import 'services/photo_execution.dart';
import 'services/conversion_backend.dart';
import 'platform_x.dart';
import 'services/drop_file_service.dart';
import 'ffi/transfer_ffi.dart';
import 'ffi/xdremux_ffi.dart';
import 'widgets/photo_conversion_options.dart';
import 'widgets/photo_details_content.dart';
import 'widgets/photo_details_route.dart';
import 'widgets/photo_output_summary.dart';
import 'widgets/photo_settings_motion.dart';
import 'widgets/queue_card_motion.dart';
import 'widgets/queue_photo_labels.dart';
import 'widgets/queue_progress_bar.dart';
import 'widgets/queue_photo_thumbnail.dart';
import 'widgets/codec_diagnostics_tile.dart';
import 'services/codec_diagnostics.dart';
import 'services/license_notices.dart';

export 'widgets/photo_details_content.dart'
    show PhotoDetailsContent, PhotoDetailsSession;

/// File extensions accepted by both the picker and the desktop drop target.
/// JPEG is accepted for Ultra HDR inputs (OPPO Motion Photo stills carry the
/// gain map via MPF); plain JPEGs are rejected with a clear message by the
/// converter.
bool isSupportedInputPath(String path) {
  final lower = path.toLowerCase();
  return lower.endsWith('.heic') ||
      lower.endsWith('.heif') ||
      lower.endsWith('.jpg') ||
      lower.endsWith('.jpeg');
}

/// Companion video extensions accepted for Apple Live Photo → Google Motion
/// Photo pairing in the main queue.
bool isCompanionVideoPath(String path) {
  final lower = path.toLowerCase();
  return lower.endsWith('.mov') || lower.endsWith('.mp4');
}

String normalizedFileStem(String path) {
  final name = path.split(RegExp(r'[/\\]')).last;
  final dot = name.lastIndexOf('.');
  return (dot > 0 ? name.substring(0, dot) : name).toLowerCase();
}

/// Keep the display name intact for Live Photo pairing, including after
/// checkpoint materialization. Repeated picks get separate directories.
Future<String> createPickedCachePath(
  Directory tempRoot,
  String displayName,
  int index,
) async {
  final parent = Directory(
    '${tempRoot.path}${Platform.pathSeparator}picked_files',
  );
  await parent.create(recursive: true);
  final dir = await parent.createTemp('pick-');
  final safeName = displayName.replaceAll(
    RegExp(r'[<>:"/\\|?*\x00-\x1F]'),
    '_',
  );
  final name = safeName.isEmpty ? 'picked_$index.heic' : safeName;
  return '${dir.path}${Platform.pathSeparator}$name';
}

/// When a user picks a previously converted output file (e.g. `foo_iso.heic`),
/// attempts to locate the original donor source photo in the same directory
/// so re-conversion with different settings can succeed cleanly.
String? findOriginalDonorForConvertedFile(
  String convertedPath, {
  String? customSuffix,
}) {
  try {
    final file = File(convertedPath);
    final parent = file.parent;
    final name = file.uri.pathSegments.last;
    final dot = name.lastIndexOf('.');
    final ext = dot > 0 ? name.substring(dot) : '';
    final stem = dot > 0 ? name.substring(0, dot) : name;

    final suffixes = <String>[
      if (customSuffix != null && customSuffix.isNotEmpty) customSuffix,
      '_iso',
      '_apple',
      '_v2',
      '_hdr',
    ];
    final candidates = <String>[];
    for (final s in suffixes) {
      if (s.isNotEmpty && stem.endsWith(s)) {
        final baseStem = stem.substring(0, stem.length - s.length);
        candidates.add('${parent.path}${Platform.pathSeparator}$baseStem$ext');
        candidates.add('${parent.path}${Platform.pathSeparator}$baseStem.heic');
        candidates.add('${parent.path}${Platform.pathSeparator}$baseStem.HEIC');
        candidates.add('${parent.path}${Platform.pathSeparator}$baseStem.jpg');
        candidates.add('${parent.path}${Platform.pathSeparator}$baseStem.jpeg');
      }
    }
    for (final cand in candidates) {
      if (File(cand).existsSync() && cand != convertedPath) {
        return cand;
      }
    }
  } catch (_) {}
  return null;
}

/// Picked file carrier that works across file_picker v12 (PlatformFile is
/// abstract now) and our own photo-picker bridges.
/// [readBytes] loads lazily to avoid marshalling multi-MB HEICs eagerly.
typedef PickedItem = ({
  String name,
  String? path,
  Uri? uri,
  Future<Uint8List> Function()? readBytes,
});

/// An intake input persisted to a local path and probed ahead of being
/// queued. Errors are held and rethrown where the in-order loop used to hit
/// them, so a failed lookahead never surfaces as an unhandled async error.
class _PreparedInput {
  const _PreparedInput(
    this.path, {
    this.probe,
    this.layers = const RequestedLayers(),
  }) : _probeError = null,
       _probeStack = null,
       _error = null,
       _stack = null;

  const _PreparedInput.failed(Object error, StackTrace stack)
    : path = null,
      probe = null,
      layers = const RequestedLayers(),
      _probeError = null,
      _probeStack = null,
      _error = error,
      _stack = stack;

  const _PreparedInput._probeFailed(this.path, Object error, StackTrace stack)
    : probe = null,
      layers = const RequestedLayers(),
      _probeError = error,
      _probeStack = stack,
      _error = null,
      _stack = null;

  /// Probe [path] off the UI isolate unless it is already queued ([skip]).
  /// [layers] is what the current settings add to a photo.
  static Future<_PreparedInput> prepare(
    String path, {
    required bool skip,
    RequestedLayers layers = const RequestedLayers(),
    String? explicitAppleLiveMoviePath,
  }) async {
    if (skip) return _PreparedInput(path, layers: layers);
    try {
      return _PreparedInput(
        path,
        probe: await ImportProbe.run(
          path,
          layers: layers,
          explicitAppleLiveMoviePath: explicitAppleLiveMoviePath,
        ),
        layers: layers,
      );
    } catch (error, stack) {
      return _PreparedInput._probeFailed(path, error, stack);
    }
  }

  /// Local input path; null when the picked file could not be read.
  final String? path;
  final ImportProbeResult? probe;

  /// The layers the settings asked for when [path] was prepared.
  final RequestedLayers layers;
  final Object? _probeError;
  final StackTrace? _probeStack;
  final Object? _error;
  final StackTrace? _stack;

  /// [path], or the error raised while resolving or persisting the input.
  String? pathOrThrow() {
    final error = _error;
    if (error != null) Error.throwWithStackTrace(error, _stack!);
    return path;
  }

  /// The probe for [path], run now if it was skipped as already queued.
  Future<ImportProbeResult> probeResult() async {
    final error = _probeError;
    if (error != null) Error.throwWithStackTrace(error, _probeStack!);
    return probe ?? await ImportProbe.run(path!, layers: layers);
  }
}

/// Layout traits reported by the host platform.
///
/// iOS 27 models a system "vertical bar" that can live on the leading or the
/// trailing edge (see `UITraitCollection.verticalBarEdge`); iPhone Duo reserves
/// its 84pt right inset for a trailing bar. The native side reports the
/// preferred edge, and the UI places its tool bar there when the matching safe
/// area is large enough. Unknown/unsupported platforms keep the regular
/// app-bar + bottom-bar layout.
class PlatformLayoutTraits {
  PlatformLayoutTraits._();

  static const _channel = MethodChannel('xdremux/platform-traits');

  /// One of `leading`, `trailing`, `unspecified`.
  static String verticalBarEdge = 'unspecified';

  /// Re-reads the traits; returns true when the reported edge changed.
  static Future<bool> refresh() async {
    if (!Platform.isIOS) return false;
    final previous = verticalBarEdge;
    try {
      final traits = await _channel.invokeMapMethod<String, dynamic>(
        'getLayoutTraits',
      );
      final edge = traits?['verticalBarEdge'];
      if (edge is String) verticalBarEdge = edge;
    } catch (_) {
      // Older iOS versions and non-iOS hosts simply have no vertical bar.
      verticalBarEdge = 'unspecified';
    }
    return verticalBarEdge != previous;
  }
}

// ---------------------------------------------------------------------------
// Background FFI helpers
//
// A closure handed to Isolate.run/BackgroundFfi.run must be created in a
// scope that cannot capture HomePageState. Dart closures capture their whole
// lexical context chain, so one instance-member reference inside any
// enclosing closure makes every nested isolate closure unsendable — and the
// first failure pins BackgroundFfi to the UI isolate for the rest of the
// session. These top-level wrappers receive only sendable arguments, which
// keeps the closures inside them sendable no matter where they are awaited.
// ---------------------------------------------------------------------------

Future<PhotoQueuePlanSnapshot> _refreshQueueOnBackground(
  List<QueueItem> queue,
  ConversionConfig config,
  String? fallbackDir,
) => Isolate.run(() {
  setUiLanguage(config.language);
  return buildPhotoQueuePlanSnapshot(queue, config, fallbackDir: fallbackDir);
}, debugName: 'photo-details-plan');

Future<Map<String, dynamic>> _planOutputOnBackground(
  String inputPath,
  RequestedLayers layers,
) => BackgroundFfi.run(
  () => XdRemuxFFI.planOutput(
    inputPath,
    outputMode: layers.outputMode,
    outputContainer: layers.outputContainer.wire,
    oppoCompatibility: RustConversionBackend.oppoCompatName(
      layers.outputMode != 'apple' ? layers.oppoCompat : 0,
    ),
    oppoCameraTail: RustConversionBackend.oppoCameraTailName(
      layers.outputContainer == OutputContainer.jpeg
          ? 255
          : (layers.outputMode != 'apple' ? layers.oppoCameraTail : 0),
    ),
    applePhotographicStyles: layers.styles,
    applePhotographicStyles3: layers.styles3,
    styles3Options: layers.styles3Options,
    applePortrait: layers.portrait,
  ),
  label: 'photo-admission-plan',
);

Future<Map<String, dynamic>> _verifyAppleLivePairOnBackground(
  String still,
  String movie,
) => BackgroundFfi.run(
  () => XdRemuxFFI.verifyAppleLivePair(still, movie),
  label: 'verify-apple-live',
);

Future<bool> _verifyGoogleMotionOutputOnBackground(
  String outputPath,
  String target,
) => BackgroundFfi.run(
  () => XdRemuxFFI.verifyGoogleMotionPhotoOutput(outputPath, target),
  label: 'verify-google-motion-output',
);

/// Whether [path] already is the requested still product.
///
/// Layer checks and OPPO/request qualification run together off the UI
/// isolate so reuse preflight does not plan the photo on the root isolate.
Future<bool> _requestedStillSatisfiedOnBackground(
  String path,
  RequestedLayers requested,
) => BackgroundFfi.run(() {
  final layersOk = requested.outputContainer == OutputContainer.jpeg
      ? XdRemuxFFI.verifyHdrJpegOutput(path)
      : XdRemuxFFI.carriesRequestedOutput(
          path,
          applePhotographicStyles: requested.styles,
          applePhotographicStyles3: requested.styles3,
          applePortrait: requested.portrait,
        );
  if (!layersOk) return false;
  try {
    return requested.planOf(path)['requestSatisfied'] == true;
  } catch (_) {
    return false;
  }
}, label: 'verify-requested-still');

Future<Map<String, dynamic>> _exportGoogleMotionPhotoOnBackground(
  String inputPath,
  String moviePath,
  String outputPath,
  String target,
  int jpegQuality,
) => BackgroundFfi.run(
  () => XdRemuxFFI.exportGoogleMotionPhoto(
    inputPath,
    moviePath,
    outputPath,
    target,
    jpegQuality: jpegQuality,
  ),
  label: 'export-google-motion',
);

Future<bool> _livePhotoOutputValidOnBackground(String candidate, bool bundle) =>
    BackgroundFfi.run(
      () => bundle
          ? XdRemuxFFI.livePhotoBundleValid(livePhotoBundleDir(candidate)!)
          : XdRemuxFFI.livePhotoPairValid(
              candidate,
              livePhotoMoviePath(candidate),
            ),
      label: 'verify-live-output',
    );

Future<bool> _livePhotoPairValidOnBackground(String still, String movie) =>
    BackgroundFfi.run(
      () => XdRemuxFFI.livePhotoPairValid(still, movie),
      label: 'verify-live-source',
    );

Future<Map<String, dynamic>> _pairAppleLiveMovieOnBackground(
  String outputPath,
  String moviePath, {
  required bool bundle,
}) => BackgroundFfi.run(
  () => XdRemuxFFI.pairAppleLiveMovie(outputPath, moviePath, bundle: bundle),
  label: 'pair-apple-live',
);

void main() {
  registerAppLicenses();
  runApp(const XdRemuxApp());
}

/// Product conversions run on Rust. A previously saved Swift engine selection
/// is discarded; Apple Photographic Styles and Portrait stay on the Rust path.
bool _sanitizeConfigForCapabilities(ConversionConfig config) {
  if (config.backend == ConversionBackend.rust) return false;
  config.backend = ConversionBackend.rust;
  return true;
}

class XdRemuxApp extends StatelessWidget {
  final OutputExportService? outputExportService;
  final bool? mobileGalleryPlatformOverride;

  const XdRemuxApp({
    super.key,
    this.outputExportService,
    this.mobileGalleryPlatformOverride,
  });

  @override
  Widget build(BuildContext context) {
    // Use Microsoft YaHei on Windows for proper CJK rendering; keep system
    // default on other platforms.
    final String? fontFamily = Platform.isWindows ? 'Microsoft YaHei' : null;
    return MaterialApp(
      title: 'XDRemux',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        fontFamily: fontFamily,
        colorScheme: ColorScheme.fromSeed(
          seedColor: const Color(0xFF2856D7),
          brightness: Brightness.light,
        ),
        useMaterial3: true,
        scaffoldBackgroundColor: const Color(0xFFF8F9FC),
        cardTheme: CardThemeData(
          elevation: 0,
          margin: EdgeInsets.zero,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(18),
          ),
        ),
        filledButtonTheme: FilledButtonThemeData(
          style: FilledButton.styleFrom(
            minimumSize: const Size(0, 48),
            padding: const EdgeInsets.symmetric(horizontal: 18),
          ),
        ),
        outlinedButtonTheme: OutlinedButtonThemeData(
          style: OutlinedButton.styleFrom(
            minimumSize: const Size(0, 48),
            padding: const EdgeInsets.symmetric(horizontal: 18),
          ),
        ),
      ),
      darkTheme: ThemeData(
        fontFamily: fontFamily,
        colorScheme: ColorScheme.fromSeed(
          seedColor: const Color(0xFF7C9AFF),
          brightness: Brightness.dark,
        ),
        useMaterial3: true,
        cardTheme: CardThemeData(
          elevation: 0,
          margin: EdgeInsets.zero,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(18),
          ),
        ),
        filledButtonTheme: FilledButtonThemeData(
          style: FilledButton.styleFrom(
            minimumSize: const Size(0, 48),
            padding: const EdgeInsets.symmetric(horizontal: 18),
          ),
        ),
        outlinedButtonTheme: OutlinedButtonThemeData(
          style: OutlinedButton.styleFrom(
            minimumSize: const Size(0, 48),
            padding: const EdgeInsets.symmetric(horizontal: 18),
          ),
        ),
      ),
      home: HomePage(
        outputExportService: outputExportService,
        mobileGalleryPlatformOverride: mobileGalleryPlatformOverride,
      ),
    );
  }
}

enum _QueueMenuAction {
  retryFailed,
  reconvertAll,
  clearCompleted,
  saveAllToGallery,
  minimizeToTray,
  clearQueue,
}

enum _PreflightSeverity { warning, blocking }

class _PreflightIssue {
  final _PreflightSeverity severity;
  final String title;
  final String? fileName;
  final String detail;

  const _PreflightIssue({
    required this.severity,
    required this.title,
    required this.detail,
    this.fileName,
  });

  bool get isBlocking => severity == _PreflightSeverity.blocking;

  String get displayText => fileName == null
      ? t('$title：$detail', '$title: $detail')
      : t('$fileName：$title（$detail）', '$fileName: $title ($detail)');
}

class _RoundPlanEvaluation {
  final bool batch;
  final bool explicitRerun;
  final PhotoQueuePlanSnapshot snapshot;
  final List<PhotoExecutionTask> tasks;
  final List<(QueueItem, PhotoItemPlan)> blockedItems;
  final List<_PreflightIssue> issues;
  final bool hasGlobalBlocking;
  final String fingerprint;

  const _RoundPlanEvaluation({
    required this.batch,
    required this.explicitRerun,
    required this.snapshot,
    required this.tasks,
    required this.blockedItems,
    required this.issues,
    required this.hasGlobalBlocking,
    required this.fingerprint,
  });

  bool get canRun => tasks.isNotEmpty && !hasGlobalBlocking;
  bool get hasBlockedItems => blockedItems.isNotEmpty;
  bool get hasWarnings => issues.any((issue) => !issue.isBlocking);
}

class _GallerySnapshotJob {
  _GallerySnapshotJob({
    required this.snapshot,
    required this.primary,
    required this.sourcePaths,
    required this.keys,
    required this.copyRequired,
  });

  final QueueItem snapshot;
  final String primary;
  final List<String> sourcePaths;
  final Set<String> keys;
  final bool copyRequired;
  final Completer<void> copyComplete = Completer<void>();
}

class _PreparedGallerySave {
  _PreparedGallerySave(this.item, this.scratch, [this.preparationError]);

  final QueueItem item;
  final Directory? scratch;
  final String? preparationError;
}

// ============================================================================
// HomePage
// ============================================================================

class HomePage extends StatefulWidget {
  final OutputExportService? outputExportService;
  final bool? mobileGalleryPlatformOverride;

  const HomePage({
    super.key,
    this.outputExportService,
    this.mobileGalleryPlatformOverride,
  });

  @override
  State<HomePage> createState() => HomePageState();
}

class HomePageState extends State<HomePage>
    with WidgetsBindingObserver
    implements PhotoDetailsHost {
  TransferDesktopLifecycle? _transferLifecycle;
  TransferController? _transfer;

  final List<QueueItem> _queue = [];
  PageStorageBucket _queueScroll = PageStorageBucket();
  ConversionConfig _config = ConversionConfig();
  String _statusText = t('就绪', 'Ready');
  String _currentFileName = '';
  int _currentConcurrency = 0;
  bool _isProcessing = false;
  final List<_PreflightIssue> _preflightIssues = <_PreflightIssue>[];
  String? _selectedItemId;
  final _enteringCards = <String>{};
  final _cardShifts = <String, Offset>{};
  final _cardUpdates = <String, ValueNotifier<int>>{};
  final _progressUpdates = ValueNotifier<int>(0);
  Timer? _progressTimer;
  final GlobalKey _rootKey = GlobalKey();

  String _version = '';
  BackendCapabilities _backendCapabilities =
      BackendCapabilities.forCurrentPlatform();
  Timer? _configSaveTimer;
  final OutputExportService _defaultOutputExports = OutputExportService();
  Future<void> _galleryWrites = Future<void>.value();
  final Map<String, List<Future<void>>> _pendingGallerySnapshots = {};
  bool _manualGallerySavePending = false;

  OutputExportService get _outputExports =>
      widget.outputExportService ?? _defaultOutputExports;

  bool get _isMobileGalleryPlatform =>
      widget.mobileGalleryPlatformOverride ??
      (Platform.isAndroid || Platform.isIOS);

  @override
  bool get showsMobileGallerySave => _isMobileGalleryPlatform;

  @override
  bool get photoPlanRefreshInProgress => _photoPlanRefreshInProgress;

  String _photoCardSlot(String itemId, {bool? narrow}) {
    final compact = narrow ?? (MediaQuery.sizeOf(context).width < 600);
    return compact ? '$itemId-narrow' : '$itemId-wide';
  }

  GlobalKey _photoCardKey(String itemId) =>
      _photoCardKeys.putIfAbsent(_photoCardSlot(itemId), GlobalKey.new);

  GlobalKey<QueuePhotoThumbnailState> _photoCardImageKey(String itemId) =>
      _photoCardImageKeys.putIfAbsent(
        _photoCardSlot(itemId),
        GlobalKey<QueuePhotoThumbnailState>.new,
      );

  void _forgetPhotoCard(String itemId) {
    _photoCardKeys.remove('$itemId-narrow');
    _photoCardKeys.remove('$itemId-wide');
    _photoCardImageKeys.remove('$itemId-narrow');
    _photoCardImageKeys.remove('$itemId-wide');
    _photoCardFocusNodes.remove(itemId)?.dispose();
    _cardUpdates.remove(itemId)?.dispose();
    _enteringCards.remove(itemId);
    _cardShifts.remove(itemId);
    if (_selectedItemId == itemId) _selectedItemId = null;
  }

  FocusNode _photoCardFocusNode(String itemId) =>
      _photoCardFocusNodes.putIfAbsent(itemId, FocusNode.new);
  Checkpoint? _checkpoint;
  PhotoExecutionRound? _activeRound;
  PhotoExecutionSchedule? _activeSchedule;
  PhotoExecutionRound? _lastCompletedRound;
  final ValueNotifier<int> _queueRevision = ValueNotifier<int>(0);
  bool _queueRevisionPending = false;
  PhotoQueuePlanSnapshot? _photoPlanSnapshot;
  String? _photoPlanSnapshotKey;
  final PhotoDetailsFlightController _photoDetailsFlight =
      PhotoDetailsFlightController();
  final Map<String, GlobalKey> _photoCardKeys = <String, GlobalKey>{};
  final Map<String, GlobalKey<QueuePhotoThumbnailState>> _photoCardImageKeys =
      <String, GlobalKey<QueuePhotoThumbnailState>>{};
  final Map<String, FocusNode> _photoCardFocusNodes = <String, FocusNode>{};
  bool _photoDetailsOpen = false;
  bool _photoPlanRefreshInProgress = false;
  int _photoDetailsGeneration = 0;
  String? _photoDetailsReturnFocusId;

  /// Most recent finished round, retained for diagnostics and scheduler
  /// tests. It is immutable round accounting; new rounds never mutate it.
  PhotoExecutionRound? get lastCompletedRound => _lastCompletedRound;
  final Map<String, Future<void>> _admissionChecks = <String, Future<void>>{};

  /// Android: app-specific external directory for output (scoped storage).
  String? _androidOutputDir;
  static const _dropChannel = MethodChannel('xdremux/drop');
  static const _batteryChannel = MethodChannel('xdremux/battery');

  /// Android: stream of media shared into the app while it is running.
  StreamSubscription<List<SharedMediaFile>>? _shareSubscription;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    TransferQueue.register(
      this,
      _acceptTransferInput,
      retainedInputs: () => {
        for (final item in _queue) ...[
          item.inputPath,
          ?item.appleLiveMoviePath,
        ],
      },
    );
    TransferQueue.addImportListener(_onTransferImportsChanged);
    PlatformLayoutTraits.refresh().then((_) {
      if (mounted) setState(() {});
    });
    _initAsync();
    _initDropChannel();
    _initShareIntake();
    NotificationService.init();
    ForegroundService.init();
    if (Platform.isWindows) {
      _transferLifecycle = TransferDesktopLifecycle(
        stop: () async {
          await _transfer?.stop();
        },
      );
      unawaited(_transferLifecycle!.register().catchError((_) {}));
      TrayService.init(
        onShowWindow: TrayService.showWindow,
        onExit: () => unawaited(_transferLifecycle!.exitApplication()),
      );
    }
    _checkForUpdate();
  }

  /// Silent GitHub Releases check; shows a SnackBar only when a newer
  /// version exists. Never blocks startup or reports errors.
  Future<void> _checkForUpdate() async {
    final update = await UpdateService.checkForUpdate();
    if (update == null || !mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        duration: const Duration(seconds: 10),
        content: Text(
          t(
            '发现新版本 ${update.releaseName}',
            'New version available: ${update.releaseName}',
          ),
        ),
        action: SnackBarAction(
          label: t('去下载', 'Download'),
          onPressed: () => launchUrl(
            Uri.parse(update.releaseUrl),
            mode: LaunchMode.externalApplication,
          ),
        ),
      ),
    );
  }

  Future<void> _initAsync() async {
    _config = await XdRemuxService.loadConfig();
    setUiLanguage(_config.language);
    _backendCapabilities = await XdRemuxService.getBackendCapabilities();
    // A previously saved Swift engine selection is discarded. Product
    // conversions stay on Rust.
    if (_sanitizeConfigForCapabilities(_config)) {
      _scheduleConfigSave();
    }
    try {
      _version = await XdRemuxService.getVersion();
    } catch (e) {
      _version = 'core error: $e';
    }
    // Mobile: resolve the app-scoped output directory.
    // Android: app-specific external storage. iOS: Documents/ (sandboxed).
    if (Platform.isAndroid) {
      try {
        final dir = await getExternalStorageDirectory();
        if (dir != null) {
          _androidOutputDir = dir.path;
          // Ensure the output subdirectory exists
          final outDir = Directory(
            '${dir.path}${Platform.pathSeparator}output',
          );
          if (!outDir.existsSync()) outDir.createSync(recursive: true);
          _androidOutputDir = outDir.path;
        }
      } catch (_) {}
    } else if (Platform.isIOS) {
      try {
        final dir = await getApplicationDocumentsDirectory();
        final outDir = Directory('${dir.path}${Platform.pathSeparator}output');
        if (!outDir.existsSync()) outDir.createSync(recursive: true);
        _androidOutputDir = outDir.path;
      } catch (_) {}
    }
    if (mounted) setState(() {});

    // M6: Check for resumable checkpoint
    await _checkForResumeCheckpoint();
  }

  /// Check if a previous incomplete checkpoint exists and prompt to resume.
  Future<void> _checkForResumeCheckpoint() async {
    await CheckpointService.discardUncommittedSave();
    final checkpoint = await CheckpointService.load();
    if (checkpoint == null) return;
    if (checkpoint.allSuccess) {
      // Previous run completed successfully; remove stale state and any
      // persistent picker copies left by an interrupted cleanup.
      await CheckpointService.delete();
      await CheckpointService.cleanupMaterializedInputs(checkpoint);
      return;
    }
    if (!mounted) return;

    // Show resume dialog
    final shouldResume = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => _ResumeCheckpointDialog(checkpoint: checkpoint),
    );

    if (shouldResume == true && mounted) {
      await _restoreFromCheckpoint(checkpoint);
    } else {
      // User declined or dismissed — discard old checkpoint and its private
      // picker copies as well.
      await CheckpointService.delete();
      await CheckpointService.cleanupMaterializedInputs(checkpoint);
    }
  }

  /// Restore queue state from a checkpoint.
  Future<void> _restoreFromCheckpoint(Checkpoint checkpoint) async {
    final existing = _queue.map((item) => item.inputPath).toSet();
    var restored = 0;
    var unavailable = 0;

    for (final cpItem in checkpoint.items) {
      if (existing.contains(cpItem.inputPath)) continue;
      if (!CheckpointService.isSourceUnchanged(cpItem)) {
        unavailable++;
        continue;
      }

      final restoredItem = CheckpointService.queueItemFromCheckpoint(
        cpItem,
        _config,
        fallbackId: _makeId(),
        fallbackDir: _androidOutputDir,
      );
      // Older dual-stream summaries lack the standalone MP4 layout.
      if (restoredItem.motionPhoto?.isDualStream == true &&
          cpItem.motionPhoto?['hasSeparatePrimaryVideo'] == null) {
        final summary = await MotionPhotoService.inspect(cpItem.inputPath);
        if (!mounted) return;
        if (summary == null) {
          unavailable++;
          continue;
        }
        restoredItem.motionPhoto = summary;
      }
      // Live Photo pairing provenance: a converted pair is only complete
      // when the sibling MOV still exists and its content identifier
      // matches the converted still. A missing/invalid MOV downgrades the
      // item to failed so the next batch run re-composes it.
      if ((restoredItem.status == QueueItemStatus.converted ||
              restoredItem.status == QueueItemStatus.skippedExisting) &&
          hasLivePhotoOutput(restoredItem)) {
        final movPath = livePhotoMoviePath(restoredItem.outputPath);
        final bundleDir = livePhotoBundleDir(restoredItem.outputPath);
        var pairOk = false;
        if (File(movPath).existsSync()) {
          try {
            pairOk = bundleDir != null
                ? XdRemuxFFI.livePhotoBundleValid(bundleDir)
                : XdRemuxFFI.livePhotoPairValid(
                    restoredItem.outputPath,
                    movPath,
                  );
            if (pairOk && restoredItem.preservesAppleLivePhoto) {
              pairOk = XdRemuxFFI.livePhotoPairValid(cpItem.inputPath, movPath);
            }
          } catch (_) {
            pairOk = false;
          }
        }
        if (!pairOk) {
          restoredItem.status = QueueItemStatus.failed;
          restoredItem.errorMessage = bundleDir != null
              ? t(
                  '实况包或配对校验未通过（metadata.plist 或配对内容损坏），请重新转换',
                  'Live Photo bundle failed verification (metadata.plist or paired content invalid); convert again',
                )
              : t(
                  '配对 MOV 缺失或与静帧不匹配，请重新转换',
                  'Paired MOV missing or mismatched with the still; please convert again',
                );
        }
      }
      _queue.add(restoredItem);
      existing.add(cpItem.inputPath);
      restored++;
    }

    for (final item in _queue) {
      if (item.status == QueueItemStatus.pending ||
          item.status == QueueItemStatus.failed ||
          item.status == QueueItemStatus.cancelled) {
        await _assessItemAdmission(item);
      }
      final plan = _buildCurrentPhotoPlan(item);
      _applyPhotoItemPlan(item, plan);
    }

    _checkpoint = checkpoint;
    _validateOutputPlans();
    _updateStatusText();
    setState(() {
      final message = StringBuffer(
        t(
          '已恢复 ${checkpoint.completedCount}/${checkpoint.items.length} 个文件的进度',
          'Restored progress for ${checkpoint.completedCount}/${checkpoint.items.length} files',
        ),
      );
      if (restored == 0 && unavailable > 0) {
        message.write(
          t(
            '；临时源文件已失效，请重新选择',
            '; temporary source files are gone, please re-select',
          ),
        );
      } else if (unavailable > 0) {
        message.write(
          t(
            '；$unavailable 个源文件不可用，已跳过',
            '; $unavailable source files unavailable, skipped',
          ),
        );
      }
      _currentFileName = message.toString();
    });
  }

  void _initDropChannel() {
    // Desktop-only: native window sends dropped file paths via MethodChannel.
    if (Platform.isAndroid || Platform.isIOS) return;
    _dropChannel.setMethodCallHandler((call) async {
      if (call.method == 'onFilesDropped') {
        final paths = List<String>.from(call.arguments as List);
        DropFileService.publish(paths);
        if (!DropFileService.workflowActive) {
          await _handleDrop(paths);
        }
      }
    });
  }

  /// Android: prompt the user to exempt the app from battery optimization
  /// if not already done. Without this, ColorOS and other OEM ROMs freeze
  /// the Dart VM in background even with a foreground service.
  Future<void> _checkBatteryOptimization() async {
    if (!Platform.isAndroid) return;
    try {
      final ignoring = await _batteryChannel.invokeMethod<bool>(
        'isIgnoringBatteryOptimizations',
      );
      if (ignoring == true) return;

      if (!mounted) return;
      await showDialog<void>(
        context: context,
        builder: (ctx) => AlertDialog(
          icon: const Icon(Icons.battery_saver),
          title: Text(
            t(
              '后台转换需要关闭电池限制',
              'Background conversion needs battery optimization off',
            ),
          ),
          content: Text(
            t(
              '切换到后台时，系统会冻结应用以省电，导致转换暂停。\n\n'
                  '需要完成两步设置：\n'
                  '1. 允许"忽略电池优化"（系统对话框）\n'
                  '2. 在"耗电行为控制"中设为"允许后台运行"（OPPO/一加/realme）',
              'When the app goes to the background, the system may freeze it to save power, pausing conversion.\n\n'
                  'Two steps are required:\n'
                  '1. Allow "Ignore battery optimizations" (system dialog)\n'
                  '2. Set "Allow background activity" under "Power consumption behavior" (OPPO/OnePlus/realme)',
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: Text(t('暂不', 'Not now')),
            ),
            TextButton(
              onPressed: () {
                Navigator.pop(ctx);
                _batteryChannel.invokeMethod<bool>('openOemBatterySettings');
              },
              child: Text(t('耗电行为控制', 'Power behavior')),
            ),
            FilledButton(
              onPressed: () {
                Navigator.pop(ctx);
                _batteryChannel.invokeMethod<bool>(
                  'requestIgnoreBatteryOptimizations',
                );
              },
              child: Text(t('忽略电池优化', 'Ignore battery optimizations')),
            ),
          ],
        ),
      );
    } catch (e) {
      debugPrint('[XDRemux][battery] check failed: $e');
    }
  }

  /// Android / iOS: accept HEIC files shared from the gallery or a file
  /// manager. On Android the plugin copies content-URI bytes into the app
  /// cache; on iOS the Share Extension copies them into the app group
  /// container. Either way incoming paths are plain local files the Rust
  /// FFI layer can read.
  void _initShareIntake() {
    if (!Platform.isAndroid && !Platform.isIOS && !PlatformX.isOhos) return;
    _shareSubscription = ReceiveSharingIntent.instance.getMediaStream().listen(
      (files) => _handleSharedMedia(files),
      onError: (Object e) =>
          debugPrint('[XDRemux][share] media stream error: $e'),
    );
    ReceiveSharingIntent.instance.getInitialMedia().then((files) async {
      await _handleSharedMedia(files);
      // Tell the plugin the cold-start payload was consumed so it isn't
      // delivered again on the next launch.
      await ReceiveSharingIntent.instance.reset();
    });
  }

  /// The CPF-Flutter receive_sharing_intent fork exposes `uri` on
  /// SharedMediaFile; the hosted package does not. Access it dynamically so
  /// one codebase compiles against both.
  static String? ohosSharedUriOf(SharedMediaFile file) {
    try {
      final v = (file as dynamic).uri;
      return v is String ? v : null;
    } on NoSuchMethodError {
      return null;
    }
  }

  /// OHOS share intake: the SharedRecord's file:// URI is not readable by
  /// dart:io; the EntryAbility bridge copies it into the app cache.
  static const _ohosShareChannel = MethodChannel('xdremux/share');
  static const _ohosGalleryChannel = MethodChannel('xdremux/gallery');

  Future<String?> _resolveOhosSharedUri(String uri) async {
    if (uri.isEmpty) return null;
    try {
      return await _ohosShareChannel.invokeMethod<String>('readSharedFile', {
        'uri': uri,
      });
    } catch (e) {
      debugPrint('[XDRemux][share] ohos uri resolve failed: $e ($uri)');
      return null;
    }
  }

  Future<void> _handleSharedMedia(List<SharedMediaFile> files) async {
    if (files.isEmpty || !mounted) return;
    final paths = <String>[];
    int ignored = 0;
    int unreadable = 0;
    for (final file in files) {
      // OHOS: the plugin puts the systemShare file:// URI in `uri` (path is
      // empty); copy it into the app cache via the native bridge first.
      final filePath = PlatformX.isOhos
          ? await _resolveOhosSharedUri(ohosSharedUriOf(file) ?? '')
          : file.path;
      if (filePath == null) {
        unreadable++;
        continue;
      }
      if (!isSupportedInputPath(filePath) && !isCompanionVideoPath(filePath)) {
        ignored++;
        continue;
      }
      try {
        final entity = await File(filePath).stat();
        if (entity.type == FileSystemEntityType.file && entity.size > 0) {
          paths.add(filePath);
        } else {
          unreadable++;
          debugPrint(
            '[XDRemux][share] not a readable file: $filePath '
            '(type=${entity.type}, size=${entity.size})',
          );
        }
      } catch (e) {
        unreadable++;
        debugPrint('[XDRemux][share] cannot read $filePath: $e');
      }
    }
    await _enqueuePaths(
      paths,
      verb: t('接收', 'Received'),
      ignored: ignored + unreadable,
    );
  }

  /// Folding, unfolding and rotation change the window metrics; the vertical
  /// bar edge can change with them, so re-read it instead of trusting the
  /// value from launch.
  @override
  void didChangeMetrics() {
    PlatformLayoutTraits.refresh().then((changed) {
      if (changed && mounted) setState(() {});
    });
  }

  @override
  void setState(VoidCallback fn) {
    super.setState(fn);
    if (_queueRevisionPending) return;
    _queueRevisionPending = true;
    scheduleMicrotask(() {
      _queueRevisionPending = false;
      if (mounted) _queueRevision.value++;
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _transferLifecycle?.dispose();
    TransferQueue.unregister(this);
    TransferQueue.removeImportListener(_onTransferImportsChanged);
    _configSaveTimer?.cancel();
    _progressTimer?.cancel();
    _shareSubscription?.cancel();
    _captureFocusNode.dispose();
    _queueRevision.dispose();
    _progressUpdates.dispose();
    for (final updates in _cardUpdates.values) {
      updates.dispose();
    }
    _photoDetailsFlight.dispose();
    for (final node in _photoCardFocusNodes.values) {
      node.dispose();
    }
    super.dispose();
  }

  void _scheduleConfigSave() {
    _configSaveTimer?.cancel();
    _configSaveTimer = Timer(const Duration(milliseconds: 500), () {
      XdRemuxService.saveConfig(_config);
    });
  }

  // ---------------------------------------------------------------------------
  // Queue management
  // ---------------------------------------------------------------------------

  bool get _canEditQueue =>
      !_isProcessing &&
      _activeConversions == 0 &&
      !TransferQueue.importing &&
      _queueIntakes == 0;

  /// Picker, share and drop intakes that are queued or still adding files.
  /// Probing runs off the UI isolate, so the queue stays interactive while an
  /// intake runs; editing and starting a conversion wait until it finishes.
  int _queueIntakes = 0;
  int _activeConversions = 0;
  Future<void> _queueIntakeTail = Future<void>.value();

  /// Runs queue intakes one at a time, so each one sees the files the
  /// previous one added when it filters duplicates.
  Future<T> _runQueueIntake<T>(Future<T> Function() intake) {
    // Count it at once; rebuild asynchronously (callers may run during
    // initState or a build).
    _queueIntakes++;
    final result = _queueIntakeTail
        .then((_) {
          if (mounted) setState(() {});
          return intake();
        })
        .whenComplete(() {
          _queueIntakes--;
          if (mounted) setState(() {});
        });
    _queueIntakeTail = result.then<void>(
      (_) {},
      onError: (Object _, StackTrace _) {},
    );
    return result;
  }

  // Queue actions are gated on TransferQueue.importing, which changes outside
  // this widget's state; rebuild so they re-enable when an import ends.
  void _onTransferImportsChanged() {
    if (mounted) setState(() {});
  }

  // Keep the start action enabled when there are pending items with
  // blockers, so the user can see the preflight explanation instead of a
  // mysteriously disabled button.
  bool get _canStart =>
      !TransferQueue.importing &&
      _queueIntakes == 0 &&
      _activeConversions == 0 &&
      !_isProcessing &&
      _queue.any(
        (item) =>
            item.status == QueueItemStatus.pending ||
            item.status == QueueItemStatus.failed ||
            item.status == QueueItemStatus.cancelled,
      );

  int get _totalFiles => _queue.length;

  int get _visibleTotalFiles => _activeRound?.stats.total ?? _totalFiles;

  int get _visibleProcessedCount =>
      _activeRound?.stats.finished ?? _processedCount;

  int get _processedCount =>
      _queue.where((item) => item.status.isTerminal).length;

  int get _pendingCount =>
      _queue.where((item) => item.status == QueueItemStatus.pending).length;

  int get _convertedCount =>
      _queue.where((item) => item.status == QueueItemStatus.converted).length;

  int get _skippedExistingCount => _queue
      .where((item) => item.status == QueueItemStatus.skippedExisting)
      .length;

  int get _skippedPolicyCount => _queue
      .where((item) => item.status == QueueItemStatus.skippedPolicy)
      .length;

  /// Ordinary Huawei HDR already displays in Photos, so it is skipped only
  /// when Photographic Styles is off. Styles uses the generic HEIC encode,
  /// which these files must be allowed to enter.
  (QueueItemStatus, String?) _huaweiHdrAdmission({
    required bool reportedHuaweiHdr,
    required bool portraitReady,
    required bool stylesRequested,
    bool motionPhoto = false,
  }) {
    return HuaweiPhotoPolicy.admission(
      huaweiHdr: reportedHuaweiHdr,
      portraitReady: portraitReady,
      stylesRequested: stylesRequested,
      motionPhoto: motionPhoto,
    );
  }

  String _admissionFingerprintFor(PhotoSettingsResolution resolution) => [
    requestedLayersFingerprintOf(resolution.effectiveConfig),
    'apple-pair:${resolution.hasAppleLivePair}',
    // The assessment outcome depends on how the pair is exported: the Google
    // motion exporter bypasses the still pipeline that request-level refusals
    // describe. Still-only and Google HEIC can share one layers fingerprint
    // under OPPO-compatible HEIC settings, so the mode must be part of the
    // key or a mode switch would reuse a stale verdict.
    'apple-mode:${resolution.appleLivePhotoMode.name}',
    'motion:${resolution.effectiveMotionPhotoMode.name}',
  ].join('|');

  PhotoAdmissionIssue? _admissionIssueFromPlan(Map<String, dynamic>? plan) {
    final refusal = planRefusal(plan);
    if (refusal == null) return null;
    return PhotoAdmissionIssue(
      refusal.kind == PlanRefusalKind.unusable
          ? PhotoAdmissionIssueKind.unusableSource
          : PhotoAdmissionIssueKind.requestUnsupported,
      refusal.message,
    );
  }

  void _applyAdmissionAssessment(
    QueueItem item,
    PhotoSettingsResolution resolution,
    Map<String, dynamic>? plan, {
    String? portraitReason,
  }) {
    final hadAdmissionIssue = item.admissionIssue != null;
    var issue = _admissionIssueFromPlan(plan);
    // Google HEIC repackages the original still. Google JPEG uses the same
    // HDR JPEG encoder as a static export, so its input restrictions apply.
    if (issue != null &&
        resolution.hasAppleLivePair &&
        resolution.appleLivePhotoMode == AppleLivePhotoMode.googleHeic &&
        issue.kind == PhotoAdmissionIssueKind.requestUnsupported) {
      issue = null;
    }
    final effective = resolution.effectiveConfig;
    if (effective.applePhotographicStyles3 &&
        effective.styles3Options.backend != Styles3Backend.auto &&
        issue?.kind != PhotoAdmissionIssueKind.unusableSource) {
      if (item.huaweiHdr || item.huaweiPortrait?['safeToTransform'] == true) {
        issue = PhotoAdmissionIssue(
          PhotoAdmissionIssueKind.requestUnsupported,
          t(
            '华为专用写入仅支持自动推理，请将摄影风格 3 改为自动。',
            'Use Auto for Styles 3 on Huawei-specific exports.',
          ),
        );
      } else if (effective.styles3Options.portable &&
          (resolution.preservesAppleLivePhoto ||
              (resolution.hasMotionPhoto &&
                  resolution.effectiveMotionPhotoMode ==
                      MotionPhotoMode.livePhotoPair))) {
        issue = PhotoAdmissionIssue(
          PhotoAdmissionIssueKind.requestUnsupported,
          t(
            'Portable 仅处理静帧。请选择仅静帧或将摄影风格 3 改为自动。',
            'Portable processes stills only. Select still only or set Styles 3 to Auto.',
          ),
        );
      }
    }
    if (issue == null && portraitReason != null) {
      issue = PhotoAdmissionIssue(
        PhotoAdmissionIssueKind.sourceCapability,
        portraitReason,
      );
    }
    item.admissionIssue = issue;

    if (issue != null) {
      if (item.status == QueueItemStatus.pending ||
          item.status == QueueItemStatus.failed ||
          item.status == QueueItemStatus.cancelled) {
        item.status = QueueItemStatus.failed;
        item.errorMessage = issue.message;
      }
      item.policyReason = null;
      return;
    }

    // Only a refusal created by admission planning may be cleared by a newer
    // assessment. An execution failure keeps its original error for retry.
    if (hadAdmissionIssue && item.status == QueueItemStatus.failed) {
      item.status = QueueItemStatus.pending;
      item.errorMessage = null;
      item.startedAt = null;
      item.finishedAt = null;
    }

    if (item.status != QueueItemStatus.pending &&
        item.status != QueueItemStatus.skippedPolicy) {
      return;
    }
    final portraitReady =
        item.huaweiPortrait != null &&
        item.huaweiPortrait!['safeToTransform'] == true;
    final stylesRequested =
        resolution.effectiveConfig.applePhotographicStyles ||
        resolution.effectiveConfig.applePhotographicStyles3;
    final admission =
        resolution.effectiveConfig.outputContainer == OutputContainer.jpeg ||
            item.hasAppleLivePair
        ? (QueueItemStatus.pending, null)
        : _huaweiHdrAdmission(
            reportedHuaweiHdr: item.huaweiHdr,
            portraitReady: portraitReady,
            stylesRequested: stylesRequested,
            motionPhoto: item.motionPhoto != null,
          );
    if (item.status == QueueItemStatus.pending ||
        item.status == QueueItemStatus.skippedPolicy) {
      item.status = admission.$1;
      item.policyReason = admission.$2;
      if (admission.$1 == QueueItemStatus.pending) {
        item.policyReason = null;
      }
    }
  }

  /// Re-run the core admission plan for the exact resolved per-photo request.
  /// The revision guard makes rapid successive edits commutative: only the
  /// newest probe may mutate the item, and preflight can wait for that probe.
  Future<void> _assessItemAdmission(
    QueueItem item, {
    Map<String, dynamic>? knownPlan,
    bool force = false,
  }) async {
    // Resolve without applying: a completed item keeps the concrete modes
    // that produced its output. Mutating them here would make a finished
    // Google single file look like an Apple Live pair that needs a MOV
    // whenever the inherited default changes after completion.
    final resolution = PhotoSettingsResolver.resolveForItem(_config, item);
    final layers = RequestedLayers.of(resolution.effectiveConfig);
    final fingerprint = _admissionFingerprintFor(resolution);
    if (!force &&
        item.admissionProbeFingerprint == fingerprint &&
        !item.admissionCheckInProgress) {
      return;
    }
    final revision = ++item.admissionCheckRevision;
    item.admissionCheckInProgress = true;
    if (mounted) setState(() {});

    Future<void> work() async {
      Map<String, dynamic>? plan = knownPlan;
      if (plan == null) {
        try {
          final inputPath = item.inputPath;
          final planLayers = degradeRequestedLayersForSource(
            layers,
            hasAppleLivePair: item.hasAppleLivePair,
            hdrKind: item.hdrKind,
            sourceStyles: item.sourceStyles,
            sourcePortrait: item.sourcePortrait,
          );
          plan = await _planOutputOnBackground(inputPath, planLayers);
        } catch (_) {
          plan = const <String, dynamic>{};
        }
      }
      if (revision != item.admissionCheckRevision) return;

      String? portraitReason;
      final wantsPortrait =
          resolution.effectiveConfig.applePortrait &&
          resolution.effectiveConfig.outputContainer == OutputContainer.heic &&
          !resolution.exportsGoogleMotionPhoto;
      if (wantsPortrait) {
        try {
          portraitReason = await _portraitRejection(item);
        } catch (_) {
          portraitReason = null;
        }
        if (revision != item.admissionCheckRevision) return;
      }
      _applyAdmissionAssessment(
        item,
        resolution,
        plan,
        portraitReason: portraitReason,
      );
      item.admissionProbeFingerprint = fingerprint;
    }

    final future = work();
    _admissionChecks[item.id] = future;
    try {
      await future;
    } finally {
      if (revision == item.admissionCheckRevision) {
        item.admissionCheckInProgress = false;
      }
      if (identical(_admissionChecks[item.id], future)) {
        _admissionChecks.remove(item.id);
      }
      if (mounted) setState(() {});
    }
  }

  Future<void> _waitForAdmissionChecks({String? itemId}) async {
    if (itemId != null) {
      final check = _admissionChecks[itemId];
      if (check != null) await check;
      return;
    }
    final checks = _admissionChecks.values.toList();
    if (checks.isNotEmpty) await Future.wait(checks);
  }

  void _syncHuaweiHdrPolicy() {
    var changed = false;
    for (final item in _queue) {
      if (!item.huaweiHdr) continue;
      final portraitReady =
          item.huaweiPortrait != null &&
          item.huaweiPortrait!['safeToTransform'] == true;
      if (portraitReady) continue;
      if (item.status != QueueItemStatus.pending &&
          item.status != QueueItemStatus.skippedPolicy) {
        continue;
      }
      final resolution = PhotoSettingsResolver.resolveForItem(_config, item);
      final (status, reason) = _huaweiHdrAdmission(
        reportedHuaweiHdr: true,
        portraitReady: false,
        stylesRequested:
            resolution.effectiveConfig.applePhotographicStyles ||
            resolution.effectiveConfig.applePhotographicStyles3,
        motionPhoto: item.motionPhoto != null,
      );
      if (item.status == status && item.policyReason == reason) continue;
      item.status = status;
      item.policyReason = reason;
      changed = true;
    }
    if (changed && mounted) setState(() {});
  }

  int get _skippedCount => _skippedExistingCount + _skippedPolicyCount;

  int get _failedCount =>
      _queue.where((item) => item.status == QueueItemStatus.failed).length;

  static bool _isFormatUnsupported(String? message) {
    if (message == null || message.isEmpty) return false;
    final lower = message.toLowerCase();
    return lower.contains('failed to locate lhdr') ||
        lower.contains('unsupported');
  }

  double get _progressFraction {
    final total = _visibleTotalFiles;
    if (total == 0) return 0.0;

    // Count fully completed files in the active round; outside a round this
    // falls back to the queue-wide summary shown on the cards.
    final round = _activeRound;
    final completed =
        round?.stats.finished ?? _convertedCount + _skippedCount + _failedCount;

    // Sum partial progress from the running items of this round.
    double partial = 0.0;
    for (final item in _queue) {
      if (round != null && !round.contains(item.id)) continue;
      final p = item.progress;
      if (p != null && item.status == QueueItemStatus.running) {
        if (p.total > 0) {
          partial += (p.current / p.total).clamp(0.0, 1.0);
        }
      }
    }

    return (completed + partial) / total;
  }

  void _updateStatusText() {
    if (_isProcessing) {
      // Show progress of the currently-active file.
      String label = t('转换中', 'Converting');
      for (final item in _queue) {
        if (item.status == QueueItemStatus.running) {
          final pl = item.progressLabel;
          if (pl.isNotEmpty) {
            label = pl;
          }
          break;
        }
      }
      setState(() => _statusText = label);
    } else if (_queue.isEmpty) {
      setState(() => _statusText = t('就绪', 'Ready'));
    } else if (_pendingCount > 0) {
      setState(() => _statusText = t('待转换', 'Pending'));
    } else if (_failedCount > 0) {
      setState(() => _statusText = t('完成(有失败)', 'Done (with failures)'));
    } else {
      setState(() => _statusText = t('完成', 'Done'));
    }
  }

  // ---------------------------------------------------------------------------
  // File selection
  // ---------------------------------------------------------------------------

  /// Resolve a file returned by Android's document picker to a real local
  /// path. Some OEM document providers return readable bytes but no usable
  /// filesystem path; keep a private app-cache copy for the Rust FFI layer in
  /// that case.
  Future<String?> _resolvePickedFile(PickedItem file, int index) async {
    // On Android, file_picker resolves content:// URIs by copying the file to
    // its own cache directory — and on OPPO/ColorOS that copy drops the EXIF
    // GPS block, so conversions lose location data. With all-files access we
    // first read the original file by its real filesystem path (GPS intact);
    // only fall back to the content-URI copy when no real path resolves.
    if (Platform.isAndroid) {
      // Reading the real filesystem path (to preserve GPS) only works with
      // MANAGE_EXTERNAL_STORAGE granted. Without it, the scoped-storage layer
      // lets File.exists() report true but the native Rust fs::read on that
      // path fails with Permission denied — so only take the real-path route
      // when all-files access is actually granted, and otherwise fall through
      // to a content-URI copy (readable via the picker's grant).
      final hasAllFiles = await allFilesAccessGranted();
      if (hasAllFiles) {
        final realPath = _resolveRealPathFromName(file.name);
        if (realPath != null) {
          debugPrint(
            '[XDRemux][file_picker] resolved ${file.name} to real path '
            '$realPath (GPS preserved)',
          );
          return realPath;
        }
      } else {
        debugPrint(
          '[XDRemux][file_picker] all-files access not granted; '
          'using content-URI copy for ${file.name}',
        );
      }
      // file_picker v12: `identifier` retired; the content/file URI is in
      // `uri` (identifier semantics were content:// on Android).
      final uri = file.uri;
      final identifier =
          uri != null && (uri.scheme == 'content' || uri.scheme == 'file')
          ? uri.toString()
          : null;
      if (identifier != null &&
          (identifier.startsWith('content://') ||
              identifier.startsWith('file://'))) {
        try {
          final cachedPath = await createPickedCachePath(
            await getTemporaryDirectory(),
            file.name,
            index,
          );
          const channel = MethodChannel('xdremux/file-import');
          final imported = await channel.invokeMethod<String?>(
            'importFromUri',
            {'uri': identifier, 'destPath': cachedPath},
          );
          if (imported != null && File(imported).existsSync()) {
            debugPrint(
              '[XDRemux][file_picker] re-imported ${file.name} from '
              'content URI to $imported',
            );
            return imported;
          }
          debugPrint(
            '[XDRemux][file_picker] content-URI re-import failed for '
            '${file.name}, falling back to file_picker path',
          );
        } catch (e) {
          debugPrint('[XDRemux][file_picker] content-URI re-import error: $e');
        }
      }
    }

    final pickedPath = file.path;
    if (pickedPath != null && pickedPath.isNotEmpty) {
      try {
        final entity = await File(pickedPath).stat();
        if (entity.type == FileSystemEntityType.file && entity.size > 0) {
          return pickedPath;
        }
        debugPrint(
          '[XDRemux][file_picker] path is not a readable file: '
          '$pickedPath (type=${entity.type}, size=${entity.size})',
        );
      } catch (e) {
        debugPrint(
          '[XDRemux][file_picker] returned path cannot be read: '
          '$pickedPath ($e)',
        );
      }
    }

    final bytes = await (file.readBytes?.call() ?? Future.value(Uint8List(0)));
    if (bytes.isEmpty) {
      debugPrint(
        '[XDRemux][file_picker] no usable path or bytes for '
        '${file.name} (uri=${file.uri})',
      );
      return null;
    }

    final cachedPath = await createPickedCachePath(
      await getTemporaryDirectory(),
      file.name,
      index,
    );
    await File(cachedPath).writeAsBytes(bytes, flush: true);
    debugPrint(
      '[XDRemux][file_picker] materialized ${file.name} '
      '(${bytes.length} bytes) at $cachedPath',
    );
    return cachedPath;
  }

  /// With MANAGE_EXTERNAL_STORAGE the app can read any file under
  /// /storage/emulated/0 by path. Try the standard camera/download locations
  /// for a HEIC whose display name we know; reading the real file preserves
  /// EXIF GPS that OPPO's content stream strips. Returns the real path if the
  /// file exists and is readable, else null.
  String? _resolveRealPathFromName(String? name) {
    if (name == null || name.isEmpty) return null;
    final lower = name.toLowerCase();
    if (!lower.endsWith('.heic') &&
        !lower.endsWith('.heif') &&
        !lower.endsWith('.jpg') &&
        !lower.endsWith('.jpeg')) {
      return null;
    }
    const bases = [
      '/storage/emulated/0/DCIM/Camera',
      '/storage/emulated/0/Pictures',
      '/storage/emulated/0/Download',
      '/storage/emulated/0/Pictures/XDRemux',
    ];
    for (final base in bases) {
      try {
        final f = File('$base/$name');
        if (f.existsSync() && f.lengthSync() > 0) {
          return f.path;
        }
      } catch (_) {
        // keep trying
      }
    }
    return null;
  }

  static const _photoPickerChannel = MethodChannel('xdremux/photo-picker');

  Future<void> _addFiles() async {
    if (!_canEditQueue) return;
    if (Platform.isIOS || PlatformX.isOhos) {
      final source = await showModalBottomSheet<_ImportSource>(
        context: context,
        useSafeArea: true,
        builder: (ctx) => SafeArea(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              ListTile(
                leading: const Icon(Icons.photo_library_outlined),
                title: Text(t('从相册选择', 'Choose from Photos')),
                subtitle: Text(
                  t(
                    '保留原始 HEIC、HDR 和深度数据',
                    'Keep original HEIC, HDR and depth data',
                  ),
                ),
                onTap: () => Navigator.pop(ctx, _ImportSource.photos),
              ),
              ListTile(
                leading: const Icon(Icons.folder_open_outlined),
                title: Text(t('从文件选择', 'Choose from files')),
                subtitle: Text(
                  t(
                    '打开“文件”App 或 iCloud Drive',
                    'Open the Files app or iCloud Drive',
                  ),
                ),
                onTap: () => Navigator.pop(ctx, _ImportSource.files),
              ),
            ],
          ),
        ),
      );
      if (source == null) return;
      if (source == _ImportSource.photos) {
        await _addFromPhotos();
        return;
      }
    }
    await _addFilesFromFiles();
  }

  Future<void> _addFromPhotos() async {
    try {
      // OHOS: PhotoViewPicker bridge with API-26 HEIC-original declaration
      // (preferredCompatibleMode=CURRENT); iOS uses the photo-picker channel.
      final rawPaths = PlatformX.isOhos
          ? await _ohosGalleryChannel.invokeMethod<List<dynamic>>('pickImages')
          : await _photoPickerChannel.invokeMethod<List<dynamic>>('pickPhotos');
      final paths = (rawPaths ?? []).whereType<String>().toList();
      if (paths.isEmpty) return;
      final files = paths
          .map(
            (path) => (
              name: path.split('/').last,
              path: path,
              uri: null,
              readBytes: null,
            ),
          )
          .toList();
      await ingestPickedFiles(files, source: 'photo_picker');
    } on PlatformException catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              t(
                '无法打开相册：${e.message ?? e.code}',
                'Cannot open Photos: ${e.message ?? e.code}',
              ),
            ),
          ),
        );
      }
    }
  }

  Future<void> _addFilesFromFiles() async {
    if (!_canEditQueue) return;

    // Android uses the system document picker (SAF), which grants temporary
    // access to the selected content URI. Do not request READ_MEDIA_IMAGES or
    // MANAGE_EXTERNAL_STORAGE here: both are optional for importing. Users
    // who need OPPO GPS preservation can enable "保留位置信息" in Settings;
    // gallery-save permission is requested only when saving an output.

    final picked = await FilePicker.pickFiles(
      type: FileType.custom,
      allowedExtensions: ['heic', 'heif', 'jpg', 'jpeg', 'mov', 'mp4'],
      // ignore: deprecated_member_use - multi-select still requires this flag
      allowMultiple: true,
    );

    if (picked.isEmpty) {
      debugPrint('[XDRemux][file_picker] picker returned nothing');
      if (mounted)
        setState(() => _currentFileName = t('未选择文件', 'No file selected'));
      return;
    }
    final files = picked
        .map(
          (file) => (
            name: file.name,
            path: file.path,
            uri: file.uri,
            readBytes: file.readAsBytes,
          ),
        )
        .toList();
    debugPrint(
      '[XDRemux][file_picker] returned ${files.length} file(s): '
      '${files.map((file) => '${file.name}|path=${file.path}|uri=${file.uri}').join('; ')}',
    );
    await ingestPickedFiles(files, source: 'file_picker');
  }

  /// Picked files resolved and probed ahead of the one being queued. Small:
  /// each probe holds a whole photo in memory while it parses it.
  static const _importLookahead = 3;

  /// Minimum interval between progress rebuilds while an intake runs.
  static const _intakeRefreshMs = 150;

  /// Builds the queue item for [effectivePath] from its import probe,
  /// including the Motion Photo policy that used to be applied after the
  /// item was queued.
  Future<QueueItem> _queueItemFromProbe(
    String effectivePath,
    ImportProbeResult probe, {
    required String? fallbackDir,
    String? queueId,
  }) async {
    final classification = probe.classification;
    final folderName = classification['folderName'] as String?;
    final appleLive = probe.appleLiveDiscovery;
    final appleLiveMoviePath = appleLive?['found'] == true
        ? appleLive!['moviePath'] as String?
        : null;
    final appleLivePairError =
        appleLive?['found'] != true &&
            (appleLive?['mismatch'] == true || appleLive?['conflict'] == true)
        ? appleLive!['errorMessage'] as String?
        : null;
    final hasAppleLive =
        appleLiveMoviePath != null && appleLiveMoviePath.isNotEmpty;
    final motion = probe.motionPhoto;
    final photoResolution = PhotoSettingsResolver.resolve(
      _config,
      hasAppleLivePair: hasAppleLive,
      hasMotionPhoto: motion != null,
    );
    final appleLiveMode = photoResolution.appleLivePhotoMode;
    final outputPath = photoResolution.effectiveConfig.outputPathFor(
      effectivePath,
      fallbackDir: fallbackDir,
      captureModeFolderName: folderName,
      appleLivePhotoMode: appleLiveMode,
      hasAppleLiveMovie: hasAppleLive,
      managedTransferLivePhoto: isTransferLivePhotoInput(
        effectivePath,
        appleLiveMoviePath,
      ),
    );

    // The intake probe starts before pairing is known and therefore may have
    // planned the still with the global request. Re-plan only when this
    // photo's resolved request differs; a quality-only difference is not part
    // of the fingerprint and deliberately reuses the probe.
    final layers = RequestedLayers.of(photoResolution.effectiveConfig);
    var plan = probe.plan;
    if (probe.requestFingerprint != requestedLayersFingerprint(layers)) {
      try {
        final planLayers = degradeRequestedLayersForSource(
          layers,
          hasAppleLivePair: probe.hasAppleLivePair,
          hdrKind: classification['hdrKind'] as String?,
          sourceStyles: classification['sourceStyles'] as int? ?? 0,
          sourcePortrait: classification['sourcePortrait'] == true,
        );
        plan = await _planOutputOnBackground(effectivePath, planLayers);
      } catch (_) {
        plan = const <String, dynamic>{};
      }
    }

    final huaweiReport = probe.huaweiReport;
    final reportedHuaweiHdr = huaweiReport['isHuaweiHdr'] == true;
    final huaweiPortrait = huaweiReport['huaweiPortrait'] is Map
        ? Map<String, dynamic>.from(huaweiReport['huaweiPortrait'] as Map)
        : null;
    final huaweiHasXtstyle = huaweiReport['hasXtstyle'] == true;
    final item = QueueItem(
      id: queueId ?? _makeId(),
      inputPath: effectivePath,
      outputPath: outputPath,
      outputPlanStatus: OutputPlanStatus.ready,
      captureModeKey: classification['modeKey'] as String?,
      captureModeFolderName: folderName,
      classificationStatus: classification['status'] as String?,
      hdrKind: classification['hdrKind'] as String?,
      sourceStyles: classification['sourceStyles'] as int? ?? 0,
      sourcePortrait: classification['sourcePortrait'] == true,
      family: classification['family'] as String?,
      huaweiHdr: reportedHuaweiHdr,
      huaweiHasXtstyle: huaweiHasXtstyle,
      huaweiPortrait: huaweiPortrait,
      appleLiveMoviePath: appleLiveMoviePath,
      appleLivePairError: appleLivePairError,
      appleLiveTimestampUs: (appleLive?['presentationTimestampUs'] as num?)
          ?.toInt(),
      appleLiveTimestampSource:
          appleLive?['presentationTimestampSource'] as String?,
      appleLivePhotoMode: appleLiveMode,
      motionPhotoMode: photoResolution.motionPhotoMode,
    );
    // Motion Photo detection is best-effort: a failed inspection leaves the
    // item a static photo.
    if (motion != null) item.motionPhoto = motion;
    await _assessItemAdmission(item, knownPlan: plan, force: true);
    _applyPhotoItemPlan(item, _buildCurrentPhotoPlan(item));
    return item;
  }

  /// Resolves, persists and probes one picked file. Never throws: failures
  /// are carried to the in-order loop and surface there as before.
  Future<_PreparedInput> _preparePickedInput(
    PickedItem file,
    int index, {
    required Set<String> queuedBefore,
    required RequestedLayers layers,
    String? explicitAppleLiveMoviePath,
  }) async {
    try {
      final resolvedPath = await _resolvePickedFile(file, index);
      if (resolvedPath == null) return const _PreparedInput(null);
      // file_picker and PHPicker both hand us an OS-cache path. Persist that
      // input before it enters the queue so it survives app restarts.
      final path = await CheckpointService.materializeTemporaryInput(
        resolvedPath,
        documentUri: file.uri,
      );
      return await _PreparedInput.prepare(
        path,
        skip: queuedBefore.contains(pickedInputBucket(path) ?? path),
        layers: layers,
        explicitAppleLiveMoviePath: explicitAppleLiveMoviePath,
      );
    } catch (error, stack) {
      return _PreparedInput.failed(error, stack);
    }
  }

  Future<void> ingestPickedFiles(
    List<PickedItem> files, {
    required String source,
  }) {
    if (TransferQueue.importing) {
      if (mounted)
        setState(
          () => _currentFileName = t(
            '输入文件正在处理，请稍后重新选择',
            'Input files are busy; select again after the current operation',
          ),
        );
      return Future<void>.value();
    }
    return TransferQueue.withAdmission(
      () => _runQueueIntake(() => _ingestPickedFilesNow(files, source: source)),
    );
  }

  Future<void> _ingestPickedFilesNow(
    List<PickedItem> files, {
    required String source,
  }) async {
    if (files.isEmpty) {
      if (mounted)
        setState(
          () => _currentFileName = t(
            '文件选择器未返回文件',
            'File picker returned no files',
          ),
        );
      return;
    }
    debugPrint(
      '[XDRemux][$source] returned ${files.length} file(s): '
      '${files.map((file) => '${file.name}|path=${file.path}|uri=${file.uri}').join('; ')}',
    );

    final existing = _queue
        .map((item) => pickedInputBucket(item.inputPath) ?? item.inputPath)
        .toSet();
    final queuedBefore = Set<String>.of(existing);
    // Read once per intake, so every file of a batch is judged by the same
    // settings even when the user changes them while files are picked.
    final layers = RequestedLayers.of(_config);
    int added = 0;
    int skipped = 0;
    int skippedExisting = 0;
    final unsupportedPortraitFiles = <QueueItem>[];
    final planRefusedFiles = <(QueueItem, PlanRefusal)>[];
    String? firstError;
    final stopwatch = Stopwatch()..start();
    var lastRefreshMs = 0;

    // Separate companion videos (.mov/.mp4) picked alongside stills so they
    // pair by ContentIdentifier instead of failing still classification.
    final stillFiles = <PickedItem>[];
    final pickedVideos = <PickedItem>[];
    for (final f in files) {
      final candidate = f.path ?? f.name;
      if (isCompanionVideoPath(candidate)) {
        pickedVideos.add(f);
      } else {
        stillFiles.add(f);
      }
    }
    final explicitMoviesByStem = <String, List<String>>{};
    for (var vi = 0; vi < pickedVideos.length; vi++) {
      final resolved = await _resolvePickedFile(pickedVideos[vi], vi);
      if (resolved == null) {
        skipped++;
        continue;
      }
      final materialized = await CheckpointService.materializeTemporaryInput(
        resolved,
      );
      final stem = normalizedFileStem(pickedVideos[vi].name);
      explicitMoviesByStem.putIfAbsent(stem, () => []).add(materialized);
    }
    final consumedMovieStems = <String>{};

    // Copy and probe a few files ahead on background isolates, but apply the
    // results strictly in picker order with the same decisions as before, so
    // queue order and duplicate/donor handling are unchanged.
    final prepared = List<Future<_PreparedInput>?>.filled(
      stillFiles.length,
      null,
    );
    Future<_PreparedInput> prepareAt(int i) => prepared[i] ??= () {
      final f = stillFiles[i];
      final stem = normalizedFileStem(f.name);
      final matchedMovies = explicitMoviesByStem[stem];
      final explicitMovie = matchedMovies != null && matchedMovies.length == 1
          ? matchedMovies.first
          : null;
      return _preparePickedInput(
        f,
        i,
        queuedBefore: queuedBefore,
        layers: layers,
        explicitAppleLiveMoviePath: explicitMovie,
      );
    }();

    for (var index = 0; index < stillFiles.length; index++) {
      for (
        var ahead = index;
        ahead < stillFiles.length && ahead < index + _importLookahead;
        ahead++
      ) {
        prepareAt(ahead);
      }
      final input = await prepareAt(index);
      prepared[index] = null;
      final path = input.pathOrThrow();
      if (path == null) {
        skipped++;
        continue;
      }
      final bucket = pickedInputBucket(path);
      if (existing.contains(bucket ?? path)) {
        if (bucket != null) {
          // An inbox import can hold input access while it waits for this
          // intake to finish. Queue disposal without waiting on that lock.
          unawaited(CheckpointService.cleanupSingleMaterializedInput(path));
        }
        continue;
      }

      try {
        String effectivePath = path;
        var probe = await input.probeResult();
        if (probe.isExistingStill) {
          final donor = _findOriginalDonorForConvertedFile(path);
          if (donor != null && !existing.contains(donor)) {
            debugPrint(
              '[XDRemux][reconvert] Auto-resolved converted file $path to donor $donor',
            );
            effectivePath = donor;
            probe = await ImportProbe.run(
              donor,
              checkConverted: false,
              layers: layers,
            );
          } else if (_config.skipExisting && probe.isRequestedOutput) {
            // Already the result the current settings ask for. A file that
            // only lacks a requested layer is queued below, like any other.
            skippedExisting++;
            continue;
          }
        }
        final item = await _queueItemFromProbe(
          effectivePath,
          probe,
          fallbackDir: _androidOutputDir,
        );
        if (item.status == QueueItemStatus.failed) {
          final refusal = _planRefusalForItem(item);
          if (refusal != null) {
            planRefusedFiles.add((item, refusal));
          } else {
            unsupportedPortraitFiles.add(item);
          }
        }
        _appendPhoto(item, stillFiles.length);
        final movie = item.appleLiveMoviePath;
        if (movie != null) {
          final stem = normalizedFileStem(stillFiles[index].name);
          if (explicitMoviesByStem[stem]?.contains(movie) == true) {
            consumedMovieStems.add(stem);
          }
        }
        existing.add(pickedInputBucket(effectivePath) ?? effectivePath);
        added++;
      } catch (e) {
        firstError ??= '$e';
        debugPrint('[XDRemux][$source] classify failed for $path: $e');
        if (mounted) {
          setState(() => _currentFileName = t('添加失败: $e', 'Add failed: $e'));
        }
      } finally {
        // Show cards as they are probed, without a rebuild per file.
        if (mounted &&
            stopwatch.elapsedMilliseconds - lastRefreshMs >= _intakeRefreshMs) {
          lastRefreshMs = stopwatch.elapsedMilliseconds;
          setState(
            () => _currentFileName = t(
              '正在添加 ${index + 1}/${stillFiles.length}…',
              'Adding ${index + 1}/${stillFiles.length}…',
            ),
          );
        }
      }
    }
    // Pair any standalone picked .mov/.mp4 with an already queued HEIC item.
    int pairedExisting = 0;
    for (final entry in explicitMoviesByStem.entries) {
      if (consumedMovieStems.contains(entry.key) || entry.value.length != 1) {
        continue;
      }
      final moviePath = entry.value.first;
      for (final item in _queue) {
        if (!item.inputPath.toLowerCase().endsWith('.heic') &&
            !item.inputPath.toLowerCase().endsWith('.heif')) {
          continue;
        }
        if (normalizedFileStem(item.inputPath) != entry.key ||
            isTransferLivePhotoInput(item.inputPath, item.appleLiveMoviePath)) {
          continue;
        }
        final verified = await _verifyAppleLivePairOnBackground(
          item.inputPath,
          moviePath,
        );
        if (verified['paired'] == true) {
          item.appleLiveMoviePath = moviePath;
          item.appleLivePairError = null;
          item.appleLiveTimestampUs =
              (verified['presentationTimestampUs'] as num?)?.toInt();
          item.appleLiveTimestampSource =
              verified['presentationTimestampSource'] as String?;
          await _replanItemAfterCapabilityChange(item);
          pairedExisting++;
          break;
        } else {
          item.appleLivePairError = verified['errorMessage'] as String?;
        }
      }
    }
    if (pairedExisting > 0) added += pairedExisting;
    debugPrint(
      '[XDRemux][$source] intake: $added of ${files.length} added in '
      '${stopwatch.elapsedMilliseconds} ms'
      '${BackgroundFfi.rootIsolateOnly ? ' (root isolate)' : ''}',
    );

    _preflightIssues.clear();
    _validateOutputPlans();
    _updateStatusText();
    if (!mounted) return;
    setState(() {
      final parts = <String>[];
      if (added > 0) parts.add(t('已添加 $added 个文件', 'Added $added files'));
      if (skippedExisting > 0)
        parts.add(
          t(
            '跳过 $skippedExisting 个无需转换',
            'Skipped $skippedExisting needing no conversion',
          ),
        );
      if (skipped > 0) parts.add(t('$skipped 个无法读取', '$skipped unreadable'));
      if (planRefusedFiles.isNotEmpty) {
        parts.add(
          t(
            '${planRefusedFiles.length} 个无法转换',
            '${planRefusedFiles.length} cannot be converted',
          ),
        );
      }
      if (firstError != null) parts.add(firstError);
      _currentFileName = parts.isEmpty
          ? t('未添加新文件', 'No new files added')
          : parts.join(t('，', ', '));
    });
    if (unsupportedPortraitFiles.isNotEmpty && mounted) {
      await _showPortraitImportRejection(unsupportedPortraitFiles);
    }
    if (planRefusedFiles.isNotEmpty && mounted) {
      await _showPlanRefusal(planRefusedFiles);
    }
    if (skippedExisting > 0 && mounted) {
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(
          SnackBar(
            content: Text(
              t(
                '$skippedExisting 个文件已是当前设置要生成的 HDR 照片，无需转换',
                '$skippedExisting files already are the HDR photos the current settings would produce and need no conversion',
              ),
            ),
          ),
        );
    }
  }

  PlanRefusal? _planRefusalForItem(QueueItem item) {
    final issue = item.admissionIssue;
    if (issue == null ||
        issue.kind == PhotoAdmissionIssueKind.sourceCapability) {
      return null;
    }
    return PlanRefusal(
      issue.kind == PhotoAdmissionIssueKind.unusableSource
          ? PlanRefusalKind.unusable
          : PlanRefusalKind.request,
      item.errorMessage ?? issue.message,
    );
  }

  Future<String?> _portraitRejection(QueueItem item) async {
    if (item.huaweiHdr || item.huaweiPortrait != null) return null;
    final report = await XdRemuxService.diagnosePortrait(item.inputPath);
    return switch (report['portraitRejection']) {
      'oppo-edited-no-depth' => t(
        '这张 OPPO 相册编辑版没有保留原始景深。请使用相机原图，或关闭「人像模式」继续转换 HDR。',
        'This OPPO Gallery edit has no original depth data. Use the camera original or turn off Portrait Mode to convert HDR.',
      ),
      'oppo-no-depth' => t(
        '这张照片缺少原始景深。请使用人像原图，或关闭「人像模式」继续转换 HDR。',
        'This photo has no original depth data. Use the original portrait or turn off Portrait Mode to convert HDR.',
      ),
      'oppo-portrait-depth-truncated' => t(
        '这张 OPPO 人像的景深数据不完整或已损坏。请使用相机原图，或关闭「人像模式」继续转换 HDR。',
        'This OPPO portrait has incomplete or damaged depth data. Use the camera original or turn off Portrait Mode to convert HDR.',
      ),
      _ => null,
    };
  }

  /// Names the photos the core will not convert and why. They stay in the
  /// queue as failed, so a retry after changing the settings converts them.
  Future<void> _showPlanRefusal(List<(QueueItem, PlanRefusal)> items) async {
    if (!mounted) return;
    final shown = items
        .take(8)
        .map((entry) => '${entry.$1.fileName}\n${entry.$2.message}');
    final more = items.length - 8;
    final settingsMayHelp = items.any(
      (entry) => entry.$2.kind == PlanRefusalKind.request,
    );
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        scrollable: true,
        title: Text(t('以下照片不会转换', 'These photos will not be converted')),
        content: Text(
          [
            ...shown,
            if (more > 0) t('还有 $more 个文件', 'and $more more files'),
            if (settingsMayHelp)
              t(
                '它们已保留在队列中，调整设置后可以重试。',
                'They stay in the queue; retry after changing the settings.',
              ),
          ].join('\n\n'),
        ),
        actions: [
          FilledButton(
            onPressed: () => Navigator.pop(ctx),
            child: Text(t('知道了', 'Got it')),
          ),
        ],
      ),
    );
  }

  Future<void> _showPortraitImportRejection(List<QueueItem> items) async {
    if (!mounted) return;
    final shown = items
        .take(8)
        .map((item) => '${item.fileName}\n${item.errorMessage}');
    final more = items.length - 8;
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        scrollable: true,
        title: Text(t('无法启用人像模式', 'Cannot enable Portrait Mode')),
        content: Text(
          [
            ...shown,
            if (more > 0) t('还有 $more 个文件', 'and $more more files'),
          ].join('\n\n'),
        ),
        actions: [
          FilledButton(
            onPressed: () => Navigator.pop(ctx),
            child: Text(t('知道了', 'Got it')),
          ),
        ],
      ),
    );
  }

  String? _findOriginalDonorForConvertedFile(String convertedPath) {
    return findOriginalDonorForConvertedFile(
      convertedPath,
      customSuffix: _config.fileNameSuffix,
    );
  }

  void _applyPhotoItemPlan(QueueItem item, PhotoItemPlan plan) {
    // Completed outputs keep the concrete modes that produced them. A later
    // inherited default must not make a completed Google single file look
    // like an Apple Live pair merely because the next run would use that mode.
    final publishedResult =
        item.status == QueueItemStatus.converted ||
        item.status == QueueItemStatus.skippedExisting;
    if (!publishedResult) {
      item.applyPhotoSettingsResolution(plan.resolution);
    }
    item.outputPath = plan.outputPath;
    item.outputPlanStatus = outputPlanStatusFor(plan);
  }

  PhotoItemPlan _buildCurrentPhotoPlan(
    QueueItem item, {
    bool forceRerun = false,
  }) {
    return buildPhotoItemPlan(
      item,
      _config,
      fallbackDir: _androidOutputDir,
      forceRerun: forceRerun || item.redoPending,
    );
  }

  /// Pairing/unpairing changes the source capabilities, so admission must be
  /// evaluated again even when the requested layer fingerprint is unchanged.
  Future<void> _replanItemAfterCapabilityChange(QueueItem item) async {
    await _assessItemAdmission(item, force: true);
    final plan = _buildCurrentPhotoPlan(item);
    _applyPhotoItemPlan(item, plan);
  }

  String _currentPhotoPlanSnapshotKey() {
    return jsonEncode({
      'config': _config.toJson(),
      'fallbackDir': _androidOutputDir,
      'items': [
        for (final item in _queue)
          {
            'id': item.id,
            'inputPath': item.inputPath,
            'appleLiveMoviePath': item.appleLiveMoviePath,
            'status': item.status.name,
            'redoPending': item.redoPending,
            'completedTarget': item.completedTarget?.name,
            'completedAppleLivePhotoMode':
                item.completedAppleLivePhotoMode?.name,
            'completedMotionPhotoMode': item.completedMotionPhotoMode?.name,
            'publishedOutputPaths': item.publishedOutputPaths,
            'photoOptions': item.photoOptions?.toJson(),
            'appleLivePhotoModeOverride': item.appleLivePhotoModeOverride?.name,
            'motionPhotoModeOverride': item.motionPhotoModeOverride?.name,
            'admissionCheckInProgress': item.admissionCheckInProgress,
            'admissionIssue': item.admissionIssue?.toJson(),
            'motionPhoto': item.motionPhoto == null
                ? null
                : {
                    'streamCount': item.motionPhoto!.streamCount,
                    'hasSeparatePrimaryVideo':
                        item.motionPhoto!.hasSeparatePrimaryVideo,
                  },
          },
      ],
    });
  }

  void _cachePhotoPlanSnapshot(PhotoQueuePlanSnapshot snapshot) {
    _photoPlanSnapshot = snapshot;
    _photoPlanSnapshotKey = _currentPhotoPlanSnapshotKey();
  }

  /// Refresh every visible output diagnostic from the artifact-aware queue
  /// snapshot. Active-round items are deliberately left untouched so their
  /// confirmed paths and modes cannot be rewritten by later global edits.
  void _validateOutputPlans() {
    final snapshot = buildPhotoQueuePlanSnapshot(
      _queue,
      _config,
      fallbackDir: _androidOutputDir,
      forceRerunIds: {
        for (final item in _queue)
          if (item.redoPending) item.id,
      },
    );
    _cachePhotoPlanSnapshot(snapshot);
    _applyPlanSnapshotToQueue(snapshot);
  }

  void _markTerminalItemForRedo(QueueItem item) {
    item.markTerminalForRedo();
  }

  void _reassessAndReplanItem(
    QueueItem item, {
    bool force = false,
    void Function()? afterPersist,
  }) {
    unawaited(
      _assessItemAdmission(item, force: force).then((_) {
        if (!mounted) return;
        setState(() {
          final plan = _buildCurrentPhotoPlan(item);
          _applyPhotoItemPlan(item, plan);
          _validateOutputPlans();
        });
        _syncCheckpointQueueItems();
        afterPersist?.call();
      }),
    );
  }

  /// B2/B3 production edit entry: mutate the conversion-options group for
  /// exactly [itemId]. The first edit snapshots the current global defaults
  /// inside that item; merely reading a plan never creates this override.
  @override
  bool updatePhotoOptionsForItem(
    String itemId,
    PhotoOptions Function(PhotoOptions options) update,
  ) {
    if (!_canEditQueue) return false;
    final item = _queueItemById(itemId);
    if (item == null) return false;
    final current = item.photoOptions ?? PhotoOptions.fromConfig(_config);
    final updated = update(current);
    if (updated == current) return true;
    setState(() {
      item.photoOptions = updated;
      _markTerminalItemForRedo(item);
      final plan = _buildCurrentPhotoPlan(item);
      _applyPhotoItemPlan(item, plan);
      _validateOutputPlans();
    });
    _persistQueueEditCheckpoint();
    _reassessAndReplanItem(item);
    return true;
  }

  /// Restore inheritance for all per-photo settings of exactly [itemId].
  /// A no-op reset leaves the item untouched; resetting a completed custom
  /// output is an explicit redo intent, while its old files stay protected.
  @override
  bool resetPhotoSettingsForItem(String itemId) {
    if (!_canEditQueue) return false;
    final item = _queueItemById(itemId);
    if (item == null || !item.hasCustomPhotoSettings) return false;
    setState(() {
      item.resetPhotoSettings();
      _markTerminalItemForRedo(item);
      final plan = _buildCurrentPhotoPlan(item);
      _applyPhotoItemPlan(item, plan);
      _validateOutputPlans();
    });
    _persistQueueEditCheckpoint();
    _reassessAndReplanItem(item, force: true);
    return true;
  }

  @override
  bool setMotionPhotoModeForItem(String itemId, MotionPhotoMode mode) {
    if (!_canEditQueue) return false;
    final item = _queueItemById(itemId);
    if (item == null || item.motionPhoto == null) return false;
    if (item.motionPhotoModeOverride == mode) return true;
    _changeMotionMode(item, mode);
    return true;
  }

  @override
  bool clearMotionPhotoModeOverrideForItem(String itemId) {
    if (!_canEditQueue) return false;
    final item = _queueItemById(itemId);
    if (item == null || item.motionPhotoModeOverride == null) return false;
    setState(() {
      item.clearMotionPhotoModeOverride();
      _markTerminalItemForRedo(item);
      final plan = _buildCurrentPhotoPlan(item);
      _applyPhotoItemPlan(item, plan);
      _validateOutputPlans();
    });
    _persistQueueEditCheckpoint();
    _reassessAndReplanItem(item);
    return true;
  }

  @override
  bool setAppleLivePhotoModeForItem(String itemId, AppleLivePhotoMode mode) {
    if (!_canEditQueue) return false;
    final item = _queueItemById(itemId);
    if (item == null || !item.hasAppleLivePair) return false;
    if (item.appleLivePhotoModeOverride ==
        AppleLivePhotoModeSelection.fromMode(mode)) {
      return true;
    }
    _changeAppleLiveMode(item, mode);
    return true;
  }

  @override
  bool clearAppleLivePhotoModeOverrideForItem(String itemId) {
    if (!_canEditQueue) return false;
    final item = _queueItemById(itemId);
    if (item == null || item.appleLivePhotoModeOverride == null) return false;
    setState(() {
      item.clearAppleLivePhotoModeOverride();
      _markTerminalItemForRedo(item);
      final plan = _buildCurrentPhotoPlan(item);
      _applyPhotoItemPlan(item, plan);
      _validateOutputPlans();
    });
    _persistQueueEditCheckpoint();
    _reassessAndReplanItem(item, force: true);
    return true;
  }

  @override
  bool followOutputTargetForAppleLivePhotoItem(String itemId) {
    if (!_canEditQueue) return false;
    final item = _queueItemById(itemId);
    if (item == null || !item.hasAppleLivePair) return false;
    if (item.appleLivePhotoModeOverride ==
        AppleLivePhotoModeSelection.followOutputTarget) {
      return true;
    }
    setState(() {
      item.followOutputTargetForAppleLivePhoto();
      _markTerminalItemForRedo(item);
      final plan = _buildCurrentPhotoPlan(item);
      _applyPhotoItemPlan(item, plan);
      _validateOutputPlans();
    });
    _persistQueueEditCheckpoint();
    _reassessAndReplanItem(item, force: true);
    return true;
  }

  void _changeMotionMode(QueueItem item, MotionPhotoMode? mode) {
    if (mode == null || !_canEditQueue) return;
    setState(() {
      item.overrideMotionPhotoMode(mode);
      _markTerminalItemForRedo(item);
      final plan = _buildCurrentPhotoPlan(item);
      _applyPhotoItemPlan(item, plan);
      _validateOutputPlans();
    });
    _persistQueueEditCheckpoint();
    _reassessAndReplanItem(item);
  }

  void _changeAppleLiveMode(QueueItem item, AppleLivePhotoMode? mode) {
    if (mode == null || !_canEditQueue) return;
    setState(() {
      item.overrideAppleLivePhotoMode(mode);
      if (item.status != QueueItemStatus.running) {
        _markTerminalItemForRedo(item);
      }
      final plan = _buildCurrentPhotoPlan(item);
      _applyPhotoItemPlan(item, plan);
      _validateOutputPlans();
    });
    _persistQueueEditCheckpoint();
    _reassessAndReplanItem(
      item,
      force: true,
      afterPersist: () {
        if (isTransferLivePhotoInput(item.inputPath, item.appleLiveMoviePath)) {
          _saveTransferQueue().catchError((Object _) {
            if (mounted) {
              ScaffoldMessenger.of(context).showSnackBar(
                SnackBar(
                  content: Text(t('无法保存队列设置', 'Could not save queue settings')),
                ),
              );
            }
          });
        }
      },
    );
  }

  void _refreshOutputPaths({bool refreshAll = false}) {
    _preflightIssues.clear();
    final admissionChecks = <Future<void>>[];
    for (int i = 0; i < _queue.length; i++) {
      final item = _queue[i];
      if (_activeRound?.contains(item.id) == true) continue;
      if (item.status == QueueItemStatus.running) continue;
      if (refreshAll ||
          item.status == QueueItemStatus.pending ||
          item.status == QueueItemStatus.failed ||
          item.status == QueueItemStatus.cancelled) {
        final plan = _buildCurrentPhotoPlan(item);
        _applyPhotoItemPlan(item, plan);
        if (item.admissionProbeFingerprint !=
            _admissionFingerprintFor(plan.resolution)) {
          admissionChecks.add(_assessItemAdmission(item));
        }
      }
    }
    _validateOutputPlans();
    if (mounted) setState(() {});
    if (admissionChecks.isNotEmpty) {
      unawaited(
        Future.wait(admissionChecks).then((_) {
          if (!mounted) return;
          _refreshOutputPaths();
        }),
      );
    }
  }

  // ---------------------------------------------------------------------------
  // Conversion preflight and execution
  // ---------------------------------------------------------------------------

  QueueItem? _queueItemById(String id) {
    for (final item in _queue) {
      if (item.id == id) return item;
    }
    return null;
  }

  bool _roundSelectableStatus(QueueItemStatus status) =>
      status == QueueItemStatus.pending ||
      status == QueueItemStatus.failed ||
      status == QueueItemStatus.cancelled;

  void _applyPlanSnapshotToQueue(
    PhotoQueuePlanSnapshot snapshot, {
    bool notifyChanges = false,
  }) {
    for (final item in _queue) {
      if (_activeRound?.contains(item.id) == true) continue;
      final plan = snapshot.byItemId[item.id];
      if (plan == null) continue;
      final before = item.outputPlanStatus;
      _applyPhotoItemPlan(item, plan);
      if (notifyChanges && before != item.outputPlanStatus) {
        _cardUpdates[item.id]?.value++;
      }
    }
  }

  String _planBlockTitle(PhotoPlanBlock block, QueueItem item) {
    if (block.kind == PhotoPlanBlockKind.admissionBlocked) {
      final message = item.admissionIssue?.message ?? block.message;
      final separator = message.indexOf('：');
      if (separator > 0) return message.substring(0, separator);
      return t(
        '当前设置无法应用于这张照片',
        'The current settings cannot be applied to this photo',
      );
    }
    return switch (block.kind) {
      PhotoPlanBlockKind.inputMissing => t('输入文件不可用', 'Input file unavailable'),
      PhotoPlanBlockKind.unsupportedInput => t(
        '输入格式不支持',
        'Unsupported input format',
      ),
      PhotoPlanBlockKind.admissionChecking => t(
        '仍在检查设置',
        'Settings are still being checked',
      ),
      PhotoPlanBlockKind.admissionBlocked => t(
        '当前设置无法应用',
        'Settings cannot be applied',
      ),
      PhotoPlanBlockKind.outputIsInput => t(
        '输出会覆盖原图',
        'Output would overwrite the original',
      ),
      PhotoPlanBlockKind.outputParentIsFile => t(
        '输出路径不可用',
        'Output path unavailable',
      ),
      PhotoPlanBlockKind.duplicateOutput => t('输出路径冲突', 'Output path conflict'),
      PhotoPlanBlockKind.protectedInput => t(
        '输出会覆盖另一输入',
        'Output would overwrite another input',
      ),
      PhotoPlanBlockKind.protectedOutput => t(
        '输出会覆盖已有成品',
        'Output would overwrite a published result',
      ),
    };
  }

  String _planBlockDetail(PhotoPlanBlock block) {
    final otherName = block.otherItemId == null
        ? null
        : _queueItemById(block.otherItemId!)?.fileName;
    final base = switch (block.kind) {
      PhotoPlanBlockKind.inputMissing => t(
        '文件不存在或临时源已失效。请重新添加该文件。',
        'File does not exist or the temporary source is gone. Re-add the file.',
      ),
      PhotoPlanBlockKind.unsupportedInput => t(
        '仅支持 HEIC / HEIF / JPEG 文件。',
        'Only HEIC / HEIF / JPEG files are supported.',
      ),
      PhotoPlanBlockKind.admissionChecking => t(
        '请等待这张照片的最新设置检查完成。',
        'Wait for the latest settings check for this photo to finish.',
      ),
      PhotoPlanBlockKind.admissionBlocked => block.message,
      PhotoPlanBlockKind.outputIsInput => t(
        '输出路径指向原始照片或实况视频。',
        'The output path points at the original photo or Live Photo video.',
      ),
      PhotoPlanBlockKind.outputParentIsFile => t(
        '输出路径的上一级不是文件夹。',
        'The parent of the output path is not a directory.',
      ),
      PhotoPlanBlockKind.duplicateOutput => t(
        '它与 ${otherName ?? '另一张照片'} 会写入同一路径。',
        'It writes to the same path as ${otherName ?? 'another photo'}.',
      ),
      PhotoPlanBlockKind.protectedInput => t(
        '它会覆盖 ${otherName ?? '另一张照片'} 的原始文件。',
        'It would overwrite the original file of ${otherName ?? 'another photo'}.',
      ),
      PhotoPlanBlockKind.protectedOutput => t(
        '它会覆盖 ${otherName ?? '另一张照片'} 已发布的成品。',
        'It would overwrite a published result of ${otherName ?? 'another photo'}.',
      ),
    };
    if (block.path == null || block.path!.isEmpty) return base;
    return '$base\n${block.path}';
  }

  /// Verify how the artifacts already on disk relate to one planned
  /// conversion. Preflight and execution share exactly this logic so a skip
  /// decision can never diverge between what was confirmed and what runs:
  ///
  /// - nothing-to-write inputs classify [PhotoReuseClass.inPlaceSatisfied];
  /// - reuse requires every artifact to exist, to verify against the request
  ///   and to be attributed to this item by the publication record. Content
  ///   validity alone never suffices: a same-named foreign pair is not this
  ///   task's product even when it is internally consistent;
  /// - anything else with occupied target paths is [PhotoReuseClass.overwriteRequired]
  ///   and may only be written with overwrite authorization;
  /// - unoccupied targets are [PhotoReuseClass.clean].
  Future<PhotoReuseClass> _assessReuseEligibility(
    QueueItem item,
    PhotoItemPlan plan, {
    required bool forceRerun,
  }) async {
    final resolution = plan.resolution;
    final exportsGoogleMotionPhoto = resolution.exportsGoogleMotionPhoto;
    final preservesAppleLivePhoto = resolution.preservesAppleLivePhoto;
    final effectiveMotionPhotoMode = resolution.effectiveMotionPhotoMode;
    final runConfig = plan.effectiveConfig.copy();
    if (preservesAppleLivePhoto) {
      runConfig.outputMode = OutputMode.apple;
      runConfig.outputContainer = OutputContainer.heic;
    }
    final skipOn = runConfig.skipExisting && !forceRerun;
    runConfig.backend = ConversionBackend.rust;
    final inputPath = plan.inputPath;
    final outputPath = livePhotoFlatPath(plan.outputPath);
    final isJpegContainer =
        runConfig.outputContainer == OutputContainer.jpeg ||
        (item.hasAppleLivePair && exportsGoogleMotionPhoto);

    final requested = degradeRequestedLayersForSource(
      RequestedLayers.of(runConfig),
      hasAppleLivePair: item.hasAppleLivePair && !exportsGoogleMotionPhoto,
      hdrKind: item.hdrKind,
      sourceStyles: item.sourceStyles,
      sourcePortrait: item.sourcePortrait,
    );

    if (exportsGoogleMotionPhoto) {
      final occupied = File(outputPath).existsSync();
      if (!occupied) return PhotoReuseClass.clean;
      if (!skipOn) return PhotoReuseClass.overwriteRequired;
      final target = plan.appleLivePhotoMode.rustTarget;
      final valid =
          target != null &&
          await _verifyGoogleMotionOutputOnBackground(outputPath, target);
      final provenance = item.publishedOutputPaths.contains(outputPath);
      return valid && provenance
          ? PhotoReuseClass.reusable
          : PhotoReuseClass.overwriteRequired;
    }

    final producesLivePair =
        preservesAppleLivePhoto ||
        (!isJpegContainer &&
            item.motionPhoto != null &&
            effectiveMotionPhotoMode == MotionPhotoMode.livePhotoPair);
    final writesMotionArtifacts =
        item.motionPhoto != null &&
        effectiveMotionPhotoMode != MotionPhotoMode.still;
    final checkDestination =
        isJpegContainer || item.hasAppleLivePair || writesMotionArtifacts;
    final candidate = producesLivePair && runConfig.livePhotoBundle
        ? livePhotoBundledPath(outputPath)
        : outputPath;

    if (skipOn &&
        !checkDestination &&
        await _requestedStillSatisfiedOnBackground(inputPath, requested)) {
      return PhotoReuseClass.inPlaceSatisfied;
    }

    final existingArtifacts = [
      for (final artifact in plan.artifacts)
        if (FileSystemEntity.typeSync(artifact.path, followLinks: false) !=
            FileSystemEntityType.notFound)
          artifact.path,
    ];
    if (existingArtifacts.isEmpty) return PhotoReuseClass.clean;
    if (!skipOn) return PhotoReuseClass.overwriteRequired;
    if (existingArtifacts.length != plan.artifacts.length) {
      return PhotoReuseClass.overwriteRequired;
    }

    final stillValid =
        File(candidate).existsSync() &&
        await _requestedStillSatisfiedOnBackground(candidate, requested);
    if (!stillValid) return PhotoReuseClass.overwriteRequired;
    if (producesLivePair &&
        !await _livePhotoOutputValidOnBackground(
          candidate,
          runConfig.livePhotoBundle,
        )) {
      return PhotoReuseClass.overwriteRequired;
    }
    if (preservesAppleLivePhoto &&
        !await _livePhotoPairValidOnBackground(
          inputPath,
          livePhotoMoviePath(candidate),
        )) {
      // The pair is internally consistent but provably belongs to another
      // source; it can never be this task's reuse candidate.
      return PhotoReuseClass.overwriteRequired;
    }
    final provenance = plan.artifacts.every(
      (artifact) => item.publishedOutputPaths.contains(artifact.path),
    );
    return provenance
        ? PhotoReuseClass.reusable
        : PhotoReuseClass.overwriteRequired;
  }

  Future<_RoundPlanEvaluation> _buildRoundEvaluation({
    String? itemId,
    bool explicitRerun = false,
    Set<String> explicitRerunIds = const <String>{},
  }) async {
    final batch = itemId == null;
    final forceRerunIds = <String>{
      for (final item in _queue)
        if (item.redoPending) item.id,
      if (batch) ...explicitRerunIds,
      if (!batch && explicitRerun) itemId,
    };
    final snapshot = buildPhotoQueuePlanSnapshot(
      _queue,
      _config,
      fallbackDir: _androidOutputDir,
      forceRerunIds: forceRerunIds,
    );

    final candidates = <QueueItem>[];
    QueueItem? singleItem;
    if (batch) {
      candidates.addAll(
        _queue.where(
          (item) =>
              _roundSelectableStatus(item.status) ||
              explicitRerunIds.contains(item.id),
        ),
      );
    } else {
      singleItem = _queueItemById(itemId);
      if (singleItem != null && singleItem.status != QueueItemStatus.running) {
        final successful =
            singleItem.status == QueueItemStatus.converted ||
            singleItem.status == QueueItemStatus.skippedExisting ||
            singleItem.status == QueueItemStatus.skippedPolicy;
        if ((successful && explicitRerun) ||
            (!successful && _roundSelectableStatus(singleItem.status))) {
          candidates.add(singleItem);
        }
      }
    }

    final tasks = batch
        ? selectBatchTasks(_queue, snapshot, explicitRerunIds: explicitRerunIds)
        : [
            if (singleItem != null && candidates.isNotEmpty)
              ?selectSingleTask(
                singleItem,
                snapshot,
                explicitRerun: explicitRerun,
              ),
          ];
    // Verify reuse for every selected task before any warning is derived.
    // The frozen verdict travels with the task: execution re-verifies but
    // may only overwrite when this confirmation-time class already required it.
    final verifiedTasks = <PhotoExecutionTask>[];
    for (final task in tasks) {
      final item = _queueItemById(task.itemId);
      if (item == null) {
        verifiedTasks.add(task);
        continue;
      }
      final reuseClass = await _assessReuseEligibility(
        item,
        task.plan,
        forceRerun: task.forceRerun,
      );
      verifiedTasks.add(task.withReuseClass(reuseClass));
    }
    tasks
      ..clear()
      ..addAll(verifiedTasks);
    final selectedIds = tasks.map((task) => task.itemId).toSet();
    final blockedItems = <(QueueItem, PhotoItemPlan)>[
      for (final item in candidates)
        if (!selectedIds.contains(item.id) &&
            snapshot.byItemId[item.id] != null)
          (item, snapshot.byItemId[item.id]!),
    ];

    final issues = <_PreflightIssue>[];
    var hasGlobalBlocking = false;
    if (candidates.isEmpty) {
      hasGlobalBlocking = true;
      issues.add(
        _PreflightIssue(
          severity: _PreflightSeverity.blocking,
          title: batch
              ? t('没有待处理文件', 'No pending files')
              : t('这张照片不能执行', 'This photo cannot run'),
          detail: batch
              ? t('请先添加照片，或重试失败项目。', 'Add photos first, or retry failed items.')
              : singleItem == null
              ? t('任务已不在当前队列中。', 'The task is no longer in the queue.')
              : t(
                  '当前状态不支持这次执行；成功的照片需要明确重新转换。',
                  'The current state cannot be executed; a successful photo needs an explicit re-conversion.',
                ),
        ),
      );
    }

    for (final (item, plan) in blockedItems) {
      for (final block in plan.blockers) {
        issues.add(
          _PreflightIssue(
            severity: _PreflightSeverity.blocking,
            title: _planBlockTitle(block, item),
            fileName: item.fileName,
            detail: _planBlockDetail(block),
          ),
        );
      }
    }

    if (tasks.isNotEmpty) {
      final backends = tasks.map((task) => task.config.backend).toSet();
      for (final backend in backends) {
        if (!_backendCapabilities.isAvailable(backend)) {
          hasGlobalBlocking = true;
          issues.add(
            _PreflightIssue(
              severity: _PreflightSeverity.blocking,
              title: t('转换后端不可用', 'Conversion backend unavailable'),
              detail: _backendCapabilities.statusFor(backend),
            ),
          );
        }
      }
    }

    for (final task in tasks) {
      final item = _queueItemById(task.itemId);
      if (item == null) continue;
      if (task.confirmedReuseClass != PhotoReuseClass.overwriteRequired) {
        continue;
      }
      final existing = task.plan.existingArtifactPaths;
      issues.add(
        _PreflightIssue(
          severity: _PreflightSeverity.warning,
          title: t('将覆盖已有输出', 'Will overwrite existing output'),
          fileName: item.fileName,
          detail:
              t(
                '输出文件已存在且不能作为本次成品复用，继续后会覆盖它。也可以取消并更换输出目录。',
                'The output already exists and cannot be reused as this task\'s product; continuing overwrites it. You may cancel and choose another output folder instead.',
              ) +
              (existing.isEmpty
                  ? ''
                  : '\n${existing.take(3).join('\n')}${existing.length > 3 ? '\n…' : ''}'),
        ),
      );
    }

    final fingerprint = [
      batch,
      explicitRerun,
      explicitRerunIds.toList()..sort(),
      snapshot.fingerprint,
      tasks
          .map(
            (task) => '${task.fingerprint}|${task.confirmedReuseClass?.name}',
          )
          .join('\n'),
      blockedItems
          .map((entry) => '${entry.$1.id}:${entry.$2.executionFingerprint()}')
          .join('\n'),
      candidates.map((item) => '${item.id}:${item.status.name}').join(','),
      issues.map((issue) => issue.displayText).join('\n'),
    ].join('\n--\n');

    return _RoundPlanEvaluation(
      batch: batch,
      explicitRerun: explicitRerun,
      snapshot: snapshot,
      tasks: tasks,
      blockedItems: blockedItems,
      issues: issues,
      hasGlobalBlocking: hasGlobalBlocking,
      fingerprint: fingerprint,
    );
  }

  void _presentRoundIssues(_RoundPlanEvaluation evaluation) {
    if (!mounted) return;
    setState(() {
      _preflightIssues
        ..clear()
        ..addAll(evaluation.issues);
      if (evaluation.issues.any((issue) => issue.isBlocking)) {
        _statusText = t('需要修复转换前检查问题', 'Fix preflight issues to continue');
      } else if (evaluation.issues.isNotEmpty) {
        _statusText = t('转换前检查发现警告', 'Preflight warnings');
      } else {
        _statusText = t('检查通过，准备转换', 'Checks passed, ready to convert');
      }
    });
  }

  /// Build, explain and confirm the executable round. No queue status is
  /// reset here: cancellation leaves every item exactly as it was, and only a
  /// confirmed round may consume failed/cancelled/redo state.
  Future<_RoundPlanEvaluation?> _confirmRound({
    String? itemId,
    bool explicitRerun = false,
    Set<String> explicitRerunIds = const <String>{},
  }) async {
    while (true) {
      await _waitForAdmissionChecks(itemId: itemId);
      if (!mounted) return null;
      final evaluation = await _buildRoundEvaluation(
        itemId: itemId,
        explicitRerun: explicitRerun,
        explicitRerunIds: explicitRerunIds,
      );
      // Never execute a newly resolved target with an admission result for
      // the previous request. Normally edit handlers start this probe already;
      // this is the safety net for restore/transfer completion races.
      final staleChecks = <Future<void>>[
        for (final item in _queue)
          if ((itemId == null || item.id == itemId) &&
              _activeRound?.contains(item.id) != true)
            if (evaluation.snapshot.byItemId[item.id] case final plan?)
              if (!item.admissionCheckInProgress &&
                  item.admissionProbeFingerprint !=
                      _admissionFingerprintFor(plan.resolution))
                _assessItemAdmission(item),
      ];
      if (staleChecks.isNotEmpty) {
        await Future.wait(staleChecks);
        continue;
      }
      _presentRoundIssues(evaluation);

      var proceed = false;
      if (!evaluation.canRun) {
        if (evaluation.issues.isNotEmpty) {
          await _showPreflightDialog(
            title: evaluation.batch
                ? t('无法开始转换', 'Cannot start conversion')
                : t('无法转换这张照片', 'Cannot convert this photo'),
            issues: evaluation.issues,
            confirmLabel: t('返回队列', 'Back to queue'),
            canContinue: false,
          );
        }
        return null;
      }

      if (evaluation.issues.isEmpty) {
        proceed = true;
      } else {
        final confirmLabel = evaluation.hasBlockedItems
            ? t(
                '只转换可处理的 ${evaluation.tasks.length} 张',
                'Convert only the ${evaluation.tasks.length} usable photos',
              )
            : t('继续转换', 'Continue');
        proceed = await _showPreflightDialog(
          title: evaluation.hasBlockedItems
              ? t('部分照片无法转换', 'Some photos cannot be converted')
              : t('开始前检查', 'Preflight check'),
          issues: evaluation.issues,
          confirmLabel: confirmLabel,
          canContinue: true,
        );
      }
      if (!proceed || !mounted) return null;

      // An admission probe may have completed while the confirmation dialog
      // was open. Never start from a stale plan: rebuild once more and show
      // the updated confirmation when the round changed.
      await _waitForAdmissionChecks(itemId: itemId);
      final confirmed = await _buildRoundEvaluation(
        itemId: itemId,
        explicitRerun: explicitRerun,
        explicitRerunIds: explicitRerunIds,
      );
      if (confirmed.fingerprint == evaluation.fingerprint && confirmed.canRun) {
        _presentRoundIssues(confirmed);
        return confirmed;
      }
    }
  }

  Future<bool> _showPreflightDialog({
    required String title,
    required List<_PreflightIssue> issues,
    required String confirmLabel,
    bool? canContinue,
  }) async {
    final allowContinue =
        canContinue ?? issues.every((issue) => !issue.isBlocking);
    final result = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => AlertDialog(
        title: Text(title),
        content: SizedBox(
          width: 520,
          child: SingleChildScrollView(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  allowContinue
                      ? t('以下项目需要你确认：', 'Please confirm the following:')
                      : t('请先处理以下问题后再开始：', 'Fix the following issues first:'),
                ),
                // Overwrite warnings carry authorization: accepting this
                // dialog is what allows execution to replace existing
                // outputs. They must always be visible — never hidden by
                // the 12-issue display cap below.
                if (issues.any((issue) => !issue.isBlocking)) ...[
                  const SizedBox(height: 12),
                  Text(
                    t(
                      '确认后将覆盖 ${issues.where((issue) => !issue.isBlocking).length} 项已有输出。',
                      'Confirming will overwrite ${issues.where((issue) => !issue.isBlocking).length} existing output(s).',
                    ),
                    style: TextStyle(
                      color: Theme.of(ctx).colorScheme.tertiary,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ],
                const SizedBox(height: 12),
                ...issues
                    .take(12)
                    .map(
                      (issue) => Padding(
                        padding: const EdgeInsets.only(bottom: 8),
                        child: Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Icon(
                              issue.isBlocking
                                  ? Icons.error_outline
                                  : Icons.warning_amber_outlined,
                              size: 20,
                              color: issue.isBlocking
                                  ? Theme.of(ctx).colorScheme.error
                                  : Theme.of(ctx).colorScheme.tertiary,
                            ),
                            const SizedBox(width: 8),
                            Expanded(child: Text(issue.displayText)),
                          ],
                        ),
                      ),
                    ),
                if (issues.length > 12)
                  Text(
                    t(
                      '还有 ${issues.length - 12} 项，请在队列中查看。',
                      '${issues.length - 12} more items; see the queue.',
                    ),
                  ),
              ],
            ),
          ),
        ),
        actions: [
          if (allowContinue)
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: Text(t('取消', 'Cancel')),
            ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, allowContinue),
            child: Text(confirmLabel),
          ),
        ],
      ),
    );
    return result == true && allowContinue;
  }

  Future<void> _startConversion({
    Set<String> explicitRerunIds = const <String>{},
  }) async {
    if (!_canStart && explicitRerunIds.isEmpty) return;
    final evaluation = await _confirmRound(explicitRerunIds: explicitRerunIds);
    if (evaluation == null || !mounted) return;
    await _startExecutionRound(evaluation, batch: true);
  }

  @override
  Future<void> reconvertQueueItem(String itemId) =>
      convertQueueItem(itemId, explicitRerun: true);

  /// Live conversion defaults. Detail editors snapshot this object through
  /// PhotoOptions; execution never reads it directly after round confirmation.
  ConversionConfig get conversionConfig => _config;

  @override
  ValueListenable<int> get queueRevision => _queueRevision;

  @override
  bool get canEditQueue => _canEditQueue;
  int get queueIntakeCount => _queueIntakes;
  int get transferImportCount => TransferQueue.imports;
  bool get isProcessing => _isProcessing;
  int get activeConversionCount => _activeConversions;

  Future<void> startBatchConversion() => _startConversion();

  /// Read-only queue view for detail/editor surfaces. Mutations must go
  /// through the ID-based methods below so checkpoint, admission and conflict
  /// state stay synchronized.
  List<QueueItem> get queueItems => List.unmodifiable(_queue);

  @override
  QueueItem? queueItemById(String itemId) => _queueItemById(itemId);

  /// Read the latest conflict-aware execution plan for one queue item. The
  /// snapshot is queue-wide because queue mates participate in collision and
  /// protection checks; it is cached by queue/settings shape so progress-only
  /// repaints do not rebuild it once per card.
  @override
  PhotoItemPlan? photoExecutionPlanForItem(String itemId) {
    if (_queueItemById(itemId) == null) return null;
    final activeTask = _activeRound?.tasksById[itemId];
    if (activeTask != null) return activeTask.plan;
    final key = _currentPhotoPlanSnapshotKey();
    var snapshot = _photoPlanSnapshot;
    if (snapshot == null || _photoPlanSnapshotKey != key) {
      snapshot = buildPhotoQueuePlanSnapshot(
        _queue,
        _config,
        fallbackDir: _androidOutputDir,
        forceRerunIds: {
          for (final item in _queue)
            if (item.redoPending) item.id,
        },
      );
      _photoPlanSnapshot = snapshot;
      _photoPlanSnapshotKey = key;
    }
    return snapshot.byItemId[itemId];
  }

  /// Production single-photo entry used by retry/re-convert actions and by
  /// the scheduler tests. [itemId] is stable across queue reordering/removal.
  @override
  Future<void> convertQueueItem(
    String itemId, {
    bool explicitRerun = false,
  }) async {
    if (_isProcessing ||
        _activeConversions != 0 ||
        TransferQueue.importing ||
        _queueIntakes != 0 ||
        _photoPlanRefreshInProgress) {
      return;
    }
    final evaluation = await _confirmRound(
      itemId: itemId,
      explicitRerun: explicitRerun,
    );
    if (evaluation == null || !mounted) return;
    await _startExecutionRound(evaluation, batch: false);
  }

  @override
  bool canCancelSingleItemRound(String itemId) {
    final round = _activeRound;
    return _isProcessing &&
        round != null &&
        !round.batch &&
        round.tasks.length == 1 &&
        round.contains(itemId) &&
        !round.cancelRequested;
  }

  @override
  void cancelSingleItemRound(String itemId) {
    if (canCancelSingleItemRound(itemId)) _cancelConversion();
  }

  Future<void> _startExecutionRound(
    _RoundPlanEvaluation evaluation, {
    required bool batch,
  }) async {
    if (evaluation.tasks.isEmpty || _isProcessing || !mounted) return;

    setState(() {
      _preflightIssues.clear();
      _isProcessing = true;
      _statusText = t('准备转换...', 'Preparing conversion...');
    });

    // Android: check battery optimization before starting a batch.
    // ColorOS/other OEMs freeze the Dart VM in background without this.
    if (Platform.isAndroid) {
      await _checkBatteryOptimization();
      if (!mounted) return;
    }

    final round = PhotoExecutionRound(tasks: evaluation.tasks, batch: batch);
    final schedule = PhotoExecutionSchedule(
      evaluation.tasks.map((task) => task.itemId).toList(),
    );
    _activeRound = round;
    _activeSchedule = schedule;

    // Only now—after the user confirmed—consume the retry/cancel/redo state
    // of exactly the IDs selected into this round.
    for (final task in evaluation.tasks) {
      final item = _queueItemById(task.itemId);
      if (item == null) continue;
      XdRemuxService.takeCancellation(item.id);
      if (task.forceRerun) item.captureSuccessfulResultForRedo();
      item.status = QueueItemStatus.pending;
      item.errorMessage = null;
      item.startedAt = null;
      item.finishedAt = null;
      item.progress = null;
      item.outputPath = task.plan.outputPath;
      item.outputPlanStatus = outputPlanStatusFor(task.plan);
      item.redoPending = task.forceRerun;
      item.appleLivePhotoMode = task.plan.appleLivePhotoMode;
      item.motionPhotoMode = task.plan.resolution.motionPhotoMode;
    }

    // Android: start foreground service so the OS doesn't freeze the
    // conversion isolates when the app goes to background.
    await ForegroundService.start();

    // M6: Create or update checkpoint after the round membership is fixed.
    _initCheckpoint();

    final concurrency = evaluation.tasks.first.config.maxConcurrentJobs.clamp(
      1,
      4,
    );
    if (mounted) setState(() => _currentConcurrency = concurrency);

    // Single batch-level progress timer.
    _startProgressTimer();

    void finishIfDone() => _finishActiveRoundIfDone();

    void scheduleNext() {
      if (!mounted || !_isProcessing) return;
      if (!round.cancelRequested) {
        final slots = concurrency - schedule.runningCount;
        for (final itemId in schedule.dispatch(slots)) {
          final task = round.tasksById[itemId];
          final item = _queueItemById(itemId);
          if (task == null || item == null) {
            schedule.complete(itemId);
            continue;
          }
          item.status = QueueItemStatus.running;
          item.startedAt = DateTime.now();
          item.errorMessage = null;
          _currentFileName = item.fileName;
          _activeConversions++;
          _notifyCardUpdate(item);
          final conversion = _convertOne(item.id, task).catchError((
            Object error,
          ) {
            debugPrint(
              '[XDRemux][execution] unhandled conversion error: $error',
            );
            if (item.status == QueueItemStatus.running) {
              item.status = QueueItemStatus.failed;
              item.errorMessage = _backendError(
                task.config.backend,
                error.toString(),
              );
              item.finishedAt = DateTime.now();
              item.progress = null;
            }
            _recordExecutionOutcome(item, task);
          });
          unawaited(
            conversion.whenComplete(() {
              schedule.complete(item.id);
              _activeConversions--;
              if (!mounted) return;
              if (_isProcessing) {
                scheduleNext();
              } else {
                setState(() {});
              }
            }),
          );
        }
      }
      finishIfDone();
    }

    scheduleNext();
  }

  OutputTarget _completedTargetFor(PhotoItemPlan plan) {
    if (plan.resolution.preservesAppleLivePhoto) return OutputTarget.appleHeic;
    if (plan.resolution.exportsGoogleMotionPhoto) {
      return plan.appleLivePhotoMode == AppleLivePhotoMode.googleJpeg
          ? OutputTarget.hdrJpeg
          : OutputTarget.oppoHeic;
    }
    return plan.effectiveConfig.outputTarget;
  }

  /// Record the terminal outcome of exactly one confirmed round task.
  /// Publication history is append-only: even after a failed redo, the old
  /// output remains a user artifact other plans may never overwrite.
  void _recordExecutionOutcome(
    QueueItem item,
    PhotoExecutionTask task, {
    List<String> extraOutputPaths = const <String>[],
  }) {
    if (item.status == QueueItemStatus.converted ||
        item.status == QueueItemStatus.skippedExisting) {
      QueuePhotoThumbnail.invalidate(item.outputPath);
      item.clearRedoResult();
      item.completedTarget = _completedTargetFor(task.plan);
      item.completedPhotoOptions = PhotoOptions.fromConfig(
        task.plan.effectiveConfig,
      ).copyWith(outputTarget: item.completedTarget);
      item.completedAppleLivePhotoMode = item.hasAppleLivePair
          ? task.plan.appleLivePhotoMode
          : null;
      item.completedMotionPhotoMode = item.motionPhoto != null
          ? task.plan.resolution.effectiveMotionPhotoMode
          : null;
      // Record what this task actually produced: the artifacts derived from
      // the final output path plus every extra path the export steps report.
      // Type matters — a directory squatting on a video path is not a
      // published video, and a missing bundle member is not published either.
      final artifacts = publishedPhotoOutputArtifactsFor(item);
      for (final artifact in artifacts) {
        // Only the split result establishes which videos were published.
        if (artifact.role == PhotoOutputArtifactRole.motionVideo ||
            artifact.role == PhotoOutputArtifactRole.primaryVideo) {
          continue;
        }
        final type = FileSystemEntity.typeSync(
          artifact.path,
          followLinks: false,
        );
        final present = artifact.isDirectory
            ? type == FileSystemEntityType.directory
            : type == FileSystemEntityType.file ||
                  type == FileSystemEntityType.link;
        if (!present) continue;
        if (!item.publishedOutputPaths.contains(artifact.path)) {
          item.publishedOutputPaths.add(artifact.path);
        }
      }
      for (final path in extraOutputPaths) {
        if (path.isEmpty) continue;
        final type = FileSystemEntity.typeSync(path, followLinks: false);
        if (type != FileSystemEntityType.file &&
            type != FileSystemEntityType.link) {
          continue;
        }
        if (!item.publishedOutputPaths.contains(path)) {
          item.publishedOutputPaths.add(path);
        }
      }
    }
    _activeRound?.recordOutcome(item.id, item.status);
    _notifyCardUpdate(item);
    _updateCheckpointForItem(item);
  }

  Future<void> _convertOne(String itemId, PhotoExecutionTask task) async {
    final item = _queueItemById(itemId);
    if (item == null) return;
    final plan = task.plan;
    final resolution = plan.resolution;
    final exportsGoogleMotionPhoto = resolution.exportsGoogleMotionPhoto;
    final preservesAppleLivePhoto = resolution.preservesAppleLivePhoto;
    final effectiveMotionPhotoMode = resolution.effectiveMotionPhotoMode;
    final runConfig = plan.effectiveConfig.copy();
    if (task.forceRerun) runConfig.skipExisting = false;
    // macOS/iOS: the GPU switch picks the core's encoder (VideoToolbox or
    // x265) for this conversion and its Live Photo.
    HardwareEncodeService.selectCoreEncoder(hardware: runConfig.hardwareEncode);
    final inputPath = plan.inputPath;
    // A retried .pvt item converts at its planned flat path again; composing
    // then rebuilds (or, with bundling off, replaces) the pair.
    final destination = livePhotoFlatPath(plan.outputPath);
    var outputPath = destination;
    item.outputPath = destination;
    final writtenMotionVideos = <String>[];
    Directory? liveStage;
    var publishedLiveOutput = false;

    Future<String> stageLiveOutput() async {
      final file = File(destination);
      await file.parent.create(recursive: true);
      final stage = await file.parent.createTemp('.xdremux-live-');
      liveStage = stage;
      return '${stage.path}${Platform.pathSeparator}${file.uri.pathSegments.last}';
    }

    runConfig.backend = ConversionBackend.rust;
    item.backend = runConfig.backend;
    if (preservesAppleLivePhoto) {
      runConfig.outputMode = OutputMode.apple;
      runConfig.outputContainer = OutputContainer.heic;
    }
    final requested = RequestedLayers.of(runConfig);
    if (item.hasAppleLivePair &&
        !exportsGoogleMotionPhoto &&
        item.hdrKind == 'iso' &&
        runConfig.outputContainer == OutputContainer.heic) {
      // Export the original layers unchanged unless the user asks for an
      // upgrade. Verification still checks all requested layers.
      if (!requested.portableRedo &&
          item.sourceStyles >= (requested.styles3 ? 3 : 2)) {
        runConfig.applePhotographicStyles = false;
        runConfig.applePhotographicStyles3 = false;
      }
      if (item.sourcePortrait) runConfig.applePortrait = false;
    }
    final effectiveOppoCompatibility = runConfig.outputMode == OutputMode.apple
        ? OppoCompatMode.off
        : runConfig.oppoCompatibility;
    final effectiveOppoCameraTail = runConfig.outputMode == OutputMode.apple
        ? OppoCameraTailMode.off
        : runConfig.oppoCameraTail;

    if (runConfig.applePortrait &&
        !exportsGoogleMotionPhoto &&
        runConfig.outputContainer == OutputContainer.heic) {
      String? reason;
      try {
        reason = await _portraitRejection(item);
      } catch (error) {
        reason = t(
          '人像能力检查失败: $error',
          'Portrait capability check failed: $error',
        );
      }
      if (reason != null) {
        item.status = QueueItemStatus.failed;
        item.errorMessage = reason;
        item.finishedAt = DateTime.now();
        item.progress = null;
        _recordExecutionOutcome(
          item,
          task,
          extraOutputPaths: writtenMotionVideos,
        );
        return;
      }
    }

    // Claim a Rust progress handle only for Rust-backed work. Swift progress
    // will use the same request id through the native backend contract.
    item.progressHandle = runConfig.backend == ConversionBackend.rust
        ? XdRemuxFFI.progressBegin()
        : 0;

    try {
      // Task B: Apple Live Photo (HEIC + MOV) -> single Google Motion Photo
      // (`google-heic` or `google-jpeg`). Never overwrites either input.
      if (exportsGoogleMotionPhoto) {
        final moviePath = item.appleLiveMoviePath!;
        final target = plan.appleLivePhotoMode.rustTarget!;
        if (outputWouldOverwriteInput(inputPath, outputPath) ||
            outputWouldOverwriteInput(moviePath, outputPath)) {
          throw StateError(
            t(
              '输出不能覆盖原始照片或实况视频',
              'Output must not overwrite the original photo or Live Photo video',
            ),
          );
        }
        final googleReuse = await _assessReuseEligibility(
          item,
          plan,
          forceRerun: task.forceRerun,
        );
        if (googleReuse == PhotoReuseClass.reusable) {
          item.status = QueueItemStatus.skippedExisting;
          item.finishedAt = DateTime.now();
          item.progress = null;
          if (item.progressHandle != 0) {
            XdRemuxFFI.progressEnd(item.progressHandle);
            item.progressHandle = 0;
          }
          _recordExecutionOutcome(
            item,
            task,
            extraOutputPaths: writtenMotionVideos,
          );
          return;
        }
        if (googleReuse == PhotoReuseClass.overwriteRequired &&
            !task.overwriteAuthorized) {
          item.status = QueueItemStatus.failed;
          item.errorMessage = t(
            '输出位置已有文件且未确认覆盖。请重新转换并确认覆盖，或更换输出目录。',
            'The output paths are occupied and overwrite was not confirmed. Re-convert and confirm the overwrite, or choose another output folder.',
          );
          item.finishedAt = DateTime.now();
          item.progress = null;
          if (item.progressHandle != 0) {
            XdRemuxFFI.progressEnd(item.progressHandle);
            item.progressHandle = 0;
          }
          _recordExecutionOutcome(
            item,
            task,
            extraOutputPaths: writtenMotionVideos,
          );
          return;
        }
        await _waitForGallerySnapshots(
          plan.artifacts.map((artifact) => artifact.path),
        );
        outputPath = await stageLiveOutput();
        final mpReport = await _exportGoogleMotionPhotoOnBackground(
          inputPath,
          moviePath,
          outputPath,
          target,
          runConfig.jpegQuality,
        );
        final cancelled =
            item.status == QueueItemStatus.cancelled ||
            XdRemuxService.takeCancellation(item.id);
        if (cancelled) {
          item.status = QueueItemStatus.cancelled;
          item.errorMessage = t('已取消', 'Cancelled');
        } else if (mpReport['success'] == true) {
          publishLivePhotoOutput(liveStage!, [(File(outputPath), destination)]);
          publishedLiveOutput = true;
          item.status = QueueItemStatus.converted;
          item.errorMessage = null;
        } else {
          item.status = QueueItemStatus.failed;
          item.errorMessage =
              mpReport['errorMessage']?.toString() ??
              t('Google 动态照片导出失败', 'Google Motion Photo export failed');
        }
        if (item.progressHandle != 0) {
          XdRemuxFFI.progressEnd(item.progressHandle);
          item.progressHandle = 0;
        }
        item.finishedAt = DateTime.now();
        item.progress = null;
        _recordExecutionOutcome(
          item,
          task,
          extraOutputPaths: writtenMotionVideos,
        );
        return;
      }

      final isJpegContainer =
          runConfig.outputContainer == OutputContainer.jpeg &&
          !preservesAppleLivePhoto;
      if ((item.huaweiHdr || item.huaweiPortrait != null) &&
          outputWouldOverwriteInput(inputPath, outputPath)) {
        throw StateError(
          t('输出不能覆盖原始照片', 'Output must not overwrite the original photo'),
        );
      }
      if (item.hasAppleLivePair &&
          (outputWouldOverwriteInput(inputPath, outputPath) ||
              (preservesAppleLivePhoto &&
                  !runConfig.livePhotoBundle &&
                  outputWouldOverwriteInput(
                    item.appleLiveMoviePath!,
                    livePhotoMoviePath(outputPath),
                  )))) {
        throw StateError(
          t(
            '输出不能覆盖原始照片或实况视频',
            'Output must not overwrite the original photo or Live Photo video',
          ),
        );
      }
      // Reuse is re-verified at execution time with exactly the logic
      // preflight used. Overwriting existing artifacts is only allowed when
      /// the confirmed round already showed this task's overwrite warning;
      // otherwise the conversion must not touch the existing files at all.
      final reuseClass = await _assessReuseEligibility(
        item,
        plan,
        forceRerun: task.forceRerun,
      );
      if (reuseClass == PhotoReuseClass.inPlaceSatisfied ||
          reuseClass == PhotoReuseClass.reusable) {
        final inPlace = reuseClass == PhotoReuseClass.inPlaceSatisfied;
        item.outputPath = inPlace ? inputPath : destination;
        if (!inPlace &&
            runConfig.livePhotoBundle &&
            (preservesAppleLivePhoto ||
                (!isJpegContainer &&
                    item.motionPhoto != null &&
                    effectiveMotionPhotoMode ==
                        MotionPhotoMode.livePhotoPair))) {
          item.outputPath = livePhotoBundledPath(item.outputPath);
        }
        item.status = QueueItemStatus.skippedExisting;
        item.finishedAt = DateTime.now();
        item.progress = null;
        if (item.progressHandle != 0) {
          XdRemuxFFI.progressEnd(item.progressHandle);
          item.progressHandle = 0;
        }
        _recordExecutionOutcome(
          item,
          task,
          extraOutputPaths: writtenMotionVideos,
        );
        return;
      }
      if (reuseClass == PhotoReuseClass.overwriteRequired &&
          !task.overwriteAuthorized) {
        item.status = QueueItemStatus.failed;
        item.errorMessage = t(
          '输出位置已有文件且未确认覆盖。请重新转换并确认覆盖，或更换输出目录。',
          'The output paths are occupied and overwrite was not confirmed. Re-convert and confirm the overwrite, or choose another output folder.',
        );
        item.finishedAt = DateTime.now();
        item.progress = null;
        if (item.progressHandle != 0) {
          XdRemuxFFI.progressEnd(item.progressHandle);
          item.progressHandle = 0;
        }
        _recordExecutionOutcome(
          item,
          task,
          extraOutputPaths: writtenMotionVideos,
        );
        return;
      }

      await _waitForGallerySnapshots(
        plan.artifacts.map((artifact) => artifact.path),
      );
      // The existing output is deleted next. Never when it is the original
      // under another name (letter case, symlink, linked output folder).
      if (outputWouldOverwriteInput(inputPath, outputPath)) {
        throw StateError(
          t('输出不能覆盖原始照片', 'Output must not overwrite the original photo'),
        );
      }
      final composesEmbeddedLivePair =
          !isJpegContainer &&
          item.motionPhoto != null &&
          effectiveMotionPhotoMode == MotionPhotoMode.livePhotoPair;
      final splitsVideo =
          item.motionPhoto != null &&
          effectiveMotionPhotoMode == MotionPhotoMode.stillAndVideo;
      if (preservesAppleLivePhoto || composesEmbeddedLivePair || splitsVideo) {
        outputPath = await stageLiveOutput();
      } else {
        await File(outputPath).parent.create(recursive: true);
      }
      // The core publishes the still itself: a same-directory partial, the
      // previous file moved aside, and that previous file restored if the
      // new bytes do not read back. Deleting it here would drop the last
      // good result when conversion fails before the new file is committed.
      // Photographic Styles on an ordinary photo go through the conversion
      // pipeline. A Huawei portrait keeps its own remux, then the requested
      // styles layers are written onto that output.

      // Huawei Portrait fast path: uses the dedicated remux pipeline
      // instead of the OPPO-based classify/extract/encode path.
      // Styles / Styles 3, when enabled, are attached afterwards so both
      // stay on together.
      final wantStyles = runConfig.applePhotographicStyles;
      final wantStyles3 = runConfig.applePhotographicStyles3;
      final styleFlags =
          (wantStyles || wantStyles3 ? XdRemuxFFI.styleLayerStyles : 0) |
          (wantStyles3
              ? XdRemuxFFI.styleLayerTexture | XdRemuxFFI.styleLayerMattes
              : 0);
      var grainSeed = 0;
      for (final c in inputPath.codeUnits) {
        grainSeed = (grainSeed * 31 + c) & 0x7fffffff;
      }
      final stageMessages = HuaweiStageMessages(
        portraitVerifyFailed: t(
          '华为人像输出验证失败',
          'Huawei portrait output verification failed',
        ),
        portraitAttachFailedPrefix: t(
          '华为人像摄影风格写入失败',
          'Huawei portrait styles attach failed',
        ),
        portraitLostAfterStyles: t(
          '摄影风格写入后人像数据丢失',
          'Portrait data was lost while attaching styles',
        ),
        portraitConvertFailed: t(
          '华为人像转换失败',
          'Huawei portrait conversion failed',
        ),
        hdrStylesFailedPrefix: t(
          '华为 HDR 摄影风格写入失败',
          'Huawei HDR styles attach failed',
        ),
        hdrExtractFailedPrefix: t('华为静帧提取失败', 'Huawei still extraction failed'),
      );
      Future<Map<String, dynamic>> runHuaweiStaged(
        Future<Map<String, dynamic>> Function() worker,
      ) async {
        if (item.status == QueueItemStatus.cancelled ||
            XdRemuxService.isCancelled(item.id)) {
          return <String, dynamic>{
            'success': false,
            'outputValid': false,
            'cancelled': true,
            'errorMessage': t('已取消', 'Cancelled'),
          };
        }
        final workerResult = await Isolate.run(worker);
        final cancelled =
            item.status == QueueItemStatus.cancelled ||
            workerResult['cancelled'] == true ||
            XdRemuxService.takeCancellation(item.id);
        return finalizeHuaweiStagedResult(
          workerResult: workerResult,
          outputPath: outputPath,
          cancelled: cancelled,
          cancelledMessage: t('已取消', 'Cancelled'),
        );
      }

      Map<String, dynamic>? result;
      if (!isJpegContainer &&
          item.huaweiPortrait != null &&
          item.huaweiPortrait!['safeToTransform'] == true) {
        result = await runHuaweiStaged(
          () => convertHuaweiPortraitStaged(
            inputPath: inputPath,
            outputPath: outputPath,
            grainSeed: grainSeed,
            styleFlags: styleFlags,
            remuxPortrait: XdRemuxFFI.remuxHuaweiPortrait,
            verifyPortrait: XdRemuxFFI.verifyHuaweiPortraitOutput,
            attachStyleLayers: XdRemuxFFI.attachStyleLayers,
            messages: stageMessages,
          ),
        );
      } else if (!isJpegContainer && item.huaweiHdr) {
        // Huawei HDR already displays in Apple Photos. Styles are grafted onto
        // that container in a sibling staging file and only committed after
        // validation passes. A full decode-and-reencode fallback runs only
        // when Styles 2 layout grafting is inapplicable (stage == 'styles2');
        // Styles 3 native inference/verification errors fail explicitly.
        final stillBytes = item.motionPhoto?.stillBytes ?? 0;
        final finalized = await runHuaweiStaged(
          () => convertHuaweiHdrStaged(
            inputPath: inputPath,
            outputPath: outputPath,
            stillBytes: stillBytes,
            grainSeed: grainSeed,
            styleFlags: styleFlags,
            attachStyleLayers: XdRemuxFFI.attachStyleLayers,
            messages: stageMessages,
          ),
        );
        if (finalized['cancelled'] != true && finalized['fallback'] == true) {
          result = null;
        } else {
          result = finalized;
        }
      }

      // Android (MediaCodec) + toggle on: try the hardware tile path. Any
      // failure falls back to the proven software path so conversion never
      // silently breaks. macOS/iOS encode with VideoToolbox inside the core.
      if (result == null &&
          !isJpegContainer &&
          runConfig.backend == ConversionBackend.rust &&
          !runConfig.applePhotographicStyles &&
          !runConfig.applePhotographicStyles3 &&
          Platform.isAndroid &&
          !(runConfig.outputMode == OutputMode.apple && runConfig.gainMap444) &&
          runConfig.hardwareEncode &&
          await HardwareEncodeService.isAvailable()) {
        result = await _convertOneHardware(item, runConfig, outputPath);
      }

      result ??= (await XdRemuxService.convertWithBackend(
        ConversionRequest(
          id: item.id,
          backend: runConfig.backend,
          outputMode: runConfig.outputMode,
          outputContainer: isJpegContainer
              ? OutputContainer.jpeg
              : OutputContainer.heic,
          jpegQuality: runConfig.jpegQuality,
          inputPath: inputPath,
          outputPath: outputPath,
          gainMap444: runConfig.gainMap444,
          oppoCompat: effectiveOppoCompatibility.rustValue,
          oppoCameraTail: isJpegContainer
              ? OppoCameraTailMode.automatic.rustValue
              : effectiveOppoCameraTail.rustValue,
          applePhotographicStyles: isJpegContainer
              ? false
              : runConfig.applePhotographicStyles,
          applePortrait: isJpegContainer ? false : runConfig.applePortrait,
          applePhotographicStyles3: isJpegContainer
              ? false
              : runConfig.applePhotographicStyles3,
          styles3Options: runConfig.styles3Options,
          hevcEncoder: HardwareEncodeService.coreEncoderName(
            hardware: runConfig.hardwareEncode,
          ),
          progressHandle: item.progressHandle,
        ),
      )).toMap();

      final cancelled =
          item.status == QueueItemStatus.cancelled ||
          result['cancelled'] == true ||
          XdRemuxService.takeCancellation(item.id);
      if (cancelled) {
        item.status = QueueItemStatus.cancelled;
        item.errorMessage = t('已取消', 'Cancelled');
      } else if (result['success'] == true) {
        if (splitsVideo) {
          var exportFailed = false;
          try {
            String? target(PhotoOutputArtifactRole role) => plan.artifacts
                .where((artifact) => artifact.role == role)
                .firstOrNull
                ?.path;
            final videos = MotionPhotoService.stageVideos(
              inputPath,
              liveStage!,
              motionTarget: target(PhotoOutputArtifactRole.motionVideo)!,
              primaryTarget: target(PhotoOutputArtifactRole.primaryVideo),
            );
            publishLivePhotoOutput(liveStage!, [
              (File(outputPath), destination),
              ...videos,
            ], overwriteAuthorized: task.overwriteAuthorized);
            publishedLiveOutput = true;
            writtenMotionVideos.addAll(videos.map((video) => video.$2));
          } catch (e) {
            exportFailed = true;
            item.errorMessage = t(
              '视频导出失败: $e。请重试。',
              'Video export failed: $e. Please retry.',
            );
            debugPrint('[XDRemux][motion] video export failed: $e');
          }
          if (exportFailed) {
            // The still converted but the requested videos did not all land
            // on disk. This is not a complete success: keep the item
            // retryable, exclude it from round success stats and never
            // auto-save it as a finished product.
            item.status = QueueItemStatus.failed;
          }
        }
        // Motion Photo policy 合成 Live Photo: inject the Apple MakerNote
        // into the converted still and rewrite the video as the paired MOV.
        // Both files land next to the output; importing them together into
        // Apple Photos yields the Live Photo.
        if (!isJpegContainer &&
            item.motionPhoto != null &&
            effectiveMotionPhotoMode == MotionPhotoMode.livePhotoPair) {
          try {
            item.outputPath = await MotionPhotoService.composeLivePhoto(
              inputPath,
              outputPath,
              bundle: runConfig.livePhotoBundle,
              publishOutputPath: destination,
            );
          } catch (e) {
            item.status = QueueItemStatus.failed;
            item.errorMessage = t(
              'Live Photo 合成失败: $e',
              'Live Photo composition failed: $e',
            );
            debugPrint('[XDRemux][motion] live photo compose failed: $e');
          }
        }
        // Preserve Apple Live Photo (`HEIC + MOV` or `.pvt`): after the still
        // converts (adding Photographic Styles 2/3 when enabled while keeping
        // ContentIdentifier), attach matching style tracks to the MOV when
        // needed and publish the pair.
        if (!isJpegContainer && preservesAppleLivePhoto) {
          try {
            final paired = await _pairAppleLiveMovieOnBackground(
              outputPath,
              item.appleLiveMoviePath!,
              bundle: runConfig.livePhotoBundle,
            );
            if (paired['success'] != true || paired['stillPath'] == null) {
              throw StateError(
                '${paired['errorMessage'] ?? 'Apple Live Photo pairing failed'}',
              );
            }
            if (item.status == QueueItemStatus.cancelled ||
                XdRemuxService.takeCancellation(item.id)) {
              item.status = QueueItemStatus.cancelled;
            } else if (runConfig.livePhotoBundle) {
              final target = livePhotoBundledPath(destination);
              publishLivePhotoOutput(liveStage!, [
                (
                  Directory(paired['bundlePath'] as String),
                  livePhotoBundleDir(target)!,
                ),
              ]);
              publishedLiveOutput = true;
              item.outputPath = target;
            } else {
              publishLivePhotoOutput(liveStage!, [
                (File(paired['stillPath'] as String), destination),
                (
                  File(paired['videoPath'] as String),
                  livePhotoMoviePath(destination),
                ),
              ]);
              publishedLiveOutput = true;
            }
          } catch (e) {
            item.status = QueueItemStatus.failed;
            item.errorMessage = t(
              'Apple 实况配对失败: $e',
              'Apple Live Photo pairing failed: $e',
            );
            debugPrint('[XDRemux][motion] apple live pair failed: $e');
          }
        }
        if (item.status == QueueItemStatus.running) {
          item.status = QueueItemStatus.converted;
        }
      } else {
        item.status = QueueItemStatus.failed;
        final message = result['errorMessage'] ?? t('未知错误', 'Unknown error');
        item.errorMessage = _backendError(runConfig.backend, message);
      }
    } catch (e) {
      if (item.status == QueueItemStatus.cancelled ||
          XdRemuxService.takeCancellation(item.id)) {
        item.status = QueueItemStatus.cancelled;
        item.errorMessage = t('已取消', 'Cancelled');
      } else {
        item.status = QueueItemStatus.failed;
        item.errorMessage = _backendError(runConfig.backend, e.toString());
      }
    } finally {
      final stage = liveStage;
      if (stage != null) {
        try {
          final recovery = stage.listSync().any(
            (entry) => entry.uri.pathSegments
                .where((part) => part.isNotEmpty)
                .any(RegExp(r'^backup-[0-9]+$').hasMatch),
          );
          if (publishedLiveOutput || !recovery)
            await stage.delete(recursive: true);
        } on FileSystemException {
          debugPrint('[XDRemux][motion] could not remove staged output');
        }
      }
    }

    if (item.progressHandle != 0) {
      XdRemuxFFI.progressEnd(item.progressHandle);
      item.progressHandle = 0;
    }
    item.finishedAt = DateTime.now();
    item.progress = null;

    // M6: Update checkpoint after each file completes
    _recordExecutionOutcome(item, task, extraOutputPaths: writtenMotionVideos);
  }

  /// Hardware-encoding conversion path:
  /// 1. Rust prepares tiled YUV420 (+ owns an opaque context).
  /// 2. MediaCodec encodes each tile to an HEVC byte stream.
  /// 3. Rust assembles the final ISO HEIC.
  /// Returns null on any failure so the caller falls back to software encode.
  Future<Map<String, dynamic>?> _convertOneHardware(
    QueueItem item,
    ConversionConfig runConfig,
    String outputPath,
  ) async {
    final handle = item.progressHandle;
    PreparedTilesResult? prepared;
    try {
      // Synchronous FFI call — do not block the UI isolate. prepareTiles is
      // short (parse + decode + tile), but keep the same isolate discipline as
      // the software path.
      final tileInputPath = item.inputPath;
      final tileOppoCompat = runConfig.outputMode == OutputMode.apple
          ? OppoCompatMode.off.rustValue
          : runConfig.oppoCompatibility.rustValue;
      final tileOppoCameraTail = runConfig.outputMode == OutputMode.apple
          ? OppoCameraTailMode.off.rustValue
          : runConfig.oppoCameraTail.rustValue;
      prepared = await Isolate.run(
        () => XdRemuxFFI.prepareTiles(
          tileInputPath,
          oppoCompat: tileOppoCompat,
          oppoCameraTail: tileOppoCameraTail,
          progressHandle: handle,
        ),
      );
      if (prepared == null) return null;
      if (!prepared.success ||
          prepared.opaque == ffi.nullptr ||
          prepared.tileData == ffi.nullptr) {
        // Hardware path unavailable — fall back to software encode.
        return null;
      }
      // `prepared` is captured by the finally block, so promotion is lost
      // across awaits — hold a final non-null reference for the rest.
      final prep = prepared;

      // Slice the packed tile buffer into per-tile YUV420 frames.
      final ySize = prep.tileW * prep.tileH;
      final cSize = (prep.tileW ~/ 2) * (prep.tileH ~/ 2);
      final perTile = ySize + 2 * cSize;
      final tileData = prep.tileData.asTypedList(prep.tileDataLen);
      final tiles = <TileInput>[];
      for (var i = 0; i < prep.tileCount; i++) {
        final start = i * perTile;
        tiles.add(
          TileInput(Uint8List.sublistView(tileData, start, start + perTile), i),
        );
      }

      final streams = await HardwareEncodeService.encodeTiles(tiles);
      if (streams == null) {
        // A tile failed to encode — fall back to software encode.
        return null;
      }
      if (streams.length != prep.tileCount) {
        return null;
      }

      // Report progress so the UI bar reflects the encode loop.
      for (var i = 0; i < streams.length; i++) {
        XdRemuxFFI.progressReport(handle, i + 1, streams.length);
      }

      final assembled = await Isolate.run(
        () => XdRemuxFFI.assembleTiles(
          prep.opaque,
          streams,
          outputPath,
          progressHandle: handle,
        ),
      );
      try {
        if (!assembled.success) {
          // Assembly failed — fall back to the proven software path.
          return null;
        }
        // Structural sanity check: a corrupt assembly must not be kept, or the
        // user gets a silently broken HDR file. Fall back if it fails.
        final valid = await XdRemuxService.verifyOutput(outputPath);
        if (!valid) {
          return null;
        }
        return {
          'success': true,
          'mode': assembled.mode.toDartStringOrNull(),
          'family': assembled.family.toDartStringOrNull(),
          'edrScale': assembled.edrScale,
          'gainMapMax': assembled.gainMapMax,
          'errorMessage': null,
        };
      } finally {
        XdRemuxFFI.freeResult(assembled);
      }
    } catch (e) {
      // Any error here must fall back to software encoding, not fail the item.
      return null;
    } finally {
      if (prepared != null) {
        XdRemuxFFI.freePrepared(prepared);
      }
    }
  }

  // Dispatch, completion and tile progress do not invalidate sibling cards.
  // Round boundaries and queue edits still refresh the whole page.
  void _notifyCardUpdate(QueueItem item, {bool progressOnly = false}) {
    if (!mounted) return;
    final updates = _cardUpdates[item.id];
    if (updates != null) updates.value++;
    _progressUpdates.value++;
    if (!progressOnly || _photoDetailsFlight.itemId == item.id) {
      _queueRevision.value++;
    }
  }

  void _startProgressTimer() {
    _progressTimer?.cancel();
    _progressTimer = Timer.periodic(const Duration(milliseconds: 150), (_) {
      if (!mounted || !_isProcessing) return;
      try {
        for (int i = 0; i < _queue.length; i++) {
          final item = _queue[i];
          if (item.status == QueueItemStatus.running &&
              item.progressHandle != 0) {
            final progress = XdRemuxService.readProgress(
              ConversionRequest(
                id: item.id,
                backend: item.backend,
                inputPath: item.inputPath,
                outputPath: item.outputPath,
                oppoCompat: 0,
                oppoCameraTail: 255,
                progressHandle: item.progressHandle,
              ),
            );
            final next = (
              stage: progress.stage,
              current: progress.current,
              total: progress.total,
            );
            if (next == item.progress) continue;
            item.progress = next;
            _notifyCardUpdate(item, progressOnly: true);
          }
        }
        // Sync progress to the foreground service notification.
        final round = _activeRound;
        final done = round?.stats.finished ?? _convertedCount + _skippedCount;
        final total = round?.stats.total ?? _totalFiles;
        final running = _queue
            .where((i) => i.status == QueueItemStatus.running)
            .map((i) => i.fileName)
            .take(3)
            .toList();
        final runningText = running.isEmpty
            ? ''
            : ' — ${running.join(', ')}${running.length < _queue.where((i) => i.status == QueueItemStatus.running).length ? '…' : ''}';
        ForegroundService.updateProgress(
          t('$done/$total 完成$runningText', '$done/$total done$runningText'),
        );
        // Keep the Windows tray tooltip in sync so the batch stays
        // observable while the window is hidden.
        if (Platform.isWindows && TrayService.isHidden) {
          TrayService.setToolTip(
            t('XDRemux — $done/$total 完成', 'XDRemux — $done/$total done'),
          );
        }
      } catch (_) {}
    });
  }

  void _finishActiveRoundIfDone() {
    final round = _activeRound;
    final schedule = _activeSchedule;
    if (!_isProcessing ||
        round == null ||
        schedule == null ||
        !schedule.exhausted ||
        schedule.runningCount != 0) {
      return;
    }
    round.finished = true;
    _progressTimer?.cancel();
    setState(() {
      _isProcessing = false;
      _currentConcurrency = 0;
      _currentFileName = '';
    });
    _lastCompletedRound = round;
    _activeRound = null;
    _activeSchedule = null;
    _updateStatusText();
    ForegroundService.stop();
    _onBatchComplete(round);
  }

  void _cancelConversion() {
    if (!_isProcessing) return;
    final round = _activeRound;
    final schedule = _activeSchedule;
    if (round == null || schedule == null) return;

    round.cancelRequested = true;
    final notStarted = schedule.cancelNotStarted();
    for (final itemId in notStarted) {
      final item = _queueItemById(itemId);
      if (item == null) continue;
      item.status = QueueItemStatus.cancelled;
      item.errorMessage = t('已取消', 'Cancelled');
      item.finishedAt = DateTime.now();
      item.progress = null;
      round.recordOutcome(itemId, item.status);
      _updateCheckpointForItem(item);
    }
    // Cancellation is scoped to this round and keyed by stable task IDs. A
    // running conversion is asked to stop, but the round stays active until
    // its isolate finishes its rollback/cleanup path.
    for (final itemId in schedule.running) {
      XdRemuxService.cancel(itemId);
    }
    setState(() {
      _statusText = t('正在取消…', 'Cancelling…');
    });
    _saveCheckpoint();
    _finishActiveRoundIfDone();
  }

  // ---------------------------------------------------------------------------
  // Checkpoint (M6)
  // ---------------------------------------------------------------------------

  void _persistQueueEditCheckpoint() {
    final configHash = CheckpointService.computeConfigHash(_config);
    if (_checkpoint == null || _checkpoint!.header.configHash != configHash) {
      _initCheckpoint();
    } else {
      _syncCheckpointQueueItems();
    }
  }

  /// Persist per-photo edits into an existing resume record without
  /// discarding completed items. The checkpoint is intentionally queue-shaped
  /// rather than round-shaped: a single-item conversion must leave every
  /// unselected pending/blocked photo resumable after restart.
  void _syncCheckpointQueueItems({bool persist = true}) {
    final checkpoint = _checkpoint;
    if (checkpoint == null) return;
    final byId = <String, int>{
      for (var i = 0; i < checkpoint.items.length; i++)
        if (checkpoint.items[i].queueId != null)
          checkpoint.items[i].queueId!: i,
    };
    final byPath = <String, int>{
      for (var i = 0; i < checkpoint.items.length; i++)
        checkpoint.items[i].inputPath: i,
    };
    for (final item in _queue) {
      final current = CheckpointService.createItemsFromQueue([item]).single;
      final index = byId[item.id] ?? byPath[item.inputPath];
      if (index == null) {
        checkpoint.items.add(current);
      } else {
        checkpoint.items[index] = current;
      }
    }
    if (persist) _saveCheckpoint();
  }

  /// Initialize checkpoint at the start of a batch conversion.
  /// If resuming, keep existing completed items; otherwise create fresh.
  void _initCheckpoint() {
    final configHash = CheckpointService.computeConfigHash(_config);

    if (_checkpoint != null && _checkpoint!.header.configHash == configHash) {
      // Resuming: refresh the queue-shaped record while preserving the
      // original batch header.
      _syncCheckpointQueueItems(persist: false);
    } else {
      // Fresh start: create new checkpoint from queue
      _checkpoint = Checkpoint(
        header: CheckpointHeader(
          configHash: configHash,
          totalJobs: _queue.length,
          startedAt: DateTime.now(),
          appVersion: _version,
        ),
        items: CheckpointService.createItemsFromQueue(_queue),
      );
    }
    _saveCheckpoint();
  }

  /// Update checkpoint status for a completed queue item and persist.
  void _updateCheckpointForItem(QueueItem item) {
    if (_checkpoint == null) return;

    final CheckpointItemStatus cpStatus;
    switch (item.status) {
      case QueueItemStatus.converted:
        cpStatus = CheckpointItemStatus.converted;
      case QueueItemStatus.skippedExisting:
        cpStatus = CheckpointItemStatus.skippedExisting;
      case QueueItemStatus.skippedPolicy:
        cpStatus = CheckpointItemStatus.skippedPolicy;
      case QueueItemStatus.failed:
        cpStatus = CheckpointItemStatus.failed;
      default:
        return; // Don't record non-terminal states
    }

    CheckpointService.updateItemStatus(_checkpoint!, item, cpStatus);
    _saveCheckpoint();
  }

  /// Persist current checkpoint to disk.
  void _saveCheckpoint() {
    if (_checkpoint == null) return;
    CheckpointService.save(_checkpoint!);
  }

  /// Called when one confirmed execution round finishes. Queue-wide cards
  /// keep their own states; every aggregate below is scoped to this round.
  void _onBatchComplete(PhotoExecutionRound round) {
    final stats = round.stats;

    if (_checkpoint != null) {
      final hasRecoverableWork = _queue.any(
        (item) =>
            item.status == QueueItemStatus.pending ||
            item.status == QueueItemStatus.failed ||
            item.status == QueueItemStatus.cancelled,
      );
      if (hasRecoverableWork) {
        // Pending, blocked, cancelled and failed photos must survive a
        // single-item round or an app restart.
        _saveCheckpoint();
      } else {
        // No recoverable work remains. Retain materialized input copies for
        // outputs still residing in the active queue, but remove the resume
        // record itself.
        unawaited(CheckpointService.delete());
        _checkpoint = null;
      }
    }

    final roundFailedItems = _queue
        .where((item) => round.failedIds.contains(item.id))
        .toList();
    final unsupported = roundFailedItems
        .where((item) => _isFormatUnsupported(item.errorMessage))
        .length;
    final failedDetail = unsupported > 0 && unsupported < stats.failed
        ? t(
            '失败 ${stats.failed}（其中 $unsupported 个格式不支持）',
            'Failed ${stats.failed} ($unsupported unsupported format)',
          )
        : t('失败 ${stats.failed}', 'Failed ${stats.failed}');
    final outcomeParts = <String>[
      t('成功 ${stats.converted}', 'succeeded ${stats.converted}'),
      if (stats.skipped > 0)
        t('跳过 ${stats.skipped}', 'skipped ${stats.skipped}'),
      if (stats.failed > 0) failedDetail,
      if (stats.cancelled > 0)
        t('取消 ${stats.cancelled}', 'cancelled ${stats.cancelled}'),
    ];
    if (mounted && stats.finished > 0) {
      setState(() {
        _statusText = stats.failed > 0
            ? t(
                '完成：${outcomeParts.join('，')}',
                'Done: ${outcomeParts.join(', ')}',
              )
            : stats.cancelled > 0
            ? t(
                '已取消：${outcomeParts.join('，')}',
                'Cancelled: ${outcomeParts.join(', ')}',
              )
            : stats.skippedPolicy > 0
            ? t(
                '完成：成功 ${stats.converted}，${stats.skippedPolicy} 个按策略跳过',
                'Done: ${stats.converted} succeeded, ${stats.skippedPolicy} skipped by policy',
              )
            : t(
                '全部完成：${stats.converted} 个文件',
                'All done: ${stats.converted} files',
              );
      });
    }

    if (stats.converted + stats.skipped + stats.failed > 0) {
      NotificationService.notifyBatchComplete(
        converted: stats.converted,
        skipped: stats.skipped,
        failed: stats.failed,
        cancelled: stats.cancelled,
        failedUnsupported: unsupported,
      );
      if (mounted) {
        final outcome = stats.failed > 0
            ? t('完成（有失败）', 'Done (with failures)')
            : stats.cancelled > 0
            ? t('已取消', 'Cancelled')
            : t('完成', 'Done');
        final summary = t(
          '$outcome，成功 ${stats.converted} 个',
          '$outcome, ${stats.converted} succeeded',
        );
        ScaffoldMessenger.of(context)
          ..hideCurrentSnackBar()
          ..showSnackBar(SnackBar(content: Text(summary)));
      }
    }

    // Mobile: auto-save only outputs newly converted in this round. Outputs
    // skipped because they already existed, or produced by earlier rounds,
    // are deliberately not saved again.
    final newlyConverted = newlyConvertedItemsForRound(_queue, round);
    if (_isMobileGalleryPlatform &&
        round.tasks.first.config.autoSaveToGallery &&
        newlyConverted.isNotEmpty) {
      unawaited(
        _saveItemsToGallery(newlyConverted, config: round.tasks.first.config),
      );
    }

    if (Platform.isWindows) TrayService.setToolTip('XDRemux');
  }

  String _backendError(ConversionBackend backend, String message) {
    if (backend == ConversionBackend.rust) {
      return CodecDiagnostics.describe(
        message,
        english: uiLanguage == AppLanguage.english,
      );
    }
    if (backend == ConversionBackend.swift &&
        !message.startsWith(t('Swift 后端', 'Swift backend'))) {
      return t('Swift 后端：$message', 'Swift backend: $message');
    }
    return message;
  }

  // Limit entrance feedback to small intakes. Restored items bypass this path.
  void _appendPhoto(QueueItem item, int intakeSize) {
    if (_queue.isEmpty) _queueScroll = PageStorageBucket();
    _queue.add(item);
    if (intakeSize <= 8) _enteringCards.add(item.id);
  }

  // Capture only mounted slots before removal. List rows have varying heights,
  // whereas grid cells can move between rows into a previous cell's position.
  void _prepareCardShifts(Set<String> removed) {
    if (removed.isEmpty || reduceQueueMotion(context)) return;
    final narrow = MediaQuery.sizeOf(context).width < 600;
    final slots = <int, Offset>{};
    ScrollPosition? scroll;
    var removedHeight = 0.0;
    var removedCount = 0;
    for (var i = 0; i < _queue.length; i++) {
      final id = _queue[i].id;
      final removing = removed.contains(id);
      if (removing) removedCount++;
      final slot = _photoCardSlot(id, narrow: narrow);
      final card = _photoCardKeys[slot]?.currentContext;
      final box = card?.findRenderObject();
      if (card == null || box is! RenderBox || !box.attached || !box.hasSize) {
        continue;
      }
      // A focused InkWell can outlive its painted slot in the sliver cache.
      final position = box.localToGlobal(Offset.zero);
      if (!position.isFinite) continue;
      scroll ??= Scrollable.of(card).position;
      slots[i] = position;
      if (removing) {
        removedHeight += box.size.height + _queueRowGap;
      } else if (removedCount > 0) {
        final target = slots[i - removedCount];
        if (narrow) {
          _cardShifts[id] = Offset(0, removedHeight);
        } else if (target != null) {
          _cardShifts[id] = position - target;
        }
      }
    }

    // At the end of the queue the viewport itself moves as the scroll extent
    // shrinks. Subtract that movement, including for cards before the deletion.
    if (scroll == null || scroll.pixels <= 0) return;
    if (!narrow) {
      final last = slots[_queue.length - 1];
      final newLast = slots[_queue.length - 1 - removedCount];
      if (last == null || newLast == null) return;
      removedHeight = last.dy - newLast.dy;
    }
    final correction = (removedHeight - scroll.extentAfter).clamp(
      0.0,
      scroll.pixels,
    );
    if (correction == 0) return;
    for (final i in slots.keys) {
      final id = _queue[i].id;
      _cardShifts[id] =
          (_cardShifts[id] ?? Offset.zero) - Offset(0, correction);
    }
  }

  void _clearQueue() {
    if (!_canEditQueue) return;
    final removedPaths = _queue.map((item) => item.inputPath).toList();
    final oldCheckpoint = _checkpoint;
    setState(() {
      for (final item in _queue) {
        _forgetPhotoCard(item.id);
      }
      _queue.clear();
      _statusText = t('就绪', 'Ready');
      _currentFileName = '';
    });
    _releaseQueueInputs({
      ...removedPaths,
      if (oldCheckpoint != null)
        for (final item in oldCheckpoint.items) item.inputPath,
    });
    unawaited(CheckpointService.cleanupAllMaterializedInputs());
  }

  void _clearCompleted() {
    if (!_canEditQueue) return;
    final removed = {
      for (final item in _queue)
        if (item.status == QueueItemStatus.converted ||
            item.status == QueueItemStatus.skippedExisting ||
            item.status == QueueItemStatus.skippedPolicy)
          item.id: item.inputPath,
    };
    _prepareCardShifts(removed.keys.toSet());
    setState(() {
      _queue.removeWhere((item) => removed.containsKey(item.id));
      for (final id in removed.keys) {
        _forgetPhotoCard(id);
      }
      if (_queue.isEmpty) {
        _statusText = t('就绪', 'Ready');
      }
    });
    _releaseQueueInputs(removed.values.toSet());
  }

  void _retryFailed() {
    if (!_canEditQueue) return;
    // Failed items are already batch candidates. Keep their error state
    // visible through preflight; only the confirmed execution round consumes
    // it for the IDs actually selected.
    unawaited(_startConversion());
  }

  void _reconvertAll() {
    if (!_canEditQueue) return;
    final terminalIds = <String>{
      for (final item in _queue)
        if (item.status.isTerminal) item.id,
    };
    if (terminalIds.isEmpty) return;
    // The button itself is the explicit redo intent. Preflight still gets its
    // overwrite confirmation, and cancelling it leaves every terminal state
    // untouched; only confirmed round membership consumes the intent.
    unawaited(_startConversion(explicitRerunIds: terminalIds));
  }

  void _removeItemById(String itemId) {
    final index = _queue.indexWhere((item) => item.id == itemId);
    if (index >= 0) _removeItem(index);
  }

  void _removeItem(int index) {
    if (!_canEditQueue) return;
    final removed = _queue[index];
    _prepareCardShifts({removed.id});
    setState(() {
      _queue.removeAt(index);
      if (_queue.isEmpty) {
        _statusText = t('就绪', 'Ready');
      }
    });
    _forgetPhotoCard(removed.id);
    _releaseQueueInputs([removed.inputPath]);
  }

  void _releaseQueueInputs(Iterable<String> paths) {
    unawaited(
      CheckpointService.releaseQueueInputs(
        paths,
        persist: () async {
          if (_checkpoint == null) return;
          if (_queue.isEmpty) {
            await CheckpointService.delete();
            _checkpoint = null;
          } else {
            await _saveTransferQueue();
          }
        },
      ).catchError((Object _) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text(t('无法保存队列变更', 'Could not save queue changes')),
            ),
          );
        }
      }),
    );
  }

  void _openOrganizePage() {
    Navigator.of(
      context,
    ).push(MaterialPageRoute(builder: (_) => const OrganizePage()));
  }

  Future<void> _openTransfer({
    List<String> paths = const [],
    String? source,
  }) async {
    _transfer ??= TransferController.instance;
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => TransferPage(
          controller: _transfer,
          initialPaths: paths,
          sourceLabel: source,
          autoReceive: true,
          sources: [
            for (final item in _queue)
              if (File(item.inputPath).existsSync())
                TransferSource(
                  name: item.inputPath.split(Platform.pathSeparator).last,
                  originals: originalTransferPaths(item),
                  converted:
                      item.isSuccessful && File(item.outputPath).existsSync()
                      ? outputTransferPaths(item)
                      : const [],
                ),
          ],
        ),
      ),
    );
  }

  // ---------------------------------------------------------------------------
  // Drag & drop
  // ---------------------------------------------------------------------------

  Widget _buildDropTarget(BuildContext context, Widget child) {
    // Drag & drop is desktop-only. On touch platforms the DragTarget joins
    // the gesture arena and can swallow the tap that should open the
    // output menu.
    if (PlatformX.isMobile) return child;
    return DragTarget<List<String>>(
      onWillAcceptWithDetails: (_) => _canEditQueue,
      onAcceptWithDetails: (details) => _handleDrop(details.data),
      builder: (context, candidate, rejected) {
        final isHovering = candidate.isNotEmpty && _canEditQueue;
        return Stack(
          children: [
            child,
            if (isHovering)
              Positioned.fill(
                child: Container(
                  color: Theme.of(context).colorScheme.primary.withAlpha(30),
                  child: Center(
                    child: Icon(
                      Icons.cloud_upload,
                      size: 64,
                      color: Theme.of(context).colorScheme.primary,
                    ),
                  ),
                ),
              ),
          ],
        );
      },
    );
  }

  Future<void> _handleDrop(List<String> paths) =>
      _enqueuePaths(paths, verb: t('拖入', 'Dropped'));

  /// Shared intake for desktop drop and Android share: classifies each
  /// supported path and appends it to the queue, then reports how many
  /// files were added and how many were ignored as non-HEIC.
  Future<TransferIntakeStatus> _enqueuePaths(
    List<String> paths, {
    required String verb,
    int ignored = 0,
    TransferInput? transferInput,
  }) {
    if (transferInput == null && TransferQueue.importing) {
      // A share or drop cannot be resent from here, so hold it until the
      // transfer import or storage scan releases the inputs.
      return TransferQueue.whenIdle().then((_) {
        if (!mounted) return TransferIntakeStatus.rejected;
        return _enqueuePaths(paths, verb: verb, ignored: ignored);
      });
    }
    return TransferQueue.withAdmission(
      () => _runQueueIntake(
        () => _enqueuePathsNow(
          paths,
          verb: verb,
          ignored: ignored,
          transferInput: transferInput,
        ),
      ),
    );
  }

  Future<TransferIntakeStatus> _enqueuePathsNow(
    List<String> paths, {
    required String verb,
    int ignored = 0,
    TransferInput? transferInput,
  }) async {
    final existing = _queue.map((item) => item.inputPath).toSet();
    final queuedBefore = Set<String>.of(existing);
    final layers = RequestedLayers.of(_config);
    int added = 0;
    int skippedExisting = 0;
    final unsupportedPortraitFiles = <QueueItem>[];
    final planRefusedFiles = <(QueueItem, PlanRefusal)>[];
    final stopwatch = Stopwatch()..start();
    var lastRefreshMs = 0;

    // Separate companion videos (.mov/.mp4) dropped alongside stills.
    final stillPaths = <String>[];
    final droppedMoviesByStem = <String, List<String>>{};
    for (final p in paths) {
      if (isCompanionVideoPath(p)) {
        final materialized = transferInput != null
            ? p
            : await CheckpointService.materializeTemporaryInput(p);
        droppedMoviesByStem
            .putIfAbsent(normalizedFileStem(materialized), () => [])
            .add(materialized);
      } else {
        stillPaths.add(p);
      }
    }
    final consumedMovieStems = <String>{};

    // Same in-order lookahead as the picker intake: persist and probe a few
    // supported files ahead on background isolates.
    final prepared = List<Future<_PreparedInput>?>.filled(
      stillPaths.length,
      null,
    );
    Future<_PreparedInput> prepareAt(int i) => prepared[i] ??= () async {
      try {
        final resolvedPath = stillPaths[i];
        if (!isSupportedInputPath(resolvedPath)) {
          return _PreparedInput(resolvedPath);
        }
        // Shared-media intake and some picker implementations hand us a cache
        // path. Use the same persistent materialization path as file picking
        // so share/drop and picker have identical resume semantics.
        final path = transferInput != null
            ? resolvedPath
            : await CheckpointService.materializeTemporaryInput(resolvedPath);
        final stem = normalizedFileStem(path);
        final matchedMovies = droppedMoviesByStem[stem];
        final explicitMovie = matchedMovies != null && matchedMovies.length == 1
            ? matchedMovies.first
            : null;
        if (explicitMovie != null) consumedMovieStems.add(stem);
        return await _PreparedInput.prepare(
          path,
          skip: queuedBefore.contains(path),
          layers: layers,
          explicitAppleLiveMoviePath: explicitMovie,
        );
      } catch (error, stack) {
        return _PreparedInput.failed(error, stack);
      }
    }();

    for (var index = 0; index < stillPaths.length; index++) {
      final resolvedPath = stillPaths[index];
      if (!isSupportedInputPath(resolvedPath)) {
        ignored++;
        continue;
      }
      for (
        var ahead = index;
        ahead < stillPaths.length && ahead < index + _importLookahead;
        ahead++
      ) {
        prepareAt(ahead);
      }
      final input = await prepareAt(index);
      prepared[index] = null;
      final path = input.pathOrThrow()!;
      if (existing.contains(path)) continue;
      try {
        String effectivePath = path;
        var probe = await input.probeResult();
        if (probe.isExistingStill) {
          final donor = transferInput == null
              ? _findOriginalDonorForConvertedFile(path)
              : null;
          if (donor != null && !existing.contains(donor)) {
            debugPrint(
              '[XDRemux][reconvert] Auto-resolved converted file $path to donor $donor',
            );
            effectivePath = donor;
            probe = await ImportProbe.run(
              donor,
              checkConverted: false,
              layers: layers,
            );
          } else if (_config.skipExisting && probe.isRequestedOutput) {
            skippedExisting++;
            continue;
          }
        }
        final item = await _queueItemFromProbe(
          effectivePath,
          probe,
          fallbackDir: _androidOutputDir,
        );
        if (item.status == QueueItemStatus.failed) {
          final refusal = _planRefusalForItem(item);
          if (refusal != null) {
            planRefusedFiles.add((item, refusal));
          } else {
            unsupportedPortraitFiles.add(item);
          }
        }
        _appendPhoto(item, stillPaths.length);
        existing.add(effectivePath);
        added++;
      } catch (_) {
        // Keep the intake responsive even if metadata classification fails.
      } finally {
        if (mounted &&
            stopwatch.elapsedMilliseconds - lastRefreshMs >= _intakeRefreshMs) {
          lastRefreshMs = stopwatch.elapsedMilliseconds;
          setState(() {});
        }
      }
    }
    for (final entry in droppedMoviesByStem.entries) {
      if (consumedMovieStems.contains(entry.key) || entry.value.length != 1) {
        continue;
      }
      final moviePath = entry.value.first;
      for (final item in _queue) {
        if (!item.inputPath.toLowerCase().endsWith('.heic') &&
            !item.inputPath.toLowerCase().endsWith('.heif')) {
          continue;
        }
        if (normalizedFileStem(item.inputPath) != entry.key ||
            isTransferLivePhotoInput(item.inputPath, item.appleLiveMoviePath)) {
          continue;
        }
        final verified = await _verifyAppleLivePairOnBackground(
          item.inputPath,
          moviePath,
        );
        if (verified['paired'] == true) {
          item.appleLiveMoviePath = moviePath;
          item.appleLivePairError = null;
          item.appleLiveTimestampUs =
              (verified['presentationTimestampUs'] as num?)?.toInt();
          item.appleLiveTimestampSource =
              verified['presentationTimestampSource'] as String?;
          await _replanItemAfterCapabilityChange(item);
          added++;
          break;
        } else {
          item.appleLivePairError = verified['errorMessage'] as String?;
        }
      }
    }
    debugPrint(
      '[XDRemux][intake] $added of ${paths.length} added in '
      '${stopwatch.elapsedMilliseconds} ms',
    );
    if (added > 0) {
      _preflightIssues.clear();
      _validateOutputPlans();
      _updateStatusText();
    }
    if (added == 0 && ignored == 0 && skippedExisting == 0) {
      return TransferIntakeStatus.failed;
    }

    final parts = <String>[];
    if (added > 0) parts.add(t('已$verb $added 个文件', '$verb $added files'));
    if (skippedExisting > 0)
      parts.add(
        t(
          '跳过 $skippedExisting 个无需转换',
          'Skipped $skippedExisting needing no conversion',
        ),
      );
    if (ignored > 0)
      parts.add(t('忽略 $ignored 个非 HEIC', 'Ignored $ignored non-HEIC'));
    if (planRefusedFiles.isNotEmpty) {
      parts.add(
        t(
          '${planRefusedFiles.length} 个无法转换',
          '${planRefusedFiles.length} cannot be converted',
        ),
      );
    }
    final summary = parts.isEmpty
        ? t('未添加新文件', 'No new files added')
        : parts.join(t('，', ', '));
    setState(() => _currentFileName = summary);
    if (unsupportedPortraitFiles.isNotEmpty && mounted) {
      await _showPortraitImportRejection(unsupportedPortraitFiles);
    }
    if (planRefusedFiles.isNotEmpty && mounted) {
      await _showPlanRefusal(planRefusedFiles);
    }
    if (ignored > 0 || skippedExisting > 0 || verb == t('接收', 'Received')) {
      if (!mounted) return TransferIntakeStatus.failed;
      final snackText = skippedExisting > 0
          ? t(
              '$skippedExisting 个文件已是当前设置要生成的 HDR 照片，无需转换',
              '$skippedExisting files already are the HDR photos the current settings would produce and need no conversion',
            )
          : summary;
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(SnackBar(content: Text(snackText)));
    }
    return added > 0
        ? TransferIntakeStatus.added
        : ignored > 0
        ? TransferIntakeStatus.unsupported
        : TransferIntakeStatus.rejected;
  }

  Future<TransferIntakeAck> _acceptTransferInput(TransferInput input) async {
    if (!mounted || _isProcessing || _activeConversions > 0) {
      return const TransferIntakeAck(TransferIntakeStatus.rejected);
    }
    if (!isSupportedInputPath(input.path)) {
      return const TransferIntakeAck(TransferIntakeStatus.unsupported);
    }
    final previous = _queue.where((q) => q.inputPath == input.path).toList();
    final ack = previous.isNotEmpty
        ? const TransferIntakeAck(TransferIntakeStatus.duplicate)
        : input.moviePath != null
        ? await TransferQueue.withAdmission(
            () => _runQueueIntake(() => _enqueueTransferLivePhoto(input)),
          )
        : TransferIntakeAck(
            await _enqueuePaths(
              [input.path],
              verb: t('接收', 'Received'),
              transferInput: input,
            ),
          );
    final items = _queue.where((q) => q.inputPath == input.path).toList();
    if (items.isEmpty) return ack;
    await _saveTransferQueue();
    return TransferIntakeAck(ack.status, queueId: items.first.id);
  }

  Future<TransferIntakeAck> _enqueueTransferLivePhoto(
    TransferInput input,
  ) async {
    final movie = input.moviePath!;
    final layers = RequestedLayers.of(_config);
    final prepared = await _PreparedInput.prepare(
      input.path,
      skip: false,
      layers: layers,
      explicitAppleLiveMoviePath: movie,
    );
    final discovery = prepared.probe?.appleLiveDiscovery;
    if (discovery?['found'] != true || discovery?['moviePath'] != movie) {
      return TransferIntakeAck(
        TransferIntakeStatus.unsupported,
        reason: discovery?['code'] == 'live_photo_pair_mismatch'
            ? 'live_photo_pair_mismatch'
            : 'unsupported_live_photo',
      );
    }

    final item = await _queueItemFromProbe(
      input.path,
      prepared.probe!,
      fallbackDir: _androidOutputDir,
      queueId: 'transfer-${input.receiptId}',
    );
    _appendPhoto(item, 1);
    _preflightIssues.clear();
    _validateOutputPlans();
    _updateStatusText();
    return const TransferIntakeAck(TransferIntakeStatus.added);
  }

  Future<void> _saveTransferQueue() async {
    final checkpoint = Checkpoint(
      header: CheckpointHeader(
        configHash: CheckpointService.computeConfigHash(_config),
        totalJobs: _queue.length,
        startedAt: DateTime.now(),
        appVersion: _version,
      ),
      items: CheckpointService.createItemsFromQueue(_queue),
    );
    _checkpoint = checkpoint;
    await CheckpointService.save(checkpoint, requirePersistence: true);
  }

  void _revealInExplorer(String path) {
    if (Platform.isWindows) {
      Process.run('explorer', ['/select,', path]);
    } else if (Platform.isMacOS) {
      Process.run('open', ['-R', path]);
    } else if (Platform.isLinux) {
      // Open containing directory. Goes through FileActionService because
      // xdg-open never returns on desktops it does not know (Hyprland);
      // gio open there returns right after dbus activation.
      FileActionService.openFile(File(path).parent.path);
    } else if (Platform.isAndroid || Platform.isIOS) {
      // Mobile: open file with system default app (Gallery/file viewer).
      FileActionService.openFile(path).then((ok) {
        if (!ok && mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text(t('无法打开: $path', 'Cannot open: $path')),
              duration: const Duration(seconds: 3),
            ),
          );
        }
      });
    }
  }

  void _revealOutputs() {
    final outputs = _queue
        .where((item) => item.isSuccessful)
        .map((item) => item.outputPath)
        .toList();
    if (outputs.isEmpty) return;
    if (Platform.isWindows) {
      Process.run('explorer', ['/select,', outputs.first]);
    } else if (Platform.isMacOS) {
      Process.run('open', ['-R', outputs.first]);
    } else if (Platform.isAndroid || Platform.isIOS) {
      _revealInExplorer(outputs.first);
    }
  }

  // Queue only the gallery writes. Conversion can continue while the platform
  // is importing a video or waiting for the user to grant access.
  Future<void> _enqueueGalleryWrite(
    Future<String> Function() write, {
    Future<void> Function()? cleanup,
  }) {
    return _galleryWrites = _galleryWrites.then((_) async {
      String message;
      try {
        message = await write();
      } catch (error) {
        message = t('保存到图库失败：$error', 'Could not save to gallery: $error');
      } finally {
        if (cleanup != null) {
          try {
            await cleanup();
          } catch (error) {
            debugPrint('[XDRemux][gallery] snapshot cleanup failed: $error');
          }
        }
      }
      if (mounted) {
        try {
          ScaffoldMessenger.of(
            context,
          ).showSnackBar(SnackBar(content: Text(message)));
        } catch (error) {
          debugPrint(
            '[XDRemux][gallery] save result presentation failed: $error',
          );
        }
      }
    });
  }

  // A later edit can replace the queue item's planned path and modes before
  // the gallery gets to this request. Keep its published result and album.
  QueueItem _galleryResult(QueueItem item, ConversionConfig config) =>
      QueueItem(
        id: item.id,
        inputPath: item.inputPath,
        outputPath: item.outputPath,
        status: item.status,
        huaweiHdr: item.huaweiHdr,
        redoPending: item.redoPending,
        redoResultPath: item.redoResultPath,
        redoResultUsesInput: item.redoResultUsesInput,
        motionPhoto: item.motionPhoto,
        motionPhotoMode: item.motionPhotoMode,
        completedMotionPhotoMode: item.completedMotionPhotoMode,
        appleLiveMoviePath: item.appleLiveMoviePath,
        appleLivePhotoMode: item.appleLivePhotoMode,
        completedAppleLivePhotoMode: item.completedAppleLivePhotoMode,
        publishedOutputPaths: List.of(item.publishedOutputPaths),
        captureModeFolderName: _galleryAlbum(item, config),
      );

  String _gallerySnapshotKey(String path) {
    final absolute = File(path).absolute.path;
    return Platform.isMacOS || Platform.isIOS || Platform.isWindows
        ? absolute.toLowerCase()
        : absolute;
  }

  Future<void> _waitForGallerySnapshots(Iterable<String> paths) async {
    final keys = paths.map(_gallerySnapshotKey).toSet();
    if (keys.isEmpty) return;
    while (true) {
      final pending = <Future<void>>[];
      for (final key in keys) {
        final waits = _pendingGallerySnapshots[key];
        if (waits != null) pending.addAll(waits);
      }
      if (pending.isEmpty) return;
      await Future.wait(pending);
    }
  }

  /// Capture the facts for one batch before any copy can yield. Registering
  /// every path up front is what protects later batch members while an earlier
  /// large video is still being copied.
  List<_GallerySnapshotJob> _prepareGallerySnapshotJobs(
    Iterable<QueueItem> items, {
    required ConversionConfig config,
  }) {
    final jobs = <_GallerySnapshotJob>[];
    for (final item in items) {
      final snapshot = _galleryResult(item, config);
      final primary = resultOutputPathFor(snapshot);
      final sourcePaths = resultUsesInputFor(snapshot) || primary.isEmpty
          ? const <String>[]
          : currentOutputFilePaths(snapshot);
      var publicationValid = true;
      if (sourcePaths.isNotEmpty && snapshot.publishedOutputPaths.isNotEmpty) {
        final published = Set<String>.of(snapshot.publishedOutputPaths);
        publicationValid = sourcePaths.every(published.contains);
      }
      final copyRequired = sourcePaths.isNotEmpty && publicationValid;
      final keys = copyRequired
          ? sourcePaths.map(_gallerySnapshotKey).toSet()
          : <String>{};
      final job = _GallerySnapshotJob(
        snapshot: snapshot,
        primary: primary,
        sourcePaths: sourcePaths,
        keys: keys,
        copyRequired: copyRequired,
      );
      for (final key in keys) {
        _pendingGallerySnapshots
            .putIfAbsent(key, () => <Future<void>>[])
            .add(job.copyComplete.future);
      }
      jobs.add(job);
    }
    return jobs;
  }

  void _releaseGallerySnapshotJob(_GallerySnapshotJob job) {
    for (final key in job.keys) {
      final waits = _pendingGallerySnapshots[key];
      waits?.remove(job.copyComplete.future);
      if (waits != null && waits.isEmpty) {
        _pendingGallerySnapshots.remove(key);
      }
    }
    if (!job.copyComplete.isCompleted) job.copyComplete.complete();
  }

  String _gallerySnapshotPreparationError() => t(
    '无法创建图库快照，已取消该项保存。',
    'Could not freeze the output for gallery saving; this item was not saved.',
  );

  GalleryExportResult _gallerySnapshotFailureResult(
    QueueItem item,
    String errorMessage,
  ) {
    final paired = hasLivePhotoOutput(item);
    final iosPair =
        paired && _outputExports.destination.operatingSystem == 'ios';
    final expected = paired ? 2 : currentOutputFilePaths(item).length;
    return GalleryExportResult(
      iosPair
          ? GalleryExportKind.livePhoto
          : paired
          ? GalleryExportKind.independentPair
          : GalleryExportKind.image,
      0,
      expected == 0 ? 1 : expected,
      errorMessage,
    );
  }

  /// Copy one frozen result into private scratch. The job's paths stay
  /// registered until this item finishes, independently of the other batch
  /// members. Returning a preparation error is deliberate: the asynchronous
  /// gallery write must never fall back to the mutable original path.
  Future<_PreparedGallerySave> _copyGallerySnapshotJob(
    _GallerySnapshotJob job,
  ) async {
    final snapshot = job.snapshot;
    if (!job.copyRequired) return _PreparedGallerySave(snapshot, null);
    Directory? scratch;
    try {
      if (!await File(job.primary).exists()) {
        return _PreparedGallerySave(
          snapshot,
          null,
          _gallerySnapshotPreparationError(),
        );
      }

      final bundle = livePhotoBundleDir(job.primary);
      if (bundle != null && hasLivePhotoOutput(snapshot)) {
        // Only the published pair goes into the snapshot. Count media files
        // here so an extra still or MOV cannot disappear before validation.
        final members = await Directory(bundle).list().where((entry) {
          if (entry is! File) return false;
          final name = entry.uri.pathSegments.last;
          return !name.startsWith('.') &&
              (transferImageName(name) || name.toLowerCase().endsWith('.mov'));
        }).length;
        if (members != 2) {
          return _PreparedGallerySave(
            snapshot,
            null,
            t(
              '实况包应只包含一张静帧和一个 MOV，请重新转换。',
              'The Live Photo bundle must contain one still and one MOV. Please convert again.',
            ),
          );
        }
      }
      final scratchParent = bundle == null
          ? File(job.primary).parent
          : Directory(bundle).parent;
      try {
        scratch = await scratchParent.createTemp('.xdremux-gallery-');
      } catch (_) {
        try {
          scratch = await Directory.systemTemp.createTemp('xdremux-gallery-');
        } catch (_) {
          return _PreparedGallerySave(
            snapshot,
            null,
            _gallerySnapshotPreparationError(),
          );
        }
      }

      final scratchDir = scratch;
      final expectedTargets = <String, String>{};
      final usedNames = <String>{};
      String? bundleCopyPath;
      if (bundle != null) {
        final bundleSegments = Directory(
          bundle,
        ).uri.pathSegments.where((part) => part.isNotEmpty);
        if (bundleSegments.isNotEmpty) {
          bundleCopyPath =
              '${scratchDir.path}${Platform.pathSeparator}${bundleSegments.last}';
          try {
            await Directory(bundleCopyPath).create();
          } catch (_) {}
        }
      }

      String? targetPathFor(String sourcePath) {
        final source = File(sourcePath);
        final segments = source.uri.pathSegments.where(
          (part) => part.isNotEmpty,
        );
        if (segments.isEmpty || !usedNames.add(segments.last)) return null;
        final insideBundle =
            bundle != null &&
            bundleCopyPath != null &&
            sourcePath.startsWith('$bundle${Platform.pathSeparator}');
        final parent = insideBundle ? bundleCopyPath : scratchDir.path;
        return '$parent${Platform.pathSeparator}${segments.last}';
      }

      for (final sourcePath in job.sourcePaths) {
        final targetPath = targetPathFor(sourcePath);
        if (targetPath == null) continue;
        expectedTargets[sourcePath] = targetPath;
        final source = File(sourcePath);
        if (!await source.exists()) continue;
        try {
          await source.copy(targetPath);
        } catch (_) {
          try {
            await File(targetPath).delete();
          } catch (_) {}
        }
      }
      if (bundle != null && bundleCopyPath != null) {
        final metadata = '$bundle${Platform.pathSeparator}metadata.plist';
        final metadataTarget =
            '$bundleCopyPath${Platform.pathSeparator}metadata.plist';
        try {
          if (await File(metadata).exists()) {
            await File(metadata).copy(metadataTarget);
          }
        } catch (_) {
          try {
            await File(metadataTarget).delete();
          } catch (_) {}
        }
      }

      final expectedPrimary = expectedTargets[job.primary];
      if (expectedPrimary == null) {
        try {
          await scratchDir.delete(recursive: true);
        } catch (_) {}
        return _PreparedGallerySave(
          snapshot,
          null,
          _gallerySnapshotPreparationError(),
        );
      }
      if (snapshot.hasRedoResult) {
        snapshot.redoResultPath = expectedPrimary;
      } else {
        snapshot.outputPath = expectedPrimary;
      }
      snapshot.publishedOutputPaths.addAll(expectedTargets.values);
      return _PreparedGallerySave(snapshot, scratchDir);
    } catch (_) {
      final scratchDir = scratch;
      if (scratchDir != null) {
        try {
          await scratchDir.delete(recursive: true);
        } catch (_) {}
      }
      return _PreparedGallerySave(
        snapshot,
        null,
        _gallerySnapshotPreparationError(),
      );
    } finally {
      _releaseGallerySnapshotJob(job);
    }
  }

  Future<void> _saveAllToGallery() async {
    if (_manualGallerySavePending) return;
    _manualGallerySavePending = true;
    try {
      await _saveItemsToGallery(
        _queue.where((item) => item.status == QueueItemStatus.converted),
        config: _config,
      );
    } finally {
      _manualGallerySavePending = false;
    }
  }

  Future<void> _saveItemsToGallery(
    Iterable<QueueItem> items, {
    required ConversionConfig config,
  }) async {
    final sourceItems = items.toList();
    if (sourceItems.isEmpty) return;
    final jobs = _prepareGallerySnapshotJobs(sourceItems, config: config);
    final prepared = <_PreparedGallerySave>[];
    final scratchDirs = <Directory>[];
    final exports = _outputExports;
    final preparationDone = Completer<void>();
    // Reserve this batch's position before the first copy can yield. The copy
    // itself stays outside the serialized importer, so unrelated conversions
    // are not held up by a slow gallery write ahead of this batch.
    final writeEnqueued = _enqueueGalleryWrite(
      () async {
        await preparationDone.future;
        final combined = <GalleryExportResult>[];
        for (final save in prepared) {
          try {
            final preparationError = save.preparationError;
            if (preparationError != null) {
              combined.add(
                _gallerySnapshotFailureResult(save.item, preparationError),
              );
            } else {
              // Import this frozen copy before the next item, then drop its
              // scratch so a large batch does not keep every snapshot until
              // the whole gallery write finishes.
              final batch = await exports.saveBatch([
                save.item,
              ], albumFor: (item) => item.captureModeFolderName);
              combined.addAll(batch.results);
            }
          } finally {
            final scratch = save.scratch;
            if (scratch != null) {
              try {
                await scratch.delete(recursive: true);
              } catch (_) {}
              scratchDirs.remove(scratch);
            }
          }
        }
        return GalleryExportBatchResult(combined).message;
      },
      cleanup: () async {
        for (final dir in scratchDirs) {
          try {
            await dir.delete(recursive: true);
          } catch (_) {}
        }
      },
    );
    try {
      for (final job in jobs) {
        final save = await _copyGallerySnapshotJob(job);
        prepared.add(save);
        final scratch = save.scratch;
        if (scratch != null) scratchDirs.add(scratch);
      }
    } finally {
      if (!preparationDone.isCompleted) preparationDone.complete();
    }
    await writeEnqueued;
  }

  Future<void> _saveOutputToGallery(QueueItem item) async {
    if (_manualGallerySavePending) return;
    if (!canSaveOutputToGallery(item)) return;
    _manualGallerySavePending = true;
    try {
      final job = _prepareGallerySnapshotJobs([item], config: _config).single;
      final save = await _copyGallerySnapshotJob(job);
      final exports = _outputExports;
      await _enqueueGalleryWrite(
        () async {
          final preparationError = save.preparationError;
          if (preparationError != null) {
            return _gallerySnapshotFailureResult(
              save.item,
              preparationError,
            ).message;
          }
          final result = await exports.save(
            save.item,
            album: save.item.captureModeFolderName,
          );
          return result.message;
        },
        cleanup: save.scratch == null
            ? null
            : () async {
                try {
                  await save.scratch!.delete(recursive: true);
                } catch (_) {}
              },
      );
    } finally {
      _manualGallerySavePending = false;
    }
  }

  @override
  Future<void> saveOutputForItem(QueueItem item) =>
      _saveOutputToGallery(_queueItemById(item.id) ?? item);

  @override
  Future<void> shareOutputForItem(QueueItem item) async {
    try {
      await _outputExports.share(item);
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(t('分享失败：$e', 'Share failed: $e'))),
        );
      }
    }
  }

  String _outputOpenTarget(QueueItem item) {
    final outputPath = resultOutputPathFor(item);
    return hasLivePhotoOutput(item)
        ? (livePhotoBundleDir(outputPath) ?? outputPath)
        : outputPath;
  }

  @override
  void revealOutputForItem(QueueItem item) {
    _revealInExplorer(_outputOpenTarget(item));
  }

  @override
  Future<void> openOutputForItem(QueueItem item) async {
    final openTarget = _outputOpenTarget(item);
    final opened = await FileActionService.openFile(openTarget);
    if (!opened && mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            t(
              '打开失败：文件不存在或无法打开 ($openTarget)',
              'Failed to open: file missing or unreadable ($openTarget)',
            ),
          ),
        ),
      );
    }
  }

  @override
  void showOutputActionsForItem(QueueItem item) {
    unawaited(_showOutputActions(item));
  }

  @override
  bool get canSendOriginal => TransferBindings.available;

  @override
  Future<void> sendOriginalForItem(QueueItem item) {
    return _openTransfer(
      paths: originalTransferPaths(item),
      source: t('原文件', 'Original file'),
    );
  }

  @override
  void removeQueueItem(String itemId) => _removeItemById(itemId);

  /// Gallery album for an output item: capture-mode folder name when
  /// categorize-by-mode is on and the mode was recognized, else 'XDRemux'.
  String? _galleryAlbum(QueueItem item, ConversionConfig config) {
    if (config.categorizeOutputByMode &&
        item.captureModeFolderName != null &&
        item.captureModeFolderName!.isNotEmpty) {
      return item.captureModeFolderName;
    }
    return null; // service default 'XDRemux'
  }

  String _galleryAlbumSubtitle(QueueItem item) {
    if (hasLivePhotoOutput(item)) {
      return Platform.isIOS
          ? t(
              '作为一个完整 Live Photo 保存到系统照片库',
              'Save one complete Live Photo to the system photo library',
            )
          : t(
              '保存 HEIF + MOV 两个独立文件；传输时请保留配对原件',
              'Save separate HEIF + MOV files; transfer both originals',
            );
    }
    final album = _galleryAlbum(item, _config) ?? 'XDRemux';
    if (Platform.isIOS) return t('相册「$album」', 'Album "$album"');
    // gal/MediaStore places image albums under Pictures/, not DCIM/.
    return 'Pictures/$album';
  }

  /// Presents output actions and only starts the native action after the
  /// bottom-sheet route has fully returned. Presenting UIKit while this route
  /// is still dismissing is rejected on iOS.
  Future<void> _showOutputActions(QueueItem item) async {
    final canUseOutput = canUseOutputResult(item);
    final canSaveOutput = canSaveOutputToGallery(item);
    final action = await showModalBottomSheet<_OutputAction>(
      context: context,
      useSafeArea: true,
      isScrollControlled: true,
      builder: (ctx) {
        return SafeArea(
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (canSaveOutput && _isMobileGalleryPlatform)
                  ListTile(
                    leading: const Icon(Icons.photo_library),
                    title: Text(
                      hasLivePhotoOutput(item)
                          ? (Platform.isIOS
                                ? t('保存 Live Photo', 'Save Live Photo')
                                : t('保存 HEIF + MOV', 'Save HEIF + MOV'))
                          : t('保存到相册', 'Save to gallery'),
                    ),
                    subtitle: Text(_galleryAlbumSubtitle(item)),
                    onTap: () => Navigator.pop(ctx, _OutputAction.save),
                  ),
                if (canUseOutput && FileActionService.canShareFiles)
                  ListTile(
                    leading: const Icon(Icons.share),
                    title: Text(
                      hasLivePhotoOutput(item)
                          ? (livePhotoBundleDir(resultOutputPathFor(item)) !=
                                    null
                                ? t('分享 .pvt 包', 'Share .pvt bundle')
                                : t('分享配对原文件', 'Share paired originals'))
                          : t('分享', 'Share'),
                    ),
                    subtitle: hasLivePhotoOutput(item)
                        ? Text(
                            livePhotoBundleDir(resultOutputPathFor(item)) !=
                                    null
                                ? (sharesLivePhotoBundleDirectly(
                                        Platform.operatingSystem,
                                      )
                                      ? t(
                                          '直接发送 .pvt 包，苹果设备收到即为 Live Photo',
                                          'Sends the .pvt bundle; Apple devices receive one Live Photo',
                                        )
                                      : t(
                                          '打包为 zip 发送；在 Mac 上解压后可导入照片',
                                          'Sent as a zip; unzip on a Mac and import into Photos',
                                        ))
                                : t(
                                    '一起发送 HEIF + MOV，不是仅静图',
                                    'Send HEIF + MOV together, not just the still',
                                  ),
                          )
                        : PlatformX.isOhos
                        ? Text(t('以文件发送原件', 'Send the original as a file'))
                        : null,
                    onTap: () => Navigator.pop(ctx, _OutputAction.share),
                  ),
                if (canUseOutput && TransferBindings.available)
                  ListTile(
                    leading: const Icon(Icons.send),
                    title: Text(t('局域网发送', 'Send over LAN')),
                    subtitle: Text(
                      t(
                        '发送转换结果；原文件可在互传页添加',
                        'Sends the converted file; add originals on the transfer page',
                      ),
                    ),
                    onTap: () => Navigator.pop(ctx, _OutputAction.sendOutput),
                  ),
                if (canUseOutput && Platform.isMacOS)
                  ListTile(
                    leading: const Icon(Icons.folder_open),
                    title: Text(t('在访达中显示', 'Reveal in Finder')),
                    subtitle: Text(
                      livePhotoBundleDir(resultOutputPathFor(item)) != null
                          ? t(
                              '定位生成的 .pvt 实况包',
                              'Show the generated .pvt bundle',
                            )
                          : t('定位已转换的输出文件', 'Show the converted output file'),
                    ),
                    onTap: () => Navigator.pop(ctx, _OutputAction.reveal),
                  ),
                if (canUseOutput)
                  ListTile(
                    leading: const Icon(Icons.open_in_new),
                    title: Text(t('打开', 'Open')),
                    subtitle: Text(
                      Platform.isMacOS
                          ? t('用系统默认应用打开', 'Open with system default app')
                          : t('用系统图库打开', 'Open with system gallery'),
                    ),
                    onTap: () => Navigator.pop(ctx, _OutputAction.open),
                  ),
                ListTile(
                  leading: const Icon(Icons.info_outline),
                  title: Text(t('照片详情', 'Photo details')),
                  subtitle: Text(
                    t(
                      '查看 EXIF、HDR 及实况参数',
                      'View EXIF, HDR, and live photo parameters',
                    ),
                  ),
                  onTap: () => Navigator.pop(ctx, _OutputAction.details),
                ),
                const Divider(height: 1),
                ListTile(
                  leading: const Icon(Icons.refresh),
                  title: Text(t('重新转换', 'Re-convert')),
                  subtitle: Text(
                    t(
                      '按当前设置重新转换并覆盖旧输出',
                      'Re-convert with current settings and overwrite',
                    ),
                  ),
                  onTap: () => Navigator.pop(ctx, _OutputAction.reconvert),
                ),
              ],
            ),
          ),
        );
      },
    );
    if (!mounted || action == null) return;

    // Give UIKit one frame after the Flutter route has disappeared.
    await Future<void>.delayed(const Duration(milliseconds: 100));
    if (!mounted) return;

    switch (action) {
      case _OutputAction.sendOutput:
        await _openTransfer(
          paths: outputTransferPaths(item),
          source: t('转换结果', 'Converted file'),
        );
      case _OutputAction.details:
        _showPhotoDetails(item);
      case _OutputAction.save:
        if (!canSaveOutputToGallery(item)) return;
        await saveOutputForItem(item);
      case _OutputAction.share:
        await shareOutputForItem(item);
      case _OutputAction.reveal:
        revealOutputForItem(item);
      case _OutputAction.open:
        await openOutputForItem(item);
      case _OutputAction.reconvert:
        unawaited(reconvertQueueItem(item.id));
    }
  }

  static String _makeId() {
    final ts = DateTime.now().microsecondsSinceEpoch;
    final ms = (DateTime.now().millisecondsSinceEpoch % 100000);
    return '${ts.toRadixString(36)}-${ms.toString().padLeft(5, '0')}';
  }

  // ---------------------------------------------------------------------------
  // UI
  // ---------------------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final compact = MediaQuery.sizeOf(context).width < 600;
    return PhotoDetailsFlightScope(
      controller: _photoDetailsFlight,
      child: KeyboardListener(
        focusNode: _captureFocusNode,
        onKeyEvent: _onKey,
        child: RepaintBoundary(
          key: _rootKey,
          child: Scaffold(
            appBar: _buildAppBar(theme, compact),
            bottomNavigationBar: compact && !_floatPrimaryAction
                ? _buildMobileActionBar(theme)
                : null,
            body: Stack(
              children: [
                Positioned.fill(
                  child: _buildDropTarget(context, _buildBody(theme, compact)),
                ),
                // Overlays sit above the home indicator: the body runs to
                // the screen edge once the bottom bar is gone.
                if (_hasVerticalBar)
                  Positioned(
                    left: _verticalBarOnLeft ? 6 : null,
                    right: _verticalBarOnLeft ? null : 6,
                    bottom: 10 + _overlayBottomInset(compact),
                    child: _buildTrailingBar(theme),
                  ),
                if (!_hasVerticalBar && _floatPrimaryAction)
                  Positioned(
                    right:
                        20 +
                        MediaQuery.paddingOf(context).right +
                        (_showSidePalette ? 56 : 0),
                    bottom: 20 + _overlayBottomInset(compact),
                    child: _buildPrimaryFab(theme),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildBody(ThemeData theme, bool compact) {
    final content = Column(
      children: [
        ListenableBuilder(
          listenable: _progressUpdates,
          builder: (context, _) => _buildProgressBar(theme),
        ),
        const Divider(height: 1),
        if (_queue.isNotEmpty)
          ListenableBuilder(
            listenable: _queueRevision,
            builder: (context, _) => _buildQueueSummary(theme),
          ),
        Expanded(
          child: Padding(
            padding: EdgeInsets.only(
              left: _leftContentInset,
              right: _rightContentInset,
              // Without the bottom bar the list runs to the screen edge; keep
              // the last row clear of the home indicator.
              bottom: _floatPrimaryAction
                  ? MediaQuery.paddingOf(context).bottom
                  : 0,
            ),
            child: _queue.isEmpty
                ? _buildEmptyState(theme)
                : _buildQueueView(theme, compact),
          ),
        ),
        if (_queue.isNotEmpty && !compact)
          ListenableBuilder(
            listenable: _queueRevision,
            builder: (context, _) => _buildFooter(theme),
          ),
      ],
    );
    if (_showSidePalette) {
      return Padding(
        padding: EdgeInsets.only(right: MediaQuery.paddingOf(context).right),
        child: Row(
          children: [
            Expanded(child: content),
            _buildSideToolPalette(theme),
          ],
        ),
      );
    }
    return content;
  }

  /// In-content fallback palette for side-inset windows that do NOT report a
  /// system vertical bar, and only where it does not starve the content
  /// (regular-width windows). Devices with a vertical bar use that strip
  /// instead, so the two never render together (landscape used to show both).
  bool get _showSidePalette =>
      !_hasVerticalBar &&
      MediaQuery.paddingOf(context).right >= 40 &&
      MediaQuery.sizeOf(context).width >= 700;

  /// Once the queue grows past this length the primary conversion action
  /// leaves the bottom bar and floats in the trailing strip instead, so the
  /// list keeps the full height. Empty/short queues keep the familiar bottom
  /// bar.
  static const int kFloatingActionQueueThreshold = 4;

  /// True when the primary conversion action leaves the bottom bar: either the
  /// queue grew long enough, or the layout has no bottom bar at all (wide
  /// windows). Without this the action would only live in the app bar.
  bool get _floatPrimaryAction =>
      !_compactLayout ||
      (_hasVerticalBar && _queue.length >= kFloatingActionQueueThreshold);

  bool get _compactLayout => MediaQuery.sizeOf(context).width < 600;

  /// iPhone Duo reserves a side safe-area strip for the system's vertical bar;
  /// when the native side reports a bar, the tool bar moves into that strip.
  /// The reported edge says the device has one; the inset says where it is
  /// now, since rotating the unfolded display can move the strip to the left.
  bool get _hasVerticalBar {
    if (PlatformLayoutTraits.verticalBarEdge == 'unspecified') return false;
    final padding = MediaQuery.paddingOf(context);
    return padding.left >= 40 || padding.right >= 40;
  }

  bool get _verticalBarOnLeft {
    final padding = MediaQuery.paddingOf(context);
    return padding.left > padding.right;
  }

  /// Bottom inset for the floating overlays. With the bottom bar in place the
  /// body already ends above the home indicator; without it the body runs to
  /// the screen edge.
  double _overlayBottomInset(bool compact) => compact && !_floatPrimaryAction
      ? 0
      : MediaQuery.paddingOf(context).bottom;

  /// Horizontal content insets: the content stays out of side strips, while
  /// the vertical bar draws inside its own strip.
  double get _leftContentInset => MediaQuery.paddingOf(context).left;
  double get _rightContentInset => MediaQuery.paddingOf(context).right;

  AppBar _buildAppBar(ThemeData theme, bool compact) {
    // Devices with a side-mounted status strip (iPhone Duo) get a dedicated
    // tool palette, so the app bar keeps only the title.
    if (_showSidePalette || _hasVerticalBar) {
      return AppBar(
        centerTitle: false,
        titleSpacing: compact ? 16 : null,
        title: compact ? const Text('XDRemux') : Text('XDRemux$_versionSuffix'),
        backgroundColor: theme.colorScheme.surfaceContainerHighest,
        surfaceTintColor: Colors.transparent,
      );
    }
    final actions = <Widget>[
      if (TransferBindings.available)
        IconButton(
          key: const ValueKey('open-local-transfer'),
          icon: const Icon(Icons.wifi_tethering),
          tooltip: t('局域网互传', 'Local transfer'),
          onPressed: _openTransfer,
        ),
      if (!compact)
        IconButton(
          icon: const Icon(Icons.add_photo_alternate),
          tooltip: t('添加 HEIC', 'Add HEIC'),
          onPressed: _canEditQueue ? _addFiles : null,
        ),
      if (!compact && _canStart)
        Padding(
          padding: const EdgeInsets.only(right: 4),
          child: FilledButton.icon(
            icon: const Icon(Icons.play_arrow),
            label: Text(t('开始转换', 'Start conversion')),
            onPressed: _startConversion,
          ),
        ),
      if (!compact)
        IconButton(
          icon: const Icon(Icons.stop),
          tooltip: t('取消', 'Cancel'),
          onPressed: _isProcessing ? _cancelConversion : null,
        ),
      // Desktop: one-tap output-folder access without digging the menu.
      // iOS 上 open_filex 只能预览单个文件而非打开目录，改为设置页入口
      // （shareddocuments:// 跳转 Files）。
      if (!Platform.isAndroid && !Platform.isIOS)
        IconButton(
          icon: const Icon(Icons.folder_open),
          tooltip: t('打开输出目录', 'Open output directory'),
          onPressed: !_isProcessing && _queue.any((item) => item.isSuccessful)
              ? _revealOutputs
              : null,
        ),
      IconButton(
        icon: const Icon(Icons.tune),
        tooltip: t('设置', 'Settings'),
        onPressed: () => _openSettings(context),
      ),
      if (Platform.isMacOS ||
          Platform.isIOS ||
          Platform.isWindows ||
          Platform.isAndroid ||
          PlatformX.isOhos)
        IconButton(
          icon: const Icon(Icons.auto_awesome_motion_outlined),
          tooltip: t('一帧影像，动用两台手机', 'One photo, two phones'),
          onPressed: _openAppleOppoWorkflow,
        ),
      // 整理页依赖目录递归扫描 + 任意位置复制，Android scoped storage 和
      // iOS/OHOS 沙盒下都不可用。
      if (!Platform.isAndroid && !Platform.isIOS && !PlatformX.isOhos)
        IconButton(
          icon: const Icon(Icons.folder_copy_outlined),
          tooltip: t('按拍摄模式整理', 'Organize by capture mode'),
          onPressed: _openOrganizePage,
        ),
      _buildQueueOverflowMenu(),
      // Keep the actions out of a side-mounted status/camera strip while
      // letting the app bar surface stay edge-to-edge.
      SizedBox(width: 4 + MediaQuery.paddingOf(context).right),
    ];

    return AppBar(
      titleSpacing: compact ? 16 : null,
      title: compact ? const Text('XDRemux') : Text('XDRemux$_versionSuffix'),
      backgroundColor: theme.colorScheme.surfaceContainerHighest,
      surfaceTintColor: Colors.transparent,
      actions: actions,
    );
  }

  Widget _buildQueueOverflowMenu() {
    return PopupMenuButton<_QueueMenuAction>(
      tooltip: t('更多操作', 'More actions'),
      icon: const Icon(Icons.more_vert),
      onSelected: (action) {
        switch (action) {
          case _QueueMenuAction.retryFailed:
            _retryFailed();
          case _QueueMenuAction.reconvertAll:
            _reconvertAll();
          case _QueueMenuAction.clearCompleted:
            _clearCompleted();
          case _QueueMenuAction.saveAllToGallery:
            _saveAllToGallery();
          case _QueueMenuAction.minimizeToTray:
            TrayService.hideWindow();
          case _QueueMenuAction.clearQueue:
            _clearQueue();
        }
      },
      itemBuilder: (context) => [
        PopupMenuItem(
          value: _QueueMenuAction.retryFailed,
          enabled: _canEditQueue && _failedCount > 0,
          child: ListTile(
            leading: const Icon(Icons.refresh),
            title: Text(t('重试失败项', 'Retry failed')),
            contentPadding: EdgeInsets.zero,
          ),
        ),
        PopupMenuItem(
          value: _QueueMenuAction.reconvertAll,
          enabled: _canEditQueue && (_convertedCount + _skippedCount) > 0,
          child: ListTile(
            leading: const Icon(Icons.replay),
            title: Text(t('全部重新转换', 'Re-convert all')),
            contentPadding: EdgeInsets.zero,
          ),
        ),
        PopupMenuItem(
          value: _QueueMenuAction.clearCompleted,
          enabled: _canEditQueue && (_convertedCount + _skippedCount) > 0,
          child: ListTile(
            leading: Icon(Icons.checklist),
            title: Text(t('清除已完成', 'Clear completed')),
            contentPadding: EdgeInsets.zero,
          ),
        ),
        if (Platform.isAndroid || Platform.isIOS)
          PopupMenuItem(
            value: _QueueMenuAction.saveAllToGallery,
            enabled: _canEditQueue && _convertedCount > 0,
            child: ListTile(
              leading: Icon(Icons.photo_library),
              title: Text(t('全部保存到相册', 'Save all to gallery')),
              contentPadding: EdgeInsets.zero,
            ),
          ),
        if (Platform.isWindows)
          PopupMenuItem(
            value: _QueueMenuAction.minimizeToTray,
            child: ListTile(
              leading: Icon(Icons.minimize),
              title: Text(t('最小化到托盘', 'Minimize to tray')),
              contentPadding: EdgeInsets.zero,
            ),
          ),
        const PopupMenuDivider(),
        PopupMenuItem(
          value: _QueueMenuAction.clearQueue,
          enabled: _canEditQueue && _queue.isNotEmpty,
          child: ListTile(
            leading: Icon(Icons.delete_outline),
            title: Text(t('清空队列', 'Clear queue')),
            contentPadding: EdgeInsets.zero,
          ),
        ),
      ],
    );
  }

  /// Vertical tool palette shown on devices whose safe area is on a side edge
  /// (iPhone Duo's 84pt status/camera strip). It replaces the app-bar actions
  /// and the bottom bar's add button, reclaiming vertical space on a short
  /// screen while keeping every control inside the usable area.
  Widget _buildSideToolPalette(ThemeData theme) {
    return Container(
      width: 56,
      decoration: BoxDecoration(
        color: theme.colorScheme.surface,
        border: Border(left: BorderSide(color: theme.dividerColor)),
      ),
      child: SingleChildScrollView(
        child: Column(
          children: [
            const SizedBox(height: 6),
            IconButton(
              icon: const Icon(Icons.add_photo_alternate_outlined),
              tooltip: t('添加文件', 'Add files'),
              onPressed: _canEditQueue ? _addFiles : null,
            ),
            if (!_isProcessing && _convertedCount > 0)
              IconButton(
                icon: const Icon(Icons.photo_library_outlined),
                tooltip: t('全部保存到相册', 'Save all to gallery'),
                onPressed: _saveAllToGallery,
              ),
            if (Platform.isMacOS ||
                Platform.isIOS ||
                Platform.isWindows ||
                Platform.isAndroid ||
                PlatformX.isOhos)
              IconButton(
                icon: const Icon(Icons.auto_awesome_motion_outlined),
                tooltip: t('一帧影像，动用两台手机', 'One photo, two phones'),
                onPressed: _openAppleOppoWorkflow,
              ),
            IconButton(
              icon: const Icon(Icons.tune),
              tooltip: t('设置', 'Settings'),
              onPressed: () => _openSettings(context),
            ),
            _buildQueueOverflowMenu(),
            const SizedBox(height: 6),
          ],
        ),
      ),
    );
  }

  /// Floating capsule with the secondary actions, drawn inside the
  /// system-reserved vertical-bar strip (iPhone Duo). It is a bottom-anchored
  /// overlay so the content keeps its full height, the strip keeps the page
  /// background, and the actions stay clear of the status items at the top
  /// and within thumb reach; only the capsule itself is opaque.
  Widget _buildTrailingBar(ThemeData theme) {
    const capsuleWidth = 68.0;
    Widget item(
      IconData icon,
      String label,
      String english,
      VoidCallback? onPressed, {
      bool primary = false,
    }) {
      final tooltip = t(label, english);
      return SizedBox(
        width: capsuleWidth,
        height: 46,
        child: primary
            ? IconButton.filledTonal(
                icon: Icon(icon),
                tooltip: tooltip,
                onPressed: onPressed,
              )
            : IconButton(
                icon: Icon(icon),
                tooltip: tooltip,
                onPressed: onPressed,
              ),
      );
    }

    final capsule = Material(
      color: theme.colorScheme.surfaceContainerHighest,
      elevation: 3,
      borderRadius: BorderRadius.circular(capsuleWidth / 2),
      clipBehavior: Clip.antiAlias,
      child: SizedBox(
        width: capsuleWidth,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const SizedBox(height: 4),
            if (_floatPrimaryAction)
              item(
                Icons.add_photo_alternate_outlined,
                '添加文件',
                'Add files',
                _canEditQueue ? _addFiles : null,
              ),
            if (!_isProcessing && _convertedCount > 0)
              item(
                Icons.photo_library_outlined,
                '全部保存到相册',
                'Save all to gallery',
                _saveAllToGallery,
              ),
            if (Platform.isMacOS ||
                Platform.isIOS ||
                Platform.isWindows ||
                Platform.isAndroid ||
                PlatformX.isOhos)
              item(
                Icons.auto_awesome_motion_outlined,
                '一帧影像，动用两台手机',
                'One photo, two phones',
                _openAppleOppoWorkflow,
              ),
            item(Icons.tune, '设置', 'Settings', () => _openSettings(context)),
            SizedBox(
              width: capsuleWidth,
              height: 46,
              child: _buildQueueOverflowMenu(),
            ),
            const SizedBox(height: 4),
          ],
        ),
      ),
    );

    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        capsule,
        const SizedBox(height: 12),
        if (_floatPrimaryAction)
          _buildPrimaryFab(theme)
        else
          // Otherwise the intake action stands alone as a FAB.
          SizedBox(
            width: 56,
            height: 56,
            child: _floatingAction(
              theme,
              heroTag: 'duo-add-files',
              tooltip: t('添加文件', 'Add files'),
              onPressed: _canEditQueue ? _addFiles : null,
              child: const Icon(Icons.add_photo_alternate_outlined),
            ),
          ),
      ],
    );
  }

  Widget _buildPrimaryFab(ThemeData theme) {
    final label = _isProcessing
        ? t('取消转换', 'Cancel conversion')
        : t('开始转换', 'Start conversion');
    final icon = _isProcessing ? Icons.stop_rounded : Icons.play_arrow_rounded;
    final action = _isProcessing
        ? _cancelConversion
        : (_canStart ? _startConversion : null);
    return SizedBox(
      width: 64,
      height: 64,
      child: Tooltip(
        message: label,
        child: _floatingAction(
          theme,
          heroTag: 'duo-primary-action',
          onPressed: action,
          child: Icon(icon, size: 30),
        ),
      ),
    );
  }

  /// FloatingActionButton has no disabled styling of its own: with a null
  /// `onPressed` it still paints the primary colour and reads as tappable
  /// (e.g. "Start conversion" over an empty queue). Use the Material disabled
  /// colours instead.
  Widget _floatingAction(
    ThemeData theme, {
    required Object heroTag,
    required VoidCallback? onPressed,
    required Widget child,
    String? tooltip,
  }) {
    final scheme = theme.colorScheme;
    final enabled = onPressed != null;
    return FloatingActionButton(
      heroTag: heroTag,
      tooltip: tooltip,
      onPressed: onPressed,
      backgroundColor: enabled
          ? scheme.primary
          : scheme.onSurface.withAlpha(31),
      foregroundColor: enabled
          ? scheme.onPrimary
          : scheme.onSurface.withAlpha(97),
      elevation: enabled ? 6 : 0,
      shape: const CircleBorder(),
      child: child,
    );
  }

  Widget _buildMobileActionBar(ThemeData theme) {
    final primaryLabel = _isProcessing
        ? t('取消转换', 'Cancel conversion')
        : t('开始转换', 'Start conversion');
    final primaryIcon = _isProcessing
        ? Icons.stop_circle_outlined
        : Icons.play_arrow;
    final primaryAction = _isProcessing
        ? _cancelConversion
        : (_canStart ? _startConversion : null);
    final showSaveAll = !_isProcessing && _convertedCount > 0;

    // 两侧的辅助动作用纯图标按钮，给中间的主按钮留足文字空间，避免换行。
    return DecoratedBox(
      decoration: BoxDecoration(
        color: theme.colorScheme.surface,
        border: Border(top: BorderSide(color: theme.dividerColor)),
      ),
      child: SafeArea(
        top: false,
        // SafeArea.minimum takes max(inset, minimum), not their sum.
        // Keep the button's own spacing inside the system-safe region.
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 10, 16, 12),
          child: Row(
            children: [
              if (!_showSidePalette && !_hasVerticalBar) ...[
                IconButton.filledTonal(
                  icon: const Icon(Icons.add_photo_alternate_outlined),
                  tooltip: t('添加文件', 'Add files'),
                  onPressed: _canEditQueue ? _addFiles : null,
                ),
                const SizedBox(width: 12),
              ],
              Expanded(
                child: FilledButton.icon(
                  icon: Icon(primaryIcon),
                  label: Text(primaryLabel),
                  onPressed: primaryAction,
                ),
              ),
              if (showSaveAll) ...[
                const SizedBox(width: 12),
                IconButton.filledTonal(
                  icon: const Icon(Icons.photo_library_outlined),
                  tooltip: t('全部保存到相册', 'Save all to gallery'),
                  onPressed: _saveAllToGallery,
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  /// Save a PNG screenshot of the app window to the project screenshots dir.
  Future<void> _captureScreenshot() async {
    try {
      final boundary =
          _rootKey.currentContext?.findRenderObject() as RenderRepaintBoundary?;
      if (boundary == null) return;
      final image = await boundary.toImage(pixelRatio: 1.0);
      final byteData = await image.toByteData(format: ui.ImageByteFormat.png);
      if (byteData == null) return;
      final dir = Directory('screenshots');
      if (!dir.existsSync()) dir.createSync();
      final file = File('screenshots/windows_main.png');
      await file.writeAsBytes(byteData.buffer.asUint8List());
      if (mounted) {
        setState(
          () => _currentFileName = t(
            '截图已保存: ${file.path}',
            'Screenshot saved: ${file.path}',
          ),
        );
      }
    } catch (e) {
      if (mounted) {
        setState(
          () => _currentFileName = t('截图失败: $e', 'Screenshot failed: $e'),
        );
      }
    }
  }

  String get _versionSuffix => _version.isNotEmpty ? ' $_version' : '';

  // Keyboard handler for screenshot capture (Ctrl+Shift+S).
  final FocusNode _captureFocusNode = FocusNode();
  void _onKey(KeyEvent event) {
    if (event is KeyDownEvent &&
        HardwareKeyboard.instance.isControlPressed &&
        HardwareKeyboard.instance.isShiftPressed &&
        event.logicalKey == LogicalKeyboardKey.keyS) {
      _captureScreenshot();
    }
  }

  Widget _buildProgressBar(ThemeData theme) {
    final currentItem = _queue
        .where((i) => i.status == QueueItemStatus.running)
        .firstOrNull;
    final narrow = MediaQuery.of(context).size.width < 480;
    final hPad = narrow ? 12.0 : 16.0;
    final vPad = narrow ? 8.0 : 12.0;
    return Container(
      color: theme.colorScheme.surfaceContainerHighest,
      padding: EdgeInsets.fromLTRB(
        hPad + _leftContentInset,
        vPad,
        hPad + _rightContentInset,
        vPad,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // Status row: status text + file count
          Row(
            children: [
              if (currentItem != null)
                Icon(Icons.bolt, size: 14, color: Colors.blue.shade700),
              if (currentItem != null) const SizedBox(width: 4),
              Expanded(
                child: Text(
                  currentItem != null
                      ? '${currentItem.progressLabel} · ${currentItem.fileName}'
                      : _statusText,
                  style: theme.textTheme.bodySmall?.copyWith(
                    fontWeight: FontWeight.w600,
                    color: currentItem != null ? Colors.blue.shade700 : null,
                  ),
                  overflow: TextOverflow.ellipsis,
                  maxLines: 1,
                ),
              ),
              Text(
                '$_visibleProcessedCount/$_visibleTotalFiles',
                style: theme.textTheme.bodySmall?.copyWith(
                  fontFamily: 'monospace',
                ),
              ),
            ],
          ),
          const SizedBox(height: 4),
          // Progress bar + stat chips
          Row(
            children: [
              Expanded(
                child: LinearProgressIndicator(
                  value: _progressFraction,
                  minHeight: 6,
                  borderRadius: BorderRadius.circular(3),
                ),
              ),
              const SizedBox(width: 8),
              _buildStatChip('✓', _convertedCount, Colors.green),
              if (_skippedCount > 0) ...[
                const SizedBox(width: 4),
                _buildStatChip('⏭', _skippedCount, Colors.grey),
              ],
              if (_failedCount > 0) ...[
                const SizedBox(width: 4),
                _buildStatChip('✗', _failedCount, Colors.red),
              ],
            ],
          ),
          // Extra info row (desktop only)
          if (!narrow) ...[
            const SizedBox(height: 6),
            Row(
              children: [
                const Icon(Icons.memory, size: 14),
                const SizedBox(width: 4),
                Text(
                  t(
                    '并发 ${_currentConcurrency > 0 ? _currentConcurrency : _config.maxConcurrentJobs}',
                    'Concurrency ${_currentConcurrency > 0 ? _currentConcurrency : _config.maxConcurrentJobs}',
                  ),
                  style: theme.textTheme.labelSmall,
                ),
                const SizedBox(width: 16),
                const Icon(Icons.schedule, size: 14),
                const SizedBox(width: 4),
                Text(
                  t('待处理 $_pendingCount', 'Pending $_pendingCount'),
                  style: theme.textTheme.labelSmall,
                ),
                const SizedBox(width: 16),
                if (_currentFileName.isNotEmpty) ...[
                  Flexible(
                    child: Text(
                      _currentFileName,
                      style: theme.textTheme.labelSmall,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ],
              ],
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildStatChip(String label, int count, Color color) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        color: color.withAlpha(30),
        borderRadius: BorderRadius.circular(10),
      ),
      child: Text(
        '$label $count',
        style: TextStyle(
          fontSize: 11,
          color: color,
          fontWeight: FontWeight.w600,
        ),
      ),
    );
  }

  Widget _buildEmptyState(ThemeData theme) {
    final isAndroid = Platform.isAndroid;
    final compact = MediaQuery.sizeOf(context).width < 600;
    return Center(
      child: SingleChildScrollView(
        padding: EdgeInsets.all(compact ? 20 : 32),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 520),
          child: Card(
            color: theme.colorScheme.surface,
            child: Padding(
              padding: EdgeInsets.all(compact ? 24 : 40),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Container(
                    width: compact ? 72 : 88,
                    height: compact ? 72 : 88,
                    decoration: BoxDecoration(
                      color: theme.colorScheme.primaryContainer,
                      borderRadius: BorderRadius.circular(24),
                    ),
                    child: Icon(
                      Icons.auto_awesome,
                      size: compact ? 36 : 44,
                      color: theme.colorScheme.onPrimaryContainer,
                    ),
                  ),
                  SizedBox(height: compact ? 20 : 24),
                  Text(
                    t(
                      '让 ProXDR HEIC 更容易分享',
                      'Make ProXDR HEIC easier to share',
                    ),
                    style: theme.textTheme.titleLarge?.copyWith(
                      fontWeight: FontWeight.w700,
                    ),
                    textAlign: TextAlign.center,
                  ),
                  const SizedBox(height: 10),
                  Text(
                    isAndroid
                        ? t(
                            '选择 OPPO / OnePlus / realme 的 HEIC，转换为通用 HDR 格式。',
                            'Choose OPPO / OnePlus / realme HEICs to convert to a universal HDR format.',
                          )
                        : t(
                            '拖拽 HEIC 到窗口，或选择文件后转换为通用 HDR 格式。',
                            'Drop HEICs into the window, or pick files to convert to a universal HDR format.',
                          ),
                    style: theme.textTheme.bodyMedium?.copyWith(
                      color: theme.colorScheme.onSurfaceVariant,
                      height: 1.45,
                    ),
                    textAlign: TextAlign.center,
                  ),
                  const SizedBox(height: 20),
                  if (Platform.isIOS || PlatformX.isOhos)
                    Row(
                      children: [
                        Expanded(
                          child: FilledButton.icon(
                            icon: const Icon(Icons.photo_library_outlined),
                            label: Text(t('从相册选择', 'Choose from Photos')),
                            onPressed: _addFromPhotos,
                          ),
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: OutlinedButton.icon(
                            icon: const Icon(Icons.folder_open_outlined),
                            label: Text(t('从文件选择', 'Choose from files')),
                            onPressed: _addFilesFromFiles,
                          ),
                        ),
                      ],
                    )
                  else
                    FilledButton.icon(
                      icon: const Icon(Icons.add_photo_alternate_outlined),
                      label: Text(t('添加文件', 'Add files')),
                      onPressed: _addFiles,
                    ),
                  const SizedBox(height: 16),
                  Wrap(
                    alignment: WrapAlignment.center,
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      _FeatureChip(
                        icon: Icons.shield_outlined,
                        label: t('本地处理', 'On-device'),
                      ),
                      _FeatureChip(
                        icon: Icons.hdr_on_outlined,
                        label: t('保留 HDR', 'Preserve HDR'),
                      ),
                      _FeatureChip(
                        icon: Icons.batch_prediction_outlined,
                        label: t('支持批量', 'Batch support'),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildQueueSummary(ThemeData theme) {
    final blocking = _preflightIssues.where((issue) => issue.isBlocking).length;
    final warnings = _preflightIssues.length - blocking;
    final done =
        _visibleProcessedCount == _visibleTotalFiles && _visibleTotalFiles > 0;
    final summary = done
        ? (_failedCount > 0
              ? t('已完成：失败 $_failedCount 项', 'Done: $_failedCount failed')
              : t('已完成，可导出结果', 'Done, ready to export'))
        : blocking > 0
        ? t('需要修复 $blocking 项问题', 'Fix $blocking blocking issues')
        : warnings > 0
        ? t('$warnings 项警告待确认', '$warnings warnings to confirm')
        : t('可以开始转换', 'Ready to convert');
    final color = done && _failedCount == 0
        ? Colors.green.shade700
        : blocking > 0
        ? theme.colorScheme.error
        : warnings > 0
        ? theme.colorScheme.tertiary
        : theme.colorScheme.onSurfaceVariant;

    return Card(
      margin: EdgeInsets.fromLTRB(
        12 + _leftContentInset,
        12,
        12 + _rightContentInset,
        0,
      ),
      color: theme.colorScheme.surface,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
        child: Row(
          children: [
            Icon(
              done && _failedCount > 0
                  ? Icons.error_outline
                  : blocking > 0
                  ? Icons.error_outline
                  : warnings > 0
                  ? Icons.warning_amber_outlined
                  : Icons.check_circle_outline,
              size: 20,
              color: color,
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                t(
                  '${_queue.length} 个文件 · 输出：${_config.outputMode.appTitle} · $summary',
                  '${_queue.length} files · Output: ${_config.outputMode.appTitle} · $summary',
                ),
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.bodySmall?.copyWith(color: color),
              ),
            ),
            if (!_isProcessing && blocking > 0)
              TextButton(
                onPressed: () => unawaited(_confirmRound()),
                child: Text(t('检查', 'Check')),
              ),
            if (!_isProcessing && done && _totalFiles > 0)
              TextButton.icon(
                icon: const Icon(Icons.replay, size: 16),
                label: Text(t('重新转换全部', 'Re-convert all')),
                onPressed: _reconvertAll,
              ),
          ],
        ),
      ),
    );
  }

  static const _queueRowGap = 10.0;

  int? _cardIndex(Key key, {int headerCount = 0}) {
    if (key is! ValueKey<String>) return null;
    final index = _queue.indexWhere((item) => item.id == key.value);
    return index < 0 ? null : index + headerCount;
  }

  Widget _queueCard(
    QueueItem item,
    int index, {
    required bool narrow,
    required WidgetBuilder builder,
  }) {
    final updates = _cardUpdates.putIfAbsent(item.id, () => ValueNotifier(0));
    return QueueCardMotion(
      key: ValueKey(item.id),
      index: index,
      entering: _enteringCards.contains(item.id),
      shift: _cardShifts[item.id] ?? Offset.zero,
      focusNode: _photoCardFocusNode(item.id),
      onActivate: () => _handleItemTap(item),
      narrow: narrow,
      child: KeyedSubtree(
        key: photoDetailsCardKey(item.id),
        child: ListenableBuilder(
          listenable: updates,
          builder: (context, _) => builder(context),
        ),
      ),
    );
  }

  Widget _buildQueueView(ThemeData theme, bool compact) {
    // Offscreen items first built by a later scroll must not replay the intake.
    if (_enteringCards.isNotEmpty || _cardShifts.isNotEmpty) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _enteringCards.clear();
        _cardShifts.clear();
      });
    }
    // The grid and list have different row heights. Keep each offset only
    // for the current queue when a resize switches between them.
    return PageStorage(
      bucket: _queueScroll,
      child: compact ? _buildMobileQueue(theme) : _buildPhotoGrid(theme),
    );
  }

  Widget _buildMobileQueue(ThemeData theme) {
    return ListView.separated(
      key: const PageStorageKey('photo-queue-list'),
      padding: const EdgeInsets.fromLTRB(12, 14, 12, 16),
      itemCount: _queue.length + 1,
      findItemIndexCallback: (key) => _cardIndex(key, headerCount: 1),
      separatorBuilder: (_, _) => const SizedBox(height: _queueRowGap),
      itemBuilder: (context, index) {
        if (index == 0) {
          return Padding(
            padding: const EdgeInsets.fromLTRB(4, 0, 4, 2),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    t('待转换队列', 'Conversion queue'),
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.titleMedium?.copyWith(
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                Flexible(
                  child: Text(
                    t('${_queue.length} 个文件', '${_queue.length} files'),
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    textAlign: TextAlign.end,
                    style: theme.textTheme.labelLarge?.copyWith(
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                  ),
                ),
              ],
            ),
          );
        }

        final itemIndex = index - 1;
        final item = _queue[itemIndex];
        return _queueCard(
          item,
          itemIndex,
          narrow: true,
          builder: (context) => MobileQueueCard(
            cardKey: _photoCardKey(item.id),
            imageKey: _photoCardImageKey(item.id),
            outputTarget: _config.outputTarget,
            item: item,
            plan: photoExecutionPlanForItem(item.id),
            isSelected: item.id == _selectedItemId,
            onTap: () => _handleItemTap(item),
            onDetails: PlatformX.isMobile
                ? null
                : () => _showPhotoDetails(item),
            onOutputActions: canUseOutputResult(item)
                ? () => unawaited(_showOutputActions(item))
                : null,
            onSendOriginal: TransferBindings.available
                ? () => unawaited(sendOriginalForItem(item))
                : null,
            onRetry: () => unawaited(
              item.isSuccessful || item.redoPending
                  ? reconvertQueueItem(item.id)
                  : convertQueueItem(item.id),
            ),
            onRemove: () => _removeItemById(item.id),
            onMotionModeChanged: (mode) {
              if (mode != null) setMotionPhotoModeForItem(item.id, mode);
            },
            onAppleLiveModeChanged: (mode) {
              if (mode != null) setAppleLivePhotoModeForItem(item.id, mode);
            },
          ),
        );
      },
    );
  }

  Widget _buildPhotoGrid(ThemeData theme) {
    if (_queue.isEmpty) {
      return Center(
        child: Text(
          t('选择队列项目查看详情', 'Select a queue item to see details'),
          style: theme.textTheme.bodyMedium?.copyWith(
            color: theme.colorScheme.onSurfaceVariant,
          ),
        ),
      );
    }

    return LayoutBuilder(
      builder: (context, constraints) {
        final crossAxisCount = constraints.maxWidth >= 1500
            ? 5
            : constraints.maxWidth >= 1120
            ? 4
            : constraints.maxWidth >= 800
            ? 3
            : 2;
        return GridView.builder(
          key: const PageStorageKey('photo-queue-grid'),
          padding: const EdgeInsets.all(16),
          gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
            crossAxisCount: crossAxisCount,
            crossAxisSpacing: 16,
            mainAxisSpacing: 16,
            childAspectRatio: 0.9,
          ),
          itemCount: _queue.length,
          findChildIndexCallback: _cardIndex,
          itemBuilder: (context, index) {
            final item = _queue[index];
            return _queueCard(
              item,
              index,
              narrow: false,
              builder: (context) => _PhotoCard(
                cardKey: _photoCardKey(item.id),
                imageKey: _photoCardImageKey(item.id),
                outputTarget: _config.outputTarget,
                item: item,
                plan: photoExecutionPlanForItem(item.id),
                isSelected: item.id == _selectedItemId,
                onTap: () => _handleItemTap(item),
                onRevealInput: () => _revealInExplorer(item.inputPath),
                onRevealOutput: () {
                  if (Platform.isAndroid ||
                      Platform.isIOS ||
                      Platform.isMacOS ||
                      PlatformX.isOhos) {
                    _showOutputActions(item);
                  } else {
                    _revealInExplorer(resultOutputPathFor(item));
                  }
                },
                onSendOriginal: TransferBindings.available
                    ? () => unawaited(sendOriginalForItem(item))
                    : null,
                onRetry: () => unawaited(
                  item.isSuccessful || item.redoPending
                      ? reconvertQueueItem(item.id)
                      : convertQueueItem(item.id),
                ),
                onRemove: () => _removeItemById(item.id),
                onMotionModeChanged: (mode) {
                  if (mode != null) setMotionPhotoModeForItem(item.id, mode);
                },
                onAppleLiveModeChanged: (mode) {
                  if (mode != null) setAppleLivePhotoModeForItem(item.id, mode);
                },
                onDetails: () => _showPhotoDetails(item),
              ),
            );
          },
        );
      },
    );
  }

  void _showPhotoDetails(QueueItem item) {
    if (_photoDetailsOpen) return;
    if (_queueItemById(item.id) == null) return;
    _photoDetailsOpen = true;
    _photoDetailsReturnFocusId = item.id;
    final generation = ++_photoDetailsGeneration;
    final origin = capturePhotoDetailsOrigin(
      overlayContext: context,
      cardKey: _photoCardKey(item.id),
      imageKey: _photoCardImageKey(item.id),
      inputPath: item.inputPath,
      outputPath: item.outputPath,
      cardShowsConverted: item.status == QueueItemStatus.converted,
    );
    final narrow = MediaQuery.sizeOf(context).width < 640;
    final reduceMotion = reduceQueueMotion(context);
    _photoPlanRefreshInProgress = _activeRound?.contains(item.id) != true;
    _photoDetailsFlight.begin(
      item.id,
      origin,
      sourceCardKey: _photoCardKey(item.id),
      sourceImageKey: _photoCardImageKey(item.id),
      inputPath: item.inputPath,
      outputPath: item.outputPath,
      cardShowsConverted: item.status == QueueItemStatus.converted,
      hideEndpoints: !reduceMotion,
    );
    final route = PhotoDetailsRoute(
      flight: _photoDetailsFlight,
      narrow: narrow,
      reduceMotion: reduceMotion,
      pageBuilder: (ctx) => PhotoDetailsSession(
        itemId: item.id,
        host: this,
        flight: _photoDetailsFlight,
      ),
    );
    Navigator.of(context).push(route);
    var refreshStarted = false;
    void startRefresh() {
      if (refreshStarted) return;
      refreshStarted = true;
      unawaited(_refreshPlansAfterDetailsOpen(item.id, generation));
    }

    void refreshWhenSettled(AnimationStatus status) {
      if (status != AnimationStatus.completed) return;
      route.animation?.removeStatusListener(refreshWhenSettled);
      startRefresh();
    }

    route.completed.whenComplete(() {
      if (!mounted) return;
      _photoDetailsOpen = false;
      _photoDetailsFlight.end();
      route.animation?.removeStatusListener(refreshWhenSettled);
      if (generation == _photoDetailsGeneration && !refreshStarted) {
        startRefresh();
      }
      _restorePhotoDetailsFocus();
    });

    if (reduceMotion || route.animation?.status == AnimationStatus.completed) {
      WidgetsBinding.instance.addPostFrameCallback((_) => startRefresh());
    } else {
      route.animation?.addStatusListener(refreshWhenSettled);
    }
  }

  Future<void> _refreshPlansAfterDetailsOpen(
    String itemId,
    int generation,
  ) async {
    if (!mounted || generation != _photoDetailsGeneration) return;
    if (!_photoPlanRefreshInProgress) return;
    try {
      final item = _queueItemById(itemId);
      // The user may have installed a missing model at the same path.
      if (item != null && item.admissionIssue != null) {
        final config = PhotoSettingsResolver.resolveForItem(
          _config,
          item,
        ).effectiveConfig;
        if (config.applePhotographicStyles3 && config.styles3Options.portable) {
          await _assessItemAdmission(item, force: true);
          if (!mounted || generation != _photoDetailsGeneration) return;
        }
      }
      // Pairwise checks against other inputs make a large queue expensive.
      // Avoid worker startup for the small queues used by single-photo edits.
      final PhotoQueuePlanSnapshot snapshot;
      if (_queue.length <= 8) {
        await Future<void>.value();
        if (!mounted || generation != _photoDetailsGeneration) return;
        snapshot = buildPhotoQueuePlanSnapshot(
          _queue,
          _config,
          fallbackDir: _androidOutputDir,
        );
      } else {
        final key = _currentPhotoPlanSnapshotKey();
        snapshot = await _refreshQueueOnBackground(
          _queue,
          _config,
          _androidOutputDir,
        );
        if (!mounted || generation != _photoDetailsGeneration) return;
        // Edits and queue mutations have their own newer plans.
        if (key != _currentPhotoPlanSnapshotKey()) return;
      }
      if (_activeRound?.contains(itemId) == true) return;
      _cachePhotoPlanSnapshot(snapshot);
      _applyPlanSnapshotToQueue(snapshot, notifyChanges: true);
    } finally {
      if (mounted && generation == _photoDetailsGeneration) {
        _photoPlanRefreshInProgress = false;
        _queueRevision.value++;
      }
    }
  }

  void _restorePhotoDetailsFocus() {
    final itemId = _photoDetailsReturnFocusId;
    _photoDetailsReturnFocusId = null;
    if (itemId == null) return;
    final node = _photoCardFocusNodes[itemId];
    if (node != null &&
        node.canRequestFocus &&
        _queueItemById(itemId) != null) {
      node.requestFocus();
      return;
    }
    _captureFocusNode.requestFocus();
  }

  /// Tapping the thumbnail, filename or blank card area always opens the
  /// details surface. Independent output/retry/remove actions stay on their
  /// own controls so each activation is handled exactly once.
  void _handleItemTap(QueueItem item) {
    if (_selectedItemId != item.id) {
      final previous = _selectedItemId;
      _selectedItemId = item.id;
      _cardUpdates[previous]?.value++;
      _cardUpdates[item.id]?.value++;
    }
    _showPhotoDetails(item);
  }

  Widget _buildFooter(ThemeData theme) {
    final narrow = MediaQuery.of(context).size.width < 480;
    return Container(
      decoration: BoxDecoration(
        border: Border(top: BorderSide(color: theme.dividerColor)),
      ),
      padding: EdgeInsets.fromLTRB(
        12 + _leftContentInset,
        6,
        12 + _rightContentInset,
        6,
      ),
      child: Row(
        children: [
          if (_failedCount > 0 && !narrow)
            Expanded(
              child: Text(
                _queue.reversed
                    .where((item) => item.status == QueueItemStatus.failed)
                    .take(3)
                    .map(
                      (item) => '${item.fileName}: ${item.errorMessage ?? '?'}',
                    )
                    .join(' | '),
                style: theme.textTheme.labelSmall?.copyWith(color: Colors.red),
                overflow: TextOverflow.ellipsis,
              ),
            ),
          const Spacer(),
          TextButton.icon(
            icon: const Icon(Icons.refresh, size: 16),
            label: narrow
                ? const SizedBox.shrink()
                : Text(t('重试失败', 'Retry failed')),
            onPressed: _canEditQueue && _failedCount > 0 ? _retryFailed : null,
          ),
          const SizedBox(width: 4),
          TextButton.icon(
            icon: const Icon(Icons.checklist, size: 16),
            label: narrow
                ? const SizedBox.shrink()
                : Text(t('清除已完成', 'Clear completed')),
            onPressed: _canEditQueue && (_convertedCount + _skippedCount) > 0
                ? _clearCompleted
                : null,
          ),
          const SizedBox(width: 4),
          TextButton.icon(
            icon: const Icon(Icons.folder_open, size: 16),
            label: narrow
                ? const SizedBox.shrink()
                : Text(t('打开输出目录', 'Open output directory')),
            onPressed: _queue.any((item) => item.isSuccessful)
                ? _revealOutputs
                : null,
          ),
        ],
      ),
    );
  }

  void _openSettings(BuildContext context) {
    final compact = MediaQuery.sizeOf(context).width < 600;
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      constraints: BoxConstraints(maxWidth: compact ? double.infinity : 720),
      builder: (ctx) => _SettingsSheet(
        config: _config,
        onChanged: () {
          _scheduleConfigSave();
          // Never overwrite outputPath of already-converted items: they keep
          // pointing to the real files on disk until the user re-converts.
          _refreshOutputPaths();
          _syncHuaweiHdrPolicy();
        },
      ),
    );
  }

  void _openAppleOppoWorkflow() {
    Navigator.of(context).push(
      MaterialPageRoute<void>(builder: (_) => const AppleOppoWorkflowPage()),
    );
  }
}

// ============================================================================
// All-files access (Android) — top-level so the settings sheet and picker both
// use the same helpers.
// ============================================================================

/// Whether "all files access" (MANAGE_EXTERNAL_STORAGE) is currently granted.
/// Only checks the status; never prompts.
Future<bool> allFilesAccessGranted() async {
  if (!Platform.isAndroid) return true;
  try {
    final status = await Permission.manageExternalStorage.status;
    return status.isGranted;
  } catch (_) {
    return false;
  }
}

/// Request MANAGE_EXTERNAL_STORAGE ("all files access"). Returns true when
/// granted. On Android 11+ this opens the system Settings page for the app.
Future<bool> ensureAllFilesAccess() async {
  if (!Platform.isAndroid) return true;
  if (await allFilesAccessGranted()) return true;
  try {
    var status = await Permission.manageExternalStorage.request();
    if (status.isGranted) return true;
    if (status.isPermanentlyDenied) {
      // Jump to the "All files access" settings page.
      await openAppSettings();
      status = await Permission.manageExternalStorage.request();
    }
    return status.isGranted;
  } catch (_) {
    return false;
  }
}

// ============================================================================
// Settings Sheet
// ============================================================================

class _SettingsSheet extends StatefulWidget {
  final ConversionConfig config;
  final VoidCallback onChanged;

  const _SettingsSheet({required this.config, required this.onChanged});

  @override
  State<_SettingsSheet> createState() => _SettingsSheetState();
}

class _SettingsSheetState extends State<_SettingsSheet> {
  late ConversionConfig _cfg;
  late final TextEditingController _suffixController;

  /// Hardware-encoding availability probe result (null = not yet known).
  /// Android: MediaCodec. macOS/iOS: the core's VideoToolbox encoder.
  bool? _hwAvailable;

  /// Android's tile path only covers plain HDR output, so there the GPU
  /// switch and the Apple Photos editable features exclude each other.
  /// macOS/iOS encode everything in the core, VideoToolbox included.
  bool get _gpuExcludesAppleEditing => !HardwareEncodeService.usesCoreEncoder;

  String? _writebackDonorPath;
  String? _writebackReturnedPath;
  bool _writebackRunning = false;
  bool _writebackRestoreWatermark = true;

  ({bool canRestore, bool restore, bool passthrough}) get _writebackOptions =>
      AppleOppoWorkflowService.writebackOptions(
        outputMode: _cfg.outputMode,
        restoreWatermark: _writebackRestoreWatermark,
        hasDonor: _writebackDonorPath != null,
        isIOS: false,
      );

  @override
  void initState() {
    super.initState();
    _cfg = widget.config.copy();
    _sanitizeConfigForCapabilities(_cfg);
    _suffixController = TextEditingController(text: _cfg.fileNameSuffix);
    if (Platform.isAndroid || Platform.isMacOS || Platform.isIOS) {
      HardwareEncodeService.isAvailable().then((ok) {
        if (mounted) setState(() => _hwAvailable = ok);
      });
    }
  }

  @override
  void dispose() {
    _suffixController.dispose();
    super.dispose();
  }

  String _t(String chinese, String english) =>
      _cfg.language == AppLanguage.english ? english : chinese;

  String _outputTitle(OutputMode mode) {
    if (_cfg.language == AppLanguage.english) {
      return mode == OutputMode.oppo ? 'OPPO Compatible' : 'Apple Standard';
    }
    return mode.appTitle;
  }

  void _emit() {
    setUiLanguage(_cfg.language);
    widget.config.language = _cfg.language;
    widget.config.family = _cfg.family;
    widget.config.backend = _cfg.backend;
    widget.config.outputMode = _cfg.outputMode;
    widget.config.outputContainer = _cfg.outputContainer;
    widget.config.jpegQuality = _cfg.jpegQuality;
    widget.config.outputDirectory = _cfg.outputDirectory;
    widget.config.oppoCompatibility = _cfg.oppoCompatibility;
    widget.config.oppoCameraTail = _cfg.oppoCameraTail;
    widget.config.applePhotographicStyles = _cfg.applePhotographicStyles;
    widget.config.applePhotographicStyles3 = _cfg.applePhotographicStyles3;
    widget.config.styles3Options = _cfg.styles3Options;
    widget.config.applePortrait = _cfg.applePortrait;
    widget.config.gainMap444 = _cfg.gainMap444;
    widget.config.skipExisting = _cfg.skipExisting;
    widget.config.maxConcurrentJobs = _cfg.maxConcurrentJobs;
    widget.config.fileNameSuffix = _cfg.fileNameSuffix;
    widget.config.categorizeOutputByMode = _cfg.categorizeOutputByMode;
    widget.config.autoSaveToGallery = _cfg.autoSaveToGallery;
    widget.config.hardwareEncode = _cfg.hardwareEncode;
    widget.config.motionPhotoDefaultMode = _cfg.motionPhotoDefaultMode;
    widget.config.appleLivePhotoDefaultPolicy =
        _cfg.appleLivePhotoDefaultPolicy;
    widget.config.livePhotoBundle = _cfg.livePhotoBundle;
    widget.onChanged();
    setState(() {});
  }

  void _updateAppleEditing(bool enabled) {
    if (enabled && _gpuExcludesAppleEditing) _cfg.hardwareEncode = false;
    _emit();
  }

  void _setOutputTarget(OutputTarget target) {
    setState(() {
      switch (target) {
        case OutputTarget.oppoHeic:
          _cfg.outputContainer = OutputContainer.heic;
          _cfg.outputMode = OutputMode.oppo;
          if (_cfg.oppoCompatibility == OppoCompatMode.off) {
            _cfg.oppoCompatibility = OppoCompatMode.on;
          }
          if (_cfg.oppoCameraTail == OppoCameraTailMode.off) {
            _cfg.oppoCameraTail = OppoCameraTailMode.automatic;
          }
        case OutputTarget.appleHeic:
          _cfg.outputContainer = OutputContainer.heic;
          _cfg.outputMode = OutputMode.apple;
          _cfg.oppoCompatibility = OppoCompatMode.off;
          _cfg.oppoCameraTail = OppoCameraTailMode.off;
        case OutputTarget.hdrJpeg:
          _cfg.outputContainer = OutputContainer.jpeg;
          _cfg.oppoCameraTail = OppoCameraTailMode.automatic;
      }
    });
    _emit();
  }

  void _setOutputMode(OutputMode mode) {
    setState(() {
      _cfg.outputMode = mode;
      if (mode == OutputMode.apple) {
        _cfg.oppoCompatibility = OppoCompatMode.off;
        _cfg.oppoCameraTail = OppoCameraTailMode.off;
      } else {
        _cfg.applePhotographicStyles = false;
        _cfg.applePhotographicStyles3 = false;
        _cfg.applePortrait = false;
        if (_cfg.oppoCompatibility == OppoCompatMode.off) {
          _cfg.oppoCompatibility = OppoCompatMode.on;
        }
        if (_cfg.oppoCameraTail == OppoCameraTailMode.off) {
          _cfg.oppoCameraTail = OppoCameraTailMode.automatic;
        }
      }
    });
    _emit();
  }

  Future<void> _chooseDirectory() async {
    final dir = await FilePicker.getDirectoryPath();
    if (dir != null) {
      if (mounted) {
        setState(() => _cfg.outputDirectory = dir);
        _emit();
      }
    }
  }

  Future<void> _pickWritebackPhoto({required bool donor}) async {
    final picked = await FilePicker.pickFiles(
      type: FileType.custom,
      allowedExtensions: const ['heic', 'heif'],
    );
    final path = picked.isEmpty ? null : picked.single.path;
    if (path == null || !mounted) return;
    setState(() {
      if (donor) {
        _writebackDonorPath = path;
      } else {
        _writebackReturnedPath = path;
      }
    });
  }

  String _writebackOutputPath() {
    final returned = File(_writebackReturnedPath!);
    final baseName = returned.uri.pathSegments.last.replaceFirst(
      RegExp(r'\.(heic|heif)$', caseSensitive: false),
      '',
    );
    final directory = _cfg.outputDirectory ?? returned.parent.path;
    final suffix = _cfg.outputMode == OutputMode.oppo ? '_oppo' : '_apple';
    return '$directory${Platform.pathSeparator}$baseName$suffix.heic';
  }

  Future<void> _runReturnedPhotoWriteback() async {
    final returned = _writebackReturnedPath;
    if (returned == null ||
        (_cfg.outputMode == OutputMode.oppo && _writebackDonorPath == null) ||
        _writebackRunning) {
      return;
    }
    setState(() => _writebackRunning = true);
    final output = _writebackOutputPath();
    HardwareEncodeService.selectCoreEncoder(hardware: _cfg.hardwareEncode);
    try {
      final result = await XdRemuxService.writebackReturnedPhoto(
        originalPath: _writebackDonorPath,
        returnedPath: returned,
        outputPath: output,
        outputMode: _cfg.outputMode,
        restoreWatermark: _writebackOptions.restore,
      );
      if (!mounted) return;
      final success = result['success'] == true;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            success
                ? t(
                    '${_cfg.outputMode.appTitle} 输出已生成：${File(output).uri.pathSegments.last}',
                    '${_cfg.outputMode.appTitle} output generated: ${File(output).uri.pathSegments.last}',
                  )
                : (result['errorMessage']?.toString() ??
                      t(
                        '回传照片输出验证失败',
                        'Returned-photo output verification failed',
                      )),
          ),
        ),
      );
    } catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            t('回传照片回写失败：$error', 'Returned-photo writeback failed: $error'),
          ),
        ),
      );
    } finally {
      if (mounted) setState(() => _writebackRunning = false);
    }
  }

  /// Render the MediaCodec probe result returned by the Kotlin side.
  void _showProbeResultDialog(Map<Object?, Object?>? raw) {
    final result = raw?.map((k, v) => MapEntry(k.toString(), v));
    final encoders = result?['encoders'] as List<dynamic>? ?? [];
    final colorFormats = result?['colorFormats'] as List<dynamic>? ?? [];
    final config420 = result?['config420Flexible'];
    final config444 = result?['config444Flexible'];

    String colorNames(int fmt) => switch (fmt) {
      0x13 => 'YUV420 semi-planar (0x13)',
      0x7F420888 => 'YUV420 flexible (0x7F420888)',
      0x7F420789 => 'YUV420 tiled (0x7F420789)',
      0x7F420444 => 'YUV444 flexible (0x7F420444)',
      _ => '0x${fmt.toRadixString(16)}',
    };

    final content = StringBuffer()
      ..writeln(
        t(
          '设备：${result?['manufacturer']} ${result?['model']}',
          'Device: ${result?['manufacturer']} ${result?['model']}',
        ),
      )
      ..writeln(
        t('系统：SDK ${result?['sdkInt']}', 'System: SDK ${result?['sdkInt']}'),
      )
      ..writeln(t('芯片：${result?['chipset']}', 'Chipset: ${result?['chipset']}'))
      ..writeln('')
      ..writeln(t('HEVC 编码器：', 'HEVC encoders:'))
      ..writeln(
        encoders.isEmpty
            ? t('  (无)', '  (none)')
            : encoders.map((e) => '  $e').join('\n'),
      )
      ..writeln('')
      ..writeln(t('支持颜色格式：', 'Supported color formats:'))
      ..writeln(
        colorFormats.isEmpty
            ? t('  (无)', '  (none)')
            : colorFormats.map((f) => '  ${colorNames(f as int)}').join('\n'),
      )
      ..writeln('')
      ..writeln(
        t('4:2:0 flexible 配置：$config420', '4:2:0 flexible config: $config420'),
      )
      ..writeln(
        t('4:4:4 flexible 配置：$config444', '4:4:4 flexible config: $config444'),
      );

    showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(t('硬件编码检测结果', 'Hardware encoder detection result')),
        content: SingleChildScrollView(
          child: SelectableText(content.toString()),
        ),
        actions: [
          TextButton(
            onPressed: () {
              Clipboard.setData(ClipboardData(text: content.toString()));
              Navigator.pop(ctx);
              ScaffoldMessenger.of(context).showSnackBar(
                SnackBar(content: Text(t('已复制到剪贴板', 'Copied to clipboard'))),
              );
            },
            child: Text(t('复制', 'Copy')),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: Text(t('知道了', 'Got it')),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final appleEditing = _cfg.outputTarget == OutputTarget.appleHeic;

    final compact = MediaQuery.sizeOf(context).width < 600;

    return SizedBox(
      height: compact ? MediaQuery.sizeOf(context).height * 0.9 : null,
      child: Padding(
        padding: EdgeInsets.fromLTRB(
          compact ? 20 : 28,
          compact ? 10 : 28,
          compact ? 20 : 28,
          compact ? 16 : 28,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (compact)
              Center(
                child: Container(
                  width: 36,
                  height: 4,
                  margin: const EdgeInsets.only(bottom: 6),
                  decoration: BoxDecoration(
                    color: theme.colorScheme.onSurfaceVariant.withAlpha(90),
                    borderRadius: BorderRadius.circular(99),
                  ),
                ),
              ),
            Row(
              children: [
                Text(
                  _t('默认转换设置', 'Default conversion settings'),
                  style: theme.textTheme.titleLarge,
                ),
                const Spacer(),
                IconButton(
                  icon: const Icon(Icons.close),
                  onPressed: () => Navigator.pop(context),
                ),
              ],
            ),
            const SizedBox(height: 16),
            Flexible(
              child: SingleChildScrollView(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      _t('常用设置', 'General'),
                      style: theme.textTheme.titleMedium?.copyWith(
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    const SizedBox(height: 8),
                    DropdownButtonFormField<AppLanguage>(
                      initialValue: _cfg.language,
                      decoration: InputDecoration(
                        labelText: _t('界面语言', 'Language'),
                        border: const OutlineInputBorder(),
                      ),
                      items: AppLanguage.values
                          .map(
                            (language) => DropdownMenuItem(
                              value: language,
                              child: Text(language.appTitle),
                            ),
                          )
                          .toList(),
                      onChanged: (language) {
                        if (language == null) return;
                        setState(() => _cfg.language = language);
                        _emit();
                      },
                    ),
                    const SizedBox(height: 12),
                    Text(
                      _t(
                        '未单独设置的选项跟随默认值。',
                        'Options without per-photo settings follow these defaults.',
                      ),
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                    ),
                    const SizedBox(height: 8),
                    PhotoConversionOptionsEditor(
                      outputTarget: _cfg.outputTarget,
                      jpegQuality: _cfg.jpegQuality,
                      applePhotographicStyles: _cfg.applePhotographicStyles,
                      applePhotographicStyles3: _cfg.applePhotographicStyles3,
                      styles3Options: _cfg.styles3Options,
                      onStyles3OptionsChanged: (value) {
                        setState(() => _cfg.styles3Options = value);
                        _emit();
                      },
                      applePortrait: _cfg.applePortrait,
                      gainMap444: _cfg.gainMap444,
                      showQuality:
                          _cfg.outputContainer == OutputContainer.jpeg ||
                          _cfg.effectiveAppleLivePhotoMode ==
                              AppleLivePhotoMode.googleJpeg,
                      commitQualityContinuously: true,
                      showAppleEditing:
                          _cfg.backend == ConversionBackend.rust &&
                          appleEditing,
                      appleEditingEnabled: appleEditing,
                      showGainMap444:
                          _cfg.backend == ConversionBackend.rust &&
                          appleEditing &&
                          HardwareEncodeService.supportsGainMap444,
                      onOutputTargetChanged: _setOutputTarget,
                      onQualityChanged: (value) {
                        setState(() => _cfg.jpegQuality = value);
                        _emit();
                      },
                      onStyles2Changed: (value) {
                        _cfg.applePhotographicStyles = value;
                        _updateAppleEditing(value);
                      },
                      onStyles3Changed: (value) {
                        setState(() => _cfg.applePhotographicStyles3 = value);
                        _updateAppleEditing(value);
                      },
                      onPortraitChanged: (value) {
                        _cfg.applePortrait = value;
                        _updateAppleEditing(value);
                      },
                      onGainMap444Changed: (value) {
                        _cfg.gainMap444 = value;
                        _emit();
                      },
                    ),
                    const SizedBox(height: 8),
                    if (Platform.isMacOS) ...[
                      ExpansionTile(
                        initiallyExpanded: false,
                        tilePadding: EdgeInsets.zero,
                        childrenPadding: EdgeInsets.zero,
                        title: Text(_t('一帧影像，动用两台手机', 'One Frame, Two Phones')),
                        subtitle: Text(
                          _t(
                            '在 iPhone「照片」中编辑并回传 HEIC。使用 OPPO 原片 HDR 时请勿裁剪或缩放。',
                            'Edit in Photos on iPhone and return the HEIC. Keep the original framing and size to reuse the OPPO HDR gain map.',
                          ),
                        ),
                        children: [
                          const SizedBox(height: 8),
                          ListTile(
                            contentPadding: EdgeInsets.zero,
                            leading: const Icon(Icons.photo_library_outlined),
                            title: Text(_t('OPPO 原始照片', 'OPPO original photo')),
                            subtitle: Text(
                              _writebackDonorPath ??
                                  _t(
                                    'OPPO 兼容模式需要原片。Apple 标准模式可留空。',
                                    'Required for OPPO Compatible. Optional for Apple Standard.',
                                  ),
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                            ),
                            trailing: OutlinedButton(
                              onPressed: _writebackRunning
                                  ? null
                                  : () => _pickWritebackPhoto(donor: true),
                              child: Text(_t('选择', 'Choose')),
                            ),
                          ),
                          ListTile(
                            contentPadding: EdgeInsets.zero,
                            leading: const Icon(Icons.phone_iphone),
                            title: Text(
                              _t('iPhone 回传照片', 'iPhone returned photo'),
                            ),
                            subtitle: Text(
                              _writebackReturnedPath ?? _t('必需', 'Required'),
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                            ),
                            trailing: OutlinedButton(
                              onPressed: _writebackRunning
                                  ? null
                                  : () => _pickWritebackPhoto(donor: false),
                              child: Text(_t('选择', 'Choose')),
                            ),
                          ),
                          SizedBox(
                            width: double.infinity,
                            child: SegmentedButton<OutputMode>(
                              showSelectedIcon: false,
                              segments: OutputMode.values
                                  .map(
                                    (mode) => ButtonSegment<OutputMode>(
                                      value: mode,
                                      label: Text(_outputTitle(mode)),
                                    ),
                                  )
                                  .toList(),
                              selected: {_cfg.outputMode},
                              onSelectionChanged: _writebackRunning
                                  ? null
                                  : (value) => _setOutputMode(value.first),
                            ),
                          ),
                          SwitchListTile.adaptive(
                            contentPadding: EdgeInsets.zero,
                            title: Text(
                              _t(
                                '按 OPPO 原始照片恢复可见原机水印',
                                'Restore visible original watermark from OPPO source',
                              ),
                            ),
                            subtitle: Text(
                              !_writebackOptions.canRestore
                                  ? _t(
                                      '选择 OPPO 原始照片后可恢复可见水印。',
                                      'Select the OPPO original to restore its visible watermark.',
                                    )
                                  : _writebackOptions.restore
                                  ? _t(
                                      '仅在原片有可见水印时恢复。',
                                      'Restores a visible watermark if present.',
                                    )
                                  : _t('保留回传画面。', 'Keeps the returned image.'),
                            ),
                            value: _writebackOptions.restore,
                            onChanged: _writebackRunning || !_writebackOptions.canRestore
                                ? null
                                : (value) => setState(() {
                                    _writebackRestoreWatermark = value;
                                  }),
                          ),
                          Text(
                            _cfg.outputMode == OutputMode.oppo
                                ? _t(
                                    'OPPO 兼容模式保留原片的相机尾部数据。',
                                    'OPPO Compatible keeps the original camera footer.',
                                  )
                                : _t(
                                    'Apple 标准模式不附加 OPPO 尾部。',
                                    'Apple Standard does not add an OPPO footer.',
                                  ),
                            style: theme.textTheme.bodySmall?.copyWith(
                              color: theme.colorScheme.onSurfaceVariant,
                            ),
                          ),
                          const SizedBox(height: 8),
                          Align(
                            alignment: Alignment.centerRight,
                            child: FilledButton.icon(
                              onPressed:
                                  _writebackReturnedPath == null ||
                                      _writebackRunning ||
                                      (_cfg.outputMode == OutputMode.oppo &&
                                          _writebackDonorPath == null)
                                  ? null
                                  : _runReturnedPhotoWriteback,
                              icon: _writebackRunning
                                  ? const SizedBox(
                                      width: 16,
                                      height: 16,
                                      child: CircularProgressIndicator(
                                        strokeWidth: 2,
                                      ),
                                    )
                                  : const Icon(Icons.output),
                              label: Text(
                                _writebackRunning
                                    ? t('处理中…', 'Processing…')
                                    : t('生成输出', 'Generate output'),
                              ),
                            ),
                          ),
                          const SizedBox(height: 8),
                        ],
                      ),
                      const SizedBox(height: 12),
                    ],

                    // Output directory — desktop only. Android scoped storage
                    // and the iOS sandbox both make an arbitrary writable
                    // directory impossible; output goes to the app-scoped dir
                    // and is exported via 保存到图库 / 分享.
                    Text(
                      t('输出与性能', 'Output & performance'),
                      style: theme.textTheme.titleMedium?.copyWith(
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    const SizedBox(height: 8),
                    if (!Platform.isAndroid && !Platform.isIOS) ...[
                      Row(
                        children: [
                          Expanded(
                            child: Text(
                              _cfg.outputDirectory ??
                                  t('使用源文件目录', 'Use source directory'),
                              style: theme.textTheme.bodyMedium?.copyWith(
                                color: _cfg.outputDirectory == null
                                    ? theme.colorScheme.onSurfaceVariant
                                    : null,
                              ),
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                          IconButton(
                            icon: const Icon(Icons.folder_open),
                            tooltip: t('选择目录', 'Choose directory'),
                            onPressed: _chooseDirectory,
                          ),
                          IconButton(
                            icon: const Icon(Icons.clear),
                            tooltip: t('清除', 'Clear'),
                            onPressed: _cfg.outputDirectory != null
                                ? () {
                                    setState(() => _cfg.outputDirectory = null);
                                    _emit();
                                  }
                                : null,
                          ),
                        ],
                      ),
                      const SizedBox(height: 20),
                    ],

                    SwitchListTile(
                      contentPadding: EdgeInsets.zero,
                      title: Text(
                        (Platform.isAndroid || Platform.isIOS)
                            ? t('按拍摄模式分相册', 'Group into albums by capture mode')
                            : t(
                                '按拍摄模式分目录输出',
                                'Output into capture-mode subdirectories',
                              ),
                      ),
                      subtitle: Text(
                        (Platform.isAndroid || Platform.isIOS)
                            ? t(
                                '保存到图库时按“大师模式 / 人像 / 夜景”等分相册。',
                                'When saving to the gallery, group into albums like “Master mode / Portrait / Night”.',
                              )
                            : t(
                                '将已识别的照片写入“大师模式 / 人像 / 夜景”等子目录。',
                                'Write recognized photos into subdirectories like “Master mode / Portrait / Night”.',
                              ),
                      ),
                      value: _cfg.categorizeOutputByMode,
                      onChanged: (value) {
                        setState(() => _cfg.categorizeOutputByMode = value);
                        _emit();
                      },
                    ),
                    const SizedBox(height: 12),

                    // Advanced output-format options. Defaults are correct
                    // for OPPO/OnePlus HDR files; changing them can make the
                    // result unreadable in OPPO's gallery, so keep them
                    // collapsed behind a warning header.
                    ExpansionTile(
                      initiallyExpanded: false,
                      tilePadding: EdgeInsets.zero,
                      childrenPadding: EdgeInsets.zero,
                      title: Text(
                        t('兼容性高级设置', 'Advanced compatibility'),
                        style: theme.textTheme.titleSmall?.copyWith(
                          color: theme.colorScheme.error,
                        ),
                      ),
                      subtitle: Text(
                        t(
                          '一般保持默认；只在排查相册兼容性时修改',
                          'Keep defaults normally; change only when troubleshooting gallery compatibility',
                        ),
                      ),
                      leading: Icon(
                        Icons.tune,
                        size: 20,
                        color: theme.colorScheme.error,
                      ),
                      children: [
                        const SizedBox(height: 8),
                        Text(
                          t('输入照片类型', 'Input photo type'),
                          style: theme.textTheme.titleSmall,
                        ),
                        const SizedBox(height: 4),
                        SizedBox(
                          width: double.infinity,
                          child: SegmentedButton<Family>(
                            showSelectedIcon: false,
                            segments: Family.values
                                .map(
                                  (f) => ButtonSegment<Family>(
                                    value: f,
                                    label: Text(f.appTitle),
                                  ),
                                )
                                .toList(),
                            selected: {_cfg.family},
                            onSelectionChanged: (v) {
                              setState(() => _cfg.family = v.first);
                              _emit();
                            },
                          ),
                        ),
                        const SizedBox(height: 4),
                        Text(
                          t(
                            '自动检测 X6/X7；不确定时保持“自动”。',
                            'Auto-detect X6/X7; keep “Auto” when unsure.',
                          ),
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: theme.colorScheme.onSurfaceVariant,
                          ),
                        ),
                        const SizedBox(height: 20),
                        DropdownButtonFormField<OppoCompatMode>(
                          initialValue: _cfg.oppoCompatibility,
                          decoration: InputDecoration(
                            labelText: t(
                              'OPPO 兼容模式',
                              'OPPO compatibility mode',
                            ),
                            border: const OutlineInputBorder(),
                          ),
                          items: OppoCompatMode.values
                              .map(
                                (mode) => DropdownMenuItem(
                                  value: mode,
                                  child: Text(mode.appTitle),
                                ),
                              )
                              .toList(),
                          onChanged: _cfg.outputMode == OutputMode.apple
                              ? null
                              : (mode) {
                                  if (mode == null) return;
                                  setState(() {
                                    _cfg.outputMode = OutputMode.oppo;
                                    _cfg.oppoCompatibility = mode;
                                    if (mode != OppoCompatMode.off) {
                                      _cfg.applePhotographicStyles = false;
                                      _cfg.applePhotographicStyles3 = false;
                                      _cfg.applePortrait = false;
                                    }
                                  });
                                  _emit();
                                },
                        ),
                        const SizedBox(height: 4),
                        Text(
                          _cfg.oppoCompatibility.appHelp,
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: theme.colorScheme.onSurfaceVariant,
                          ),
                        ),
                        const SizedBox(height: 20),
                        DropdownButtonFormField<OppoCameraTailMode>(
                          initialValue: _cfg.oppoCameraTail,
                          decoration: InputDecoration(
                            labelText: t(
                              '保留 OPPO 相机附加信息',
                              'Keep OPPO camera extras',
                            ),
                            border: const OutlineInputBorder(),
                          ),
                          items: OppoCameraTailMode.values
                              .map(
                                (mode) => DropdownMenuItem(
                                  value: mode,
                                  child: Text(mode.appTitle),
                                ),
                              )
                              .toList(),
                          onChanged: _cfg.outputMode == OutputMode.apple
                              ? null
                              : (mode) {
                                  if (mode == null) return;
                                  setState(() {
                                    _cfg.outputMode = OutputMode.oppo;
                                    _cfg.oppoCameraTail = mode;
                                  });
                                  _emit();
                                },
                        ),
                        const SizedBox(height: 4),
                        Text(
                          _cfg.oppoCameraTail.appHelp,
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: theme.colorScheme.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 12),

                    // Skip existing
                    SwitchListTile(
                      contentPadding: EdgeInsets.zero,
                      title: Text(t('跳过已有有效输出', 'Skip existing valid output')),
                      subtitle: Text(
                        t(
                          '批量处理时跳过已包含有效 ISO gain map 的输出；手动重新转换不受影响。',
                          'Skip files with valid ISO gain maps during batch processing; manual re-conversion always applies.',
                        ),
                      ),
                      value: _cfg.skipExisting,
                      dense: true,
                      onChanged: (v) {
                        setState(() => _cfg.skipExisting = v);
                        _emit();
                      },
                    ),
                    const SizedBox(height: 12),

                    // Motion Photo default policy (per-card menu overrides).
                    Row(
                      children: [
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                t('动态照片默认策略', 'Default Motion Photo policy'),
                                style: theme.textTheme.bodyLarge,
                              ),
                              Text(
                                t(
                                  '新加入的动态照片按此策略处理，可在卡片上逐张修改。',
                                  'Newly added motion photos use this policy; you can change it per card.',
                                ),
                                style: theme.textTheme.bodySmall?.copyWith(
                                  color: theme.colorScheme.onSurfaceVariant,
                                ),
                              ),
                            ],
                          ),
                        ),
                        DropdownButton<MotionPhotoMode>(
                          value: _cfg.motionPhotoDefaultMode,
                          onChanged: (mode) {
                            if (mode == null) return;
                            setState(() => _cfg.motionPhotoDefaultMode = mode);
                            _emit();
                          },
                          items: MotionPhotoMode.values
                              .map(
                                (mode) => DropdownMenuItem(
                                  value: mode,
                                  child: Text(mode.displayName),
                                ),
                              )
                              .toList(),
                        ),
                      ],
                    ),
                    const SizedBox(height: 12),

                    // Live Photo container: loose HEIC + MOV or one .pvt bundle.
                    Row(
                      children: [
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                t(
                                  'Apple 实况默认处理',
                                  'Default Apple Live Photo handling',
                                ),
                                style: theme.textTheme.bodyLarge,
                              ),
                              Text(
                                t(
                                  '拖入或选择 Apple HEIC + MOV 时的默认策略；默认自动跟随输出目标（Apple 标准保留苹果实况并支持摄影风格，OPPO/JPEG 导出 Google 动态照片），卡片上可逐张切换。',
                                  'Default handling for Apple HEIC + MOV pairs; auto follows the output target (Apple preserves Live Photo with Styles, OPPO/JPEG exports Google Motion Photo), editable per card.',
                                ),
                                style: theme.textTheme.bodySmall?.copyWith(
                                  color: theme.colorScheme.onSurfaceVariant,
                                ),
                              ),
                            ],
                          ),
                        ),
                        DropdownButton<AppleLivePhotoDefaultPolicy>(
                          value: _cfg.appleLivePhotoDefaultPolicy,
                          onChanged: (policy) {
                            if (policy == null) return;
                            setState(
                              () => _cfg.appleLivePhotoDefaultPolicy = policy,
                            );
                            _emit();
                          },
                          items: AppleLivePhotoDefaultPolicy.values
                              .map(
                                (policy) => DropdownMenuItem(
                                  value: policy,
                                  child: Text(policy.displayName),
                                ),
                              )
                              .toList(),
                        ),
                      ],
                    ),
                    const SizedBox(height: 12),

                    // Live Photo container: loose HEIC + MOV or one .pvt bundle.
                    SwitchListTile(
                      contentPadding: EdgeInsets.zero,
                      title: Text(
                        t('Live Photo 打包为 .pvt', 'Package Live Photos as .pvt'),
                      ),
                      subtitle: Text(
                        t(
                          '输出 <名称>.pvt 文件夹（HEIF + MOV + metadata.plist），Mac 照片可直接导入为一个 Live Photo；iOS/macOS 直接分享该包，其他平台打包为 zip。',
                          'Write a <name>.pvt folder (HEIF + MOV + metadata.plist) that Mac Photos imports as one Live Photo; iOS/macOS share the bundle, other platforms a zip.',
                        ),
                      ),
                      value: _cfg.livePhotoBundle,
                      dense: true,
                      onChanged: (v) {
                        setState(() => _cfg.livePhotoBundle = v);
                        _emit();
                      },
                    ),
                    const SizedBox(height: 12),

                    // Concurrency
                    Row(
                      children: [
                        Text(
                          t('最大并行数', 'Max concurrency'),
                          style: theme.textTheme.bodyLarge,
                        ),
                        const Spacer(),
                        IconButton(
                          icon: const Icon(Icons.remove),
                          onPressed: _cfg.maxConcurrentJobs > 1
                              ? () {
                                  setState(() => _cfg.maxConcurrentJobs--);
                                  _emit();
                                }
                              : null,
                        ),
                        Text(
                          '${_cfg.maxConcurrentJobs}',
                          style: theme.textTheme.titleMedium?.copyWith(
                            fontFamily: 'monospace',
                          ),
                        ),
                        IconButton(
                          icon: const Icon(Icons.add),
                          onPressed: _cfg.maxConcurrentJobs < 4
                              ? () {
                                  setState(() => _cfg.maxConcurrentJobs++);
                                  _emit();
                                }
                              : null,
                        ),
                      ],
                    ),
                    const SizedBox(height: 12),

                    // File name suffix
                    TextField(
                      decoration: InputDecoration(
                        labelText: t('输出文件名后缀', 'Output filename suffix'),
                        hintText: '_iso',
                        border: const OutlineInputBorder(),
                        isDense: true,
                      ),
                      enabled: _cfg.outputDirectory == null,
                      controller: _suffixController,
                      onChanged: (v) {
                        // Allow empty to mean "no suffix" instead of forcing
                        // back to '_iso' (which made clearing the field stick).
                        _cfg.fileNameSuffix = v.trim();
                        _emit();
                      },
                    ),
                    const SizedBox(height: 4),
                    if (!Platform.isAndroid && !Platform.isIOS)
                      Text(
                        t(
                          '设置输出目录后，后缀将被忽略。',
                          'The suffix is ignored once an output directory is set.',
                        ),
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: theme.colorScheme.onSurfaceVariant,
                        ),
                      ),
                    const SizedBox(height: 20),

                    // Auto-save to gallery (mobile: Android/iOS)
                    if (Platform.isAndroid || Platform.isIOS) ...[
                      SwitchListTile(
                        contentPadding: EdgeInsets.zero,
                        title: Text(
                          t(
                            '转换完成后自动保存到图库',
                            'Auto-save to gallery after conversion',
                          ),
                        ),
                        subtitle: Text(
                          t(
                            '批量转换结束后自动存入相册（遵循分相册设置）。',
                            'Automatically save to the gallery when a batch finishes (respects album grouping).',
                          ),
                          style: theme.textTheme.bodySmall,
                        ),
                        value: _cfg.autoSaveToGallery,
                        dense: true,
                        onChanged: (v) {
                          setState(() => _cfg.autoSaveToGallery = v);
                          _emit();
                        },
                      ),
                      const SizedBox(height: 8),
                    ],

                    // All-files access (Android only): needed to read original
                    // HEIC files by path and preserve GPS (OPPO's content
                    // stream strips it).
                    if (Platform.isAndroid) ...[
                      FutureBuilder<bool>(
                        future: allFilesAccessGranted(),
                        builder: (context, snapshot) {
                          final granted = snapshot.data ?? false;
                          return ListTile(
                            contentPadding: EdgeInsets.zero,
                            leading: const Icon(Icons.folder_special_outlined),
                            title: Text(t('保留位置信息', 'Preserve location data')),
                            subtitle: Text(
                              granted
                                  ? t(
                                      '「所有文件访问」已授予，转换保留 GPS',
                                      'All files access granted; conversion preserves GPS',
                                    )
                                  : t(
                                      '授予后可保留照片 GPS 位置',
                                      'Grant to preserve photo GPS location',
                                    ),
                              style: theme.textTheme.bodySmall,
                            ),
                            trailing: granted
                                ? const Icon(
                                    Icons.check_circle,
                                    color: Colors.green,
                                    size: 20,
                                  )
                                : const Icon(Icons.open_in_new, size: 18),
                            onTap: () async {
                              final messenger = ScaffoldMessenger.of(context);
                              final ok = await ensureAllFilesAccess();
                              if (!mounted) return;
                              setState(() {});
                              messenger.showSnackBar(
                                SnackBar(
                                  content: Text(
                                    ok
                                        ? t(
                                            '已授予「所有文件访问」，转换将保留 GPS',
                                            'All files access granted; conversion will preserve GPS',
                                          )
                                        : t(
                                            '未授予权限，转换将丢失 GPS 位置',
                                            'Permission not granted; conversion will lose GPS location',
                                          ),
                                  ),
                                  duration: const Duration(seconds: 2),
                                ),
                              );
                            },
                          );
                        },
                      ),
                      const SizedBox(height: 8),
                    ],

                    // Battery optimization entry (Android only)
                    if (Platform.isAndroid) ...[
                      ListTile(
                        contentPadding: EdgeInsets.zero,
                        leading: const Icon(Icons.battery_saver),
                        title: Text(t('后台转换', 'Background conversion')),
                        subtitle: Text(
                          t(
                            '设置耗电行为控制以保持后台转换',
                            'Configure power behavior to keep background conversion running',
                          ),
                          style: theme.textTheme.bodySmall,
                        ),
                        trailing: const Icon(Icons.open_in_new, size: 18),
                        onTap: () {
                          const batteryChannel = MethodChannel(
                            'xdremux/battery',
                          );
                          batteryChannel.invokeMethod<bool>(
                            'openOemBatterySettings',
                          );
                        },
                      ),
                      const SizedBox(height: 8),
                    ],

                    // Hardware encoding toggle (Android MediaCodec tile path /
                    // the core's VideoToolbox encoder on macOS+iOS,
                    // experimental)
                    if (Platform.isAndroid ||
                        Platform.isMacOS ||
                        Platform.isIOS) ...[
                      SwitchListTile(
                        contentPadding: EdgeInsets.zero,
                        title: Text(_t('GPU 硬件编码', 'GPU hardware encoding')),
                        subtitle: Text(
                          _gpuExcludesAppleEditing &&
                                  (_cfg.applePhotographicStyles ||
                                      _cfg.applePortrait)
                              ? _t(
                                  'Apple 照片可调功能需要软件编码，已自动关闭。',
                                  'Apple Photos editable features require software encoding and disable this option.',
                                )
                              : '${_gpuExcludesAppleEditing ? _t('使用设备硬件加速普通 HDR 转换。', 'Use hardware acceleration for standard HDR conversion.') : _t('用 VideoToolbox 编码所有转换，包括摄影风格、人像和实况照片；关闭时使用 x265 软件编码。', 'Encodes every conversion with VideoToolbox, including Photographic Styles, Portrait and Live Photos; off uses x265 software encoding.')} '
                                    '${switch (_hwAvailable) {
                                      null => _t('正在检测硬件编码器…', 'Detecting hardware encoder…'),
                                      true => _t('硬件编码器：可用', 'Hardware encoder: available'),
                                      false => _t('硬件编码器：不可用', 'Hardware encoder: unavailable'),
                                    }}',
                          style: theme.textTheme.bodySmall,
                        ),
                        value: _cfg.hardwareEncode,
                        dense: true,
                        onChanged:
                            _gpuExcludesAppleEditing &&
                                (_cfg.applePhotographicStyles ||
                                    _cfg.applePortrait)
                            ? null
                            : !_gpuExcludesAppleEditing
                            // macOS/iOS: only the encoder changes; the core
                            // keeps the chosen output and its options.
                            ? (v) {
                                setState(() => _cfg.hardwareEncode = v);
                                _emit();
                              }
                            : (v) {
                                // GPU 硬件编码只输出 4:2:0 gain map，正好是 OPPO 图库
                                // 需要的格式。开启时强制 OPPO 兼容模式，保证输出能
                                // 被 OPPO 图库识别。
                                if (v &&
                                    _cfg.oppoCompatibility !=
                                        OppoCompatMode.on) {
                                  _cfg.oppoCompatibility = OppoCompatMode.on;
                                }
                                if (v) {
                                  _cfg.outputMode = OutputMode.oppo;
                                  _cfg.applePhotographicStyles = false;
                                  _cfg.applePhotographicStyles3 = false;
                                  _cfg.applePortrait = false;
                                }
                                setState(() => _cfg.hardwareEncode = v);
                                _emit();
                              },
                      ),
                      const SizedBox(height: 8),
                    ],

                    // Hardware-encoding diagnostic probe (Android only, dev)
                    if (Platform.isAndroid) ...[
                      ListTile(
                        contentPadding: EdgeInsets.zero,
                        leading: const Icon(Icons.speed),
                        title: Text(t('硬件编码检测', 'Hardware encoder detection')),
                        subtitle: Text(
                          t(
                            '检测 MediaCodec HEVC 编码器对 4:4:4 的支持（开发用）',
                            'Detect MediaCodec HEVC encoder 4:4:4 support (dev)',
                          ),
                          style: theme.textTheme.bodySmall,
                        ),
                        trailing: const Icon(Icons.open_in_new, size: 18),
                        onTap: () async {
                          const probeChannel = MethodChannel(
                            'xdremux/hevc-probe',
                          );
                          try {
                            final result = await probeChannel
                                .invokeMethod<Map<Object?, Object?>>('probe');
                            if (!context.mounted) return;
                            _showProbeResultDialog(result);
                          } catch (e) {
                            if (!context.mounted) return;
                            showDialog<void>(
                              context: context,
                              builder: (ctx) => AlertDialog(
                                title: Text(
                                  t(
                                    '硬件编码检测失败',
                                    'Hardware encoder detection failed',
                                  ),
                                ),
                                content: Text('$e'),
                                actions: [
                                  TextButton(
                                    onPressed: () => Navigator.pop(ctx),
                                    child: Text(t('知道了', 'Got it')),
                                  ),
                                ],
                              ),
                            );
                          }
                        },
                      ),
                      const SizedBox(height: 8),
                    ],

                    // iOS: jump to the app's Documents in Files
                    // (shareddocuments:// is the system URL for that).
                    if (Platform.isIOS) ...[
                      const Divider(),
                      const SizedBox(height: 8),
                      ListTile(
                        contentPadding: EdgeInsets.zero,
                        leading: const Icon(Icons.folder_open),
                        title: Text(t('打开输出目录', 'Open output directory')),
                        subtitle: Text(
                          t(
                            '在「文件」App 中查看已转换的照片',
                            'View converted photos in the Files app',
                          ),
                          style: Theme.of(context).textTheme.bodySmall,
                        ),
                        onTap: () => launchUrl(Uri.parse('shareddocuments://')),
                      ),
                    ],

                    // Cache management (Android / iOS)
                    const Divider(),
                    CodecDiagnosticsTile(
                      english: _cfg.language == AppLanguage.english,
                    ),

                    const Divider(),
                    ListTile(
                      contentPadding: EdgeInsets.zero,
                      leading: const Icon(Icons.gavel_outlined),
                      title: Text(t('开源许可', 'Open source licenses')),
                      subtitle: Text(
                        t(
                          'GPL-3.0-only；源代码、x265 与第三方组件许可',
                          'GPL-3.0-only; source code, x265 and third-party licenses',
                        ),
                        style: Theme.of(context).textTheme.bodySmall,
                      ),
                      onTap: () => showAppLicenses(
                        context,
                        english: _cfg.language == AppLanguage.english,
                      ),
                    ),

                    if (Platform.isAndroid || Platform.isIOS) ...[
                      const Divider(),
                      const SizedBox(height: 8),
                      _CacheManagementTile(),
                    ],
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Android / iOS: shows picked-files cache and output-dir sizes, with
/// buttons to clear them. The file picker and share intake write provider
/// bytes into the app cache; converted outputs accumulate in the app-scoped
/// output dir; neither is auto-cleaned.
class _CacheManagementTile extends StatefulWidget {
  @override
  State<_CacheManagementTile> createState() => _CacheManagementTileState();
}

class _CacheManagementTileState extends State<_CacheManagementTile> {
  int _cacheSize = 0;
  int _outputSize = 0;
  bool _cleared = false;

  @override
  void initState() {
    super.initState();
    _refresh();
  }

  /// App-scoped output directory: Android external files dir, iOS
  /// Documents/output. Returns null when unavailable.
  Future<Directory?> _outputDir() async {
    if (Platform.isIOS) {
      final docs = await getApplicationDocumentsDirectory();
      return Directory('${docs.path}${Platform.pathSeparator}output');
    }
    return await getExternalStorageDirectory();
  }

  Future<int> _dirSize(Directory dir) async {
    if (!dir.existsSync()) return 0;
    int total = 0;
    await for (final entity in dir.list(recursive: true)) {
      if (entity is File) total += await entity.length();
    }
    return total;
  }

  Future<void> _refresh() async {
    try {
      // Cache: picked_files (file picker / share intake fallback)
      final tempDir = await getTemporaryDirectory();
      final pickedDir = Directory(
        '${tempDir.path}${Platform.pathSeparator}picked_files',
      );
      final cacheSize = await _dirSize(pickedDir);

      int outputSize = 0;
      final outDir = await _outputDir();
      if (outDir != null) {
        outputSize = await _dirSize(outDir);
      }

      if (mounted) {
        setState(() {
          _cacheSize = cacheSize;
          _outputSize = outputSize;
          _cleared = false;
        });
      }
    } catch (_) {}
  }

  Future<void> _clearCache() async {
    try {
      final tempDir = await getTemporaryDirectory();
      final pickedDir = Directory(
        '${tempDir.path}${Platform.pathSeparator}picked_files',
      );
      if (pickedDir.existsSync()) await pickedDir.delete(recursive: true);
      if (mounted) {
        setState(() {
          _cacheSize = 0;
          _cleared = true;
        });
      }
    } catch (_) {}
  }

  Future<void> _clearOutput() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        icon: const Icon(Icons.warning_amber),
        title: Text(t('清除输出目录？', 'Clear output directory?')),
        content: Text(
          t(
            '输出目录中的已转换文件将被删除，此操作不可撤销。',
            'Converted files in the output directory will be deleted; this cannot be undone.',
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: Text(t('取消', 'Cancel')),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(t('确认清除', 'Confirm clear')),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    try {
      final outDir = await _outputDir();
      if (outDir != null && outDir.existsSync()) {
        await for (final entity in outDir.list()) {
          if (entity is File) await entity.delete();
          if (entity is Directory) await entity.delete(recursive: true);
        }
        if (!outDir.existsSync()) await outDir.create(recursive: true);
      }
      if (mounted) setState(() => _outputSize = 0);
    } catch (_) {}
  }

  String _formatSize(int bytes) {
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    if (bytes < 1024 * 1024 * 1024) {
      return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
    }
    return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(2)} GB';
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Column(
      children: [
        ListTile(
          contentPadding: EdgeInsets.zero,
          leading: Icon(
            _cleared && _cacheSize == 0
                ? Icons.check_circle_outline
                : Icons.delete_sweep_outlined,
            color: _cleared && _cacheSize == 0 ? Colors.green : null,
          ),
          title: Text(t('清除文件缓存', 'Clear file cache')),
          subtitle: Text(
            _cacheSize > 0
                ? t(
                    '已缓存 ${_formatSize(_cacheSize)}（文件选择器临时副本）',
                    'Cached ${_formatSize(_cacheSize)} (file picker temp copies)',
                  )
                : t('无缓存文件', 'No cached files'),
            style: theme.textTheme.bodySmall,
          ),
          trailing: _cacheSize > 0
              ? TextButton(
                  onPressed: _clearCache,
                  child: Text(t('清除', 'Clear')),
                )
              : null,
        ),
        ListTile(
          contentPadding: EdgeInsets.zero,
          leading: const Icon(Icons.output_outlined),
          title: Text(t('清除输出目录', 'Clear output directory')),
          subtitle: Text(
            _outputSize > 0
                ? t(
                    '已转换文件共 ${_formatSize(_outputSize)}',
                    'Converted files total ${_formatSize(_outputSize)}',
                  )
                : t('输出目录为空', 'Output directory is empty'),
            style: theme.textTheme.bodySmall,
          ),
          trailing: _outputSize > 0
              ? TextButton(
                  onPressed: _clearOutput,
                  child: Text(t('清除', 'Clear')),
                )
              : null,
        ),
      ],
    );
  }
}

// ============================================================================
// Queue cards
// ============================================================================

class _FeatureChip extends StatelessWidget {
  final IconData icon;
  final String label;

  const _FeatureChip({required this.icon, required this.label});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      decoration: BoxDecoration(
        color: theme.colorScheme.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(99),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 15, color: theme.colorScheme.onSurfaceVariant),
          const SizedBox(width: 5),
          Flexible(
            fit: FlexFit.loose,
            child: Text(
              label,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: theme.textTheme.labelMedium,
            ),
          ),
        ],
      ),
    );
  }
}

/// Responsive queue item, public so layout regressions can be exercised with
/// populated motion-photo data rather than only an empty home page.
class MobileQueueCard extends StatelessWidget {
  final OutputTarget outputTarget;
  final QueueItem item;
  final PhotoItemPlan? plan;
  final bool isSelected;
  final Key? cardKey;
  final Key? imageKey;
  final VoidCallback onTap;
  final VoidCallback? onDetails;
  final VoidCallback? onOutputActions;
  final VoidCallback? onSendOriginal;
  final VoidCallback onRetry;
  final VoidCallback onRemove;
  final ValueChanged<MotionPhotoMode?> onMotionModeChanged;
  final ValueChanged<AppleLivePhotoMode?>? onAppleLiveModeChanged;

  const MobileQueueCard({
    super.key,
    this.outputTarget = OutputTarget.oppoHeic,
    required this.item,
    this.plan,
    required this.isSelected,
    this.cardKey,
    this.imageKey,
    required this.onTap,
    this.onDetails,
    this.onOutputActions,
    this.onSendOriginal,
    required this.onRetry,
    required this.onRemove,
    required this.onMotionModeChanged,
    this.onAppleLiveModeChanged,
  });

  Color _statusColor(ThemeData theme) {
    return switch (item.status) {
      QueueItemStatus.converted => Colors.green.shade700,
      QueueItemStatus.failed => theme.colorScheme.error,
      QueueItemStatus.running => theme.colorScheme.primary,
      QueueItemStatus.skippedExisting ||
      QueueItemStatus.skippedPolicy ||
      QueueItemStatus.cancelled => theme.colorScheme.onSurfaceVariant,
      QueueItemStatus.pending => Colors.orange.shade800,
    };
  }

  String get _supportingText {
    if (item.status == QueueItemStatus.running) {
      return item.progressLabel.isEmpty
          ? t('正在准备转换…', 'Preparing conversion…')
          : item.progressLabel;
    }
    if (item.status == QueueItemStatus.failed) {
      return item.errorMessage ??
          t('转换未完成，轻触查看详情。', 'Conversion incomplete; tap for details.');
    }
    if (item.status == QueueItemStatus.skippedExisting ||
        item.status == QueueItemStatus.skippedPolicy) {
      return item.policyReason ?? item.outputPlanStatus.displayName;
    }
    return item.outputPlanStatus.blocksConversion
        ? item.outputPlanStatus.displayName
        : '';
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final statusColor = _statusColor(theme);
    final canRetry =
        item.status == QueueItemStatus.failed ||
        item.status == QueueItemStatus.cancelled;
    final outputDescription = plan == null
        ? null
        : describePhotoOutput(item, plan!, actualResult: item.isSuccessful);

    final flight = PhotoDetailsFlightScope.maybeOf(context);
    final hideImage =
        flight?.itemId == item.id && flight?.hideSourceImage == true;

    return Card(
      key: cardKey,
      color: isSelected
          ? theme.colorScheme.secondaryContainer.withAlpha(150)
          : theme.colorScheme.surface,
      clipBehavior: Clip.antiAlias,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(18),
        side: isSelected
            ? BorderSide(color: theme.colorScheme.primary, width: 1.5)
            : BorderSide(color: theme.dividerColor.withAlpha(90)),
      ),
      child: InkWell(
        onTap: onTap,
        onHighlightChanged: context
            .findAncestorStateOfType<QueueCardMotionState>()
            ?.highlight,
        onHover: context.findAncestorStateOfType<QueueCardMotionState>()?.hover,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(10, 10, 8, 10),
          child: Row(
            children: [
              SizedBox(
                width: 76,
                height: 76,
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(12),
                  child: Opacity(
                    opacity: hideImage ? 0 : 1,
                    child: QueuePhotoThumbnail(
                      key: imageKey,
                      inputPath: item.inputPath,
                      outputPath: item.outputPath,
                      showToggle: false,
                      isConverted: item.status == QueueItemStatus.converted,
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Padding(
                  padding: const EdgeInsets.only(right: 8),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Wrap(
                        spacing: 8,
                        runSpacing: 4,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          Text(
                            item.fileName,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: theme.textTheme.titleSmall?.copyWith(
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                          _MobileStatusPill(
                            label: item.status.displayName,
                            color: statusColor,
                          ),
                        ],
                      ),
                      const SizedBox(height: 5),
                      QueueSourceLabels(item: item),
                      if (outputDescription != null) ...[
                        const SizedBox(height: 5),
                        Row(
                          children: [
                            Expanded(
                              child: PhotoOutputSummary(
                                description: outputDescription,
                                compact: true,
                                showStatusIcon: false,
                              ),
                            ),
                            PhotoSettingsFade(
                              child: item.hasCustomPhotoSettings
                                  ? Padding(
                                      padding: const EdgeInsets.only(left: 6),
                                      child: _MobileStatusPill(
                                        label: t('自定义', 'Custom'),
                                        color: theme.colorScheme.primary,
                                      ),
                                    )
                                  : null,
                            ),
                          ],
                        ),
                      ],
                      const SizedBox(height: 5),
                      QueueOutputRow(
                        item: item,
                        target: outputTarget,
                        plan: plan,
                        onMotionModeChanged: onMotionModeChanged,
                        onAppleLiveModeChanged: onAppleLiveModeChanged,
                      ),
                      if (item.appleLivePairError != null &&
                          !item.hasAppleLivePair)
                        Padding(
                          padding: const EdgeInsets.only(top: 4),
                          child: Text(
                            t(
                              '同目录实况视频未配对：${item.appleLivePairError}',
                              'Companion video not paired: ${item.appleLivePairError}',
                            ),
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: theme.textTheme.bodySmall?.copyWith(
                              color: Colors.orange.shade800,
                            ),
                          ),
                        ),
                      if (_supportingText.isNotEmpty) ...[
                        const SizedBox(height: 5),
                        Text(
                          _supportingText,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: item.status == QueueItemStatus.failed
                                ? theme.colorScheme.error
                                : theme.colorScheme.onSurfaceVariant,
                          ),
                        ),
                      ],
                      // Per-file progress bar for the running item. Constrained to
                      // the column width so it never overflows the card.
                      if (item.status == QueueItemStatus.running) ...[
                        const SizedBox(height: 7),
                        LayoutBuilder(
                          builder: (context, constraints) => ClipRRect(
                            borderRadius: BorderRadius.circular(3),
                            child: QueueProgressBar(
                              itemId: item.id,
                              startedAt: item.startedAt,
                              progress: item.progress,
                              backgroundColor:
                                  theme.colorScheme.surfaceContainerHighest,
                              color: theme.colorScheme.primary,
                            ),
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
              ),
              Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (onDetails != null)
                    IconButton(
                      tooltip: t('照片详情', 'Photo details'),
                      icon: const Icon(Icons.info_outline),
                      onPressed: onDetails,
                    ),
                  if (item.status != QueueItemStatus.running)
                    PopupMenuButton<_MobileQueueAction>(
                      tooltip: t('项目操作', 'Item actions'),
                      icon: const Icon(Icons.more_vert),
                      onSelected: (action) {
                        switch (action) {
                          case _MobileQueueAction.output:
                            onOutputActions?.call();
                          case _MobileQueueAction.sendOriginal:
                            onSendOriginal?.call();
                          case _MobileQueueAction.retry:
                            onRetry();
                          case _MobileQueueAction.remove:
                            onRemove();
                        }
                      },
                      itemBuilder: (context) => [
                        if (onSendOriginal != null)
                          PopupMenuItem(
                            value: _MobileQueueAction.sendOriginal,
                            child: ListTile(
                              leading: const Icon(Icons.send),
                              title: Text(
                                t('局域网发送原文件', 'Send original over LAN'),
                              ),
                              contentPadding: EdgeInsets.zero,
                            ),
                          ),
                        if (canUseOutputResult(item) && onOutputActions != null)
                          PopupMenuItem(
                            value: _MobileQueueAction.output,
                            child: ListTile(
                              leading: const Icon(Icons.output_outlined),
                              title: Text(t('成品操作', 'Output actions')),
                              contentPadding: EdgeInsets.zero,
                            ),
                          ),
                        if (canRetry || item.isSuccessful || item.redoPending)
                          PopupMenuItem(
                            value: _MobileQueueAction.retry,
                            child: ListTile(
                              leading: const Icon(Icons.refresh),
                              title: Text(
                                item.isSuccessful || item.redoPending
                                    ? t('重新转换', 'Re-convert')
                                    : t('重新尝试', 'Retry'),
                              ),
                              contentPadding: EdgeInsets.zero,
                            ),
                          ),
                        PopupMenuItem(
                          value: _MobileQueueAction.remove,
                          child: ListTile(
                            leading: const Icon(Icons.delete_outline),
                            title: Text(t('移出队列', 'Remove from queue')),
                            contentPadding: EdgeInsets.zero,
                          ),
                        ),
                      ],
                    ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

enum _ImportSource { photos, files }

enum _OutputAction { save, share, reveal, open, details, reconvert, sendOutput }

enum _MobileQueueAction { output, sendOriginal, retry, remove }

class _MobileStatusPill extends StatelessWidget {
  final String label;
  final Color color;

  const _MobileStatusPill({required this.label, required this.color});

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      decoration: BoxDecoration(
        color: color.withAlpha(24),
        borderRadius: BorderRadius.circular(99),
      ),
      child: Text(
        label,
        style: TextStyle(
          color: color,
          fontSize: 11,
          fontWeight: FontWeight.w700,
        ),
      ),
    );
  }
}

class _PhotoCard extends StatelessWidget {
  final OutputTarget outputTarget;
  final QueueItem item;
  final PhotoItemPlan? plan;
  final bool isSelected;
  final Key? cardKey;
  final Key? imageKey;
  final VoidCallback onTap;
  final VoidCallback onRevealInput;
  final VoidCallback onRevealOutput;
  final VoidCallback? onSendOriginal;
  final VoidCallback onRetry;
  final VoidCallback onRemove;
  final ValueChanged<MotionPhotoMode?> onMotionModeChanged;
  final ValueChanged<AppleLivePhotoMode?>? onAppleLiveModeChanged;
  final VoidCallback onDetails;

  const _PhotoCard({
    required this.outputTarget,
    required this.item,
    this.plan,
    required this.isSelected,
    this.cardKey,
    this.imageKey,
    required this.onTap,
    required this.onRevealInput,
    required this.onRevealOutput,
    this.onSendOriginal,
    required this.onRetry,
    required this.onRemove,
    required this.onMotionModeChanged,
    this.onAppleLiveModeChanged,
    required this.onDetails,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final status = item.status;
    final isRunning = status == QueueItemStatus.running;
    final isDone = status == QueueItemStatus.converted;
    final isFailed = status == QueueItemStatus.failed;
    final isSkipped = status == QueueItemStatus.skippedExisting;
    final outputDescription = plan == null
        ? null
        : describePhotoOutput(item, plan!, actualResult: item.isSuccessful);

    final flight = PhotoDetailsFlightScope.maybeOf(context);
    final hideImage =
        flight?.itemId == item.id && flight?.hideSourceImage == true;

    return InkWell(
      onTap: onTap,
      onHighlightChanged: context
          .findAncestorStateOfType<QueueCardMotionState>()
          ?.highlight,
      onHover: context.findAncestorStateOfType<QueueCardMotionState>()?.hover,
      child: Card(
        key: cardKey,
        clipBehavior: Clip.antiAlias,
        elevation: isSelected ? 4 : 1,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(12),
          side: isSelected
              ? BorderSide(color: theme.colorScheme.primary, width: 2)
              : BorderSide.none,
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Expanded(
              child: Stack(
                fit: StackFit.expand,
                children: [
                  Opacity(
                    opacity: hideImage ? 0 : 1,
                    child: QueuePhotoThumbnail(
                      key: imageKey,
                      inputPath: item.inputPath,
                      outputPath: item.outputPath,
                      isConverted: isDone,
                    ),
                  ),
                  Positioned(
                    top: 6,
                    left: 6,
                    right: 6,
                    child: QueueSourceLabels(item: item, overlay: true),
                  ),
                  if (isRunning)
                    Positioned(
                      left: 0,
                      right: 0,
                      bottom: 0,
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          Center(
                            child: _OverlayBadge(
                              icon: Icons.bolt,
                              label: item.progress != null
                                  ? '${item.progress!.current}/${item.progress!.total}'
                                  : t('转换中', 'Converting'),
                              color: Colors.blue,
                            ),
                          ),
                          const SizedBox(height: 6),
                          QueueProgressBar(
                            itemId: item.id,
                            startedAt: item.startedAt,
                            progress: item.progress,
                            backgroundColor: Colors.white.withAlpha(80),
                            color: Colors.blue,
                          ),
                        ],
                      ),
                    ),
                  if (isDone)
                    Positioned(
                      left: 6,
                      bottom: 6,
                      child: _OverlayBadge(
                        icon: Icons.check_circle,
                        label: t('完成', 'Done'),
                        color: Colors.green,
                      ),
                    ),
                  if (isFailed)
                    Positioned(
                      left: 6,
                      bottom: 6,
                      child: _OverlayBadge(
                        icon: Icons.cancel,
                        label: t('失败', 'Failed'),
                        color: Colors.red,
                      ),
                    ),
                  if (isSkipped)
                    Positioned(
                      left: 6,
                      bottom: 6,
                      child: _OverlayBadge(
                        icon: Icons.skip_next,
                        label: t('已跳过', 'Skipped'),
                        color: Colors.grey,
                      ),
                    ),
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(8, 4, 4, 2),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      item.fileName,
                      style: theme.textTheme.bodySmall?.copyWith(
                        fontWeight: FontWeight.w500,
                        fontSize: 11,
                      ),
                      overflow: TextOverflow.ellipsis,
                      maxLines: 1,
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.only(right: 2),
                    child: Text(
                      item.status.displayName,
                      style: TextStyle(
                        fontSize: 10,
                        color: theme.colorScheme.onSurfaceVariant,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                  if (item.status == QueueItemStatus.running &&
                      item.progress != null)
                    Text(
                      '${item.progress!.current}/${item.progress!.total}',
                      style: TextStyle(
                        fontSize: 10,
                        color: Colors.blue.shade700,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  if (canUseOutputResult(item))
                    _cardAction(
                      theme,
                      Icons.check_circle,
                      onRevealOutput,
                      tooltip: t('查看输出', 'View output'),
                    ),
                  if (onSendOriginal != null)
                    _cardAction(
                      theme,
                      Icons.send,
                      onSendOriginal!,
                      tooltip: t('局域网发送原文件', 'Send original over LAN'),
                    ),
                  if (isFailed ||
                      status == QueueItemStatus.cancelled ||
                      item.isSuccessful ||
                      item.redoPending)
                    _cardAction(
                      theme,
                      Icons.refresh,
                      onRetry,
                      tooltip: item.isSuccessful || item.redoPending
                          ? t('按当前设置重新转换', 'Re-convert with current settings')
                          : t('重新尝试', 'Retry'),
                    ),
                  _cardAction(
                    theme,
                    Icons.info_outline,
                    onDetails,
                    tooltip: t('照片详情', 'Photo details'),
                  ),
                  _cardAction(
                    theme,
                    Icons.close,
                    onRemove,
                    tooltip: t('移出队列', 'Remove from queue'),
                  ),
                ],
              ),
            ),
            if (outputDescription != null)
              Padding(
                padding: const EdgeInsets.fromLTRB(8, 0, 8, 2),
                child: Row(
                  children: [
                    Expanded(
                      child: PhotoOutputSummary(
                        description: outputDescription,
                        compact: true,
                        showStatusIcon: false,
                      ),
                    ),
                    PhotoSettingsFade(
                      child: item.hasCustomPhotoSettings
                          ? Text(
                              t('自定义', 'Custom'),
                              style: TextStyle(
                                fontSize: 10,
                                color: theme.colorScheme.primary,
                                fontWeight: FontWeight.w700,
                              ),
                            )
                          : null,
                    ),
                  ],
                ),
              ),
            Padding(
              padding: const EdgeInsets.fromLTRB(8, 0, 8, 7),
              child: QueueOutputRow(
                item: item,
                target: outputTarget,
                plan: plan,
                onMotionModeChanged: onMotionModeChanged,
                onAppleLiveModeChanged: onAppleLiveModeChanged,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _cardAction(
    ThemeData theme,
    IconData icon,
    VoidCallback onTap, {
    String? tooltip,
  }) {
    final button = InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(12),
      child: Padding(
        padding: const EdgeInsets.all(4),
        child: Icon(icon, size: 14, color: theme.colorScheme.onSurfaceVariant),
      ),
    );
    return tooltip != null ? Tooltip(message: tooltip, child: button) : button;
  }
}

class _OverlayBadge extends StatelessWidget {
  final IconData icon;
  final String label;
  final Color color;

  const _OverlayBadge({
    required this.icon,
    required this.label,
    required this.color,
  });

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
      decoration: BoxDecoration(
        color: Colors.black.withAlpha(160),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 12, color: color),
          const SizedBox(width: 4),
          Text(
            label,
            style: TextStyle(
              fontSize: 10,
              color: color,
              fontWeight: FontWeight.w600,
            ),
          ),
        ],
      ),
    );
  }
}

// ============================================================================
// Resume checkpoint dialog (M6)
// ============================================================================

class _ResumeCheckpointDialog extends StatelessWidget {
  final Checkpoint checkpoint;

  const _ResumeCheckpointDialog({required this.checkpoint});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final completed = checkpoint.completedCount;
    final failed = checkpoint.failedCount;
    final pending = checkpoint.pendingCount;
    final total = checkpoint.items.length;
    final startedAt = checkpoint.header.startedAt;
    final timeStr =
        '${startedAt.month}/${startedAt.day} ${startedAt.hour.toString().padLeft(2, '0')}:${startedAt.minute.toString().padLeft(2, '0')}';

    return AlertDialog(
      title: Text(t('发现未完成的转换任务', 'Unfinished conversion found')),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            t(
              '上次转换开始于 $timeStr，共 $total 个文件：',
              'Last conversion started at $timeStr, $total files:',
            ),
            style: theme.textTheme.bodyMedium,
          ),
          const SizedBox(height: 12),
          Row(
            children: [
              _cpStat(t('已完成', 'Completed'), completed, Colors.green),
              const SizedBox(width: 12),
              _cpStat(
                t('失败', 'Failed'),
                failed,
                failed > 0 ? Colors.red : Colors.grey,
              ),
              const SizedBox(width: 12),
              _cpStat(t('待处理', 'Pending'), pending, Colors.orange),
            ],
          ),
          const SizedBox(height: 12),
          Text(
            t(
              '是否恢复并继续转换未完成的文件？',
              'Resume and continue converting unfinished files?',
            ),
            style: theme.textTheme.bodySmall?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(false),
          child: Text(t('放弃', 'Discard')),
        ),
        FilledButton.icon(
          icon: const Icon(Icons.play_arrow, size: 18),
          label: Text(t('恢复', 'Resume')),
          onPressed: () => Navigator.of(context).pop(true),
        ),
      ],
    );
  }

  Widget _cpStat(String label, int count, Color color) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      decoration: BoxDecoration(
        color: color.withAlpha(25),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Text(
        '$label $count',
        style: TextStyle(
          fontSize: 12,
          color: color,
          fontWeight: FontWeight.w600,
        ),
      ),
    );
  }
}
