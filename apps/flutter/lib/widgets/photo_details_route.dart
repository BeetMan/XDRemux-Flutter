import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';

import '../ui/motion/reduce_motion.dart';
import '../ui/primitives/smooth_rounded_border.dart';
import 'queue_photo_thumbnail.dart';

const photoDetailsFullscreenBreakpoint = 640.0;

bool photoDetailsUseFullScreen(Size viewport) =>
    viewport.width < photoDetailsFullscreenBreakpoint || viewport.height < 500;

const photoDetailsFlightKey = Key('photo-details-flight');
const photoDetailsScrimKey = Key('photo-details-scrim');
const photoDetailsPreviewFrameKey = Key('photo-details-preview-frame');

Key photoDetailsCardKey(String itemId) => Key('photo-details-card-$itemId');
Key photoDetailsCardImageKey(String itemId) =>
    Key('photo-details-card-image-$itemId');

class PhotoDetailsOrigin {
  final Rect? cardRect;
  final Rect? imageRect;
  final Uint8List? takeoffBytes;
  final Uint8List? landingBytes;
  final bool imagesDiffer;

  const PhotoDetailsOrigin({
    this.cardRect,
    this.imageRect,
    this.takeoffBytes,
    this.landingBytes,
    this.imagesDiffer = false,
  });

  bool get hasOrigin =>
      cardRect != null &&
      imageRect != null &&
      cardRect!.width > 1 &&
      cardRect!.height > 1 &&
      imageRect!.width > 1 &&
      imageRect!.height > 1;
}

class PhotoDetailsFlightController extends ChangeNotifier {
  String? itemId;
  PhotoDetailsOrigin origin = const PhotoDetailsOrigin();
  GlobalKey? sourceCardKey;
  GlobalKey? sourceImageKey;
  String? inputPath;
  String? outputPath;
  String? previewPath;
  bool cardShowsConverted = false;
  final GlobalKey surfaceKey = GlobalKey(debugLabel: 'photo-details-surface');
  final GlobalKey previewKey = GlobalKey(debugLabel: 'photo-details-preview');
  bool hideSourceImage = false;
  bool hidePreviewImage = false;
  bool flightActive = false;

  void begin(
    String itemId,
    PhotoDetailsOrigin origin, {
    GlobalKey? sourceCardKey,
    GlobalKey? sourceImageKey,
    String? inputPath,
    String? outputPath,
    String? previewPath,
    bool cardShowsConverted = false,
    bool hideEndpoints = true,
  }) {
    this.itemId = itemId;
    this.origin = origin;
    this.sourceCardKey = sourceCardKey;
    this.sourceImageKey = sourceImageKey;
    this.inputPath = inputPath;
    this.outputPath = outputPath;
    this.previewPath = previewPath;
    this.cardShowsConverted = cardShowsConverted;
    final hide = hideEndpoints && origin.hasOrigin;
    hideSourceImage = hide;
    hidePreviewImage = false;
    flightActive = hide;
    notifyListeners();
  }

  void hidePreviewForFlight() {
    if (hidePreviewImage) return;
    hidePreviewImage = true;
    notifyListeners();
  }

  void setFlightActive(bool active) {
    if (flightActive == active &&
        hideSourceImage == active &&
        hidePreviewImage == active) {
      return;
    }
    flightActive = active;
    hideSourceImage = active;
    hidePreviewImage = active;
    notifyListeners();
  }

  void end() {
    itemId = null;
    origin = const PhotoDetailsOrigin();
    sourceCardKey = null;
    sourceImageKey = null;
    inputPath = null;
    outputPath = null;
    previewPath = null;
    cardShowsConverted = false;
    hideSourceImage = false;
    hidePreviewImage = false;
    flightActive = false;
    notifyListeners();
  }
}

class PhotoDetailsFlightScope
    extends InheritedNotifier<PhotoDetailsFlightController> {
  const PhotoDetailsFlightScope({
    super.key,
    required PhotoDetailsFlightController controller,
    required super.child,
  }) : super(notifier: controller);

  static PhotoDetailsFlightController? maybeOf(BuildContext context) {
    return context
        .dependOnInheritedWidgetOfExactType<PhotoDetailsFlightScope>()
        ?.notifier;
  }
}

Rect? measureOverlayRect(GlobalKey key, RenderBox overlay) {
  final context = key.currentContext;
  if (context == null) return null;
  final box = context.findRenderObject() as RenderBox?;
  if (box == null || !box.hasSize || !box.attached) return null;
  final topLeft = box.localToGlobal(Offset.zero, ancestor: overlay);
  return topLeft & box.size;
}

bool rectVisibleIn(Rect rect, Size overlaySize) {
  final view = Offset.zero & overlaySize;
  return rect.overlaps(view) && rect.width > 1 && rect.height > 1;
}

bool widgetVisibleInScrollViewport(GlobalKey key, RenderBox overlay) {
  final context = key.currentContext;
  if (context == null) return false;
  final box = context.findRenderObject() as RenderBox?;
  if (box == null || !box.hasSize || !box.attached) return false;
  final rect = measureOverlayRect(key, overlay);
  if (rect == null || !rectVisibleIn(rect, overlay.size)) return false;
  final scrollable = Scrollable.maybeOf(context);
  if (scrollable == null) return true;
  final viewport = scrollable.context.findRenderObject() as RenderBox?;
  if (viewport == null || !viewport.hasSize) return true;
  final local = box.localToGlobal(Offset.zero, ancestor: viewport);
  return (local & box.size).overlaps(Offset.zero & viewport.size);
}

QueuePhotoThumbnailState? thumbnailStateOf(GlobalKey? key) {
  final state = key?.currentState;
  return state is QueuePhotoThumbnailState ? state : null;
}

PhotoDetailsOrigin capturePhotoDetailsOrigin({
  required BuildContext overlayContext,
  required GlobalKey cardKey,
  required GlobalKey imageKey,
  required String inputPath,
  String? outputPath,
  String? previewPath,
  required bool cardShowsConverted,
}) {
  final overlay =
      Overlay.of(overlayContext).context.findRenderObject() as RenderBox?;
  if (overlay == null || !overlay.hasSize) {
    return const PhotoDetailsOrigin();
  }
  final cardRect = measureOverlayRect(cardKey, overlay);
  final imageRect = measureOverlayRect(imageKey, overlay);
  if (cardRect == null ||
      imageRect == null ||
      !widgetVisibleInScrollViewport(cardKey, overlay) ||
      !widgetVisibleInScrollViewport(imageKey, overlay)) {
    return const PhotoDetailsOrigin();
  }
  final thumb = thumbnailStateOf(imageKey);
  final takeoffPath =
      thumb?.displayPath ??
      QueuePhotoThumbnail.visiblePath(
        inputPath: inputPath,
        outputPath: outputPath,
        isConverted: cardShowsConverted,
        showOutput: thumb?.showingOutput ?? true,
      );
  final takeoffBytes =
      thumb?.visibleBytes ?? QueuePhotoThumbnail.cache[takeoffPath];
  final landingPath = previewPath ?? inputPath;
  final landingBytes = QueuePhotoThumbnail.cache[landingPath];
  return PhotoDetailsOrigin(
    cardRect: cardRect,
    imageRect: imageRect,
    takeoffBytes: takeoffBytes,
    landingBytes: landingBytes,
    imagesDiffer: takeoffPath != landingPath,
  );
}

Duration photoDetailsOpenDuration({
  required bool narrow,
  required bool hasOrigin,
  required bool reduceMotion,
}) {
  if (reduceMotion) return Duration.zero;
  if (!hasOrigin) {
    return Duration(milliseconds: narrow ? 150 : 120);
  }
  return Duration(milliseconds: narrow ? 300 : 240);
}

Duration photoDetailsCloseDuration({
  required bool narrow,
  required bool hasOrigin,
  required bool reduceMotion,
}) {
  if (reduceMotion) return Duration.zero;
  if (!hasOrigin) {
    return Duration(milliseconds: narrow ? 150 : 120);
  }
  return Duration(milliseconds: narrow ? 240 : 190);
}

class PhotoDetailsRoute extends PopupRoute<void> {
  PhotoDetailsRoute({
    required this.flight,
    required this.pageBuilder,
    required this.narrow,
    required this.reduceMotion,
  });

  final PhotoDetailsFlightController flight;
  final WidgetBuilder pageBuilder;
  final bool narrow;
  final bool reduceMotion;

  @override
  bool get opaque => false;

  @override
  bool get barrierDismissible => false;

  @override
  Color get barrierColor => Colors.transparent;

  @override
  String get barrierLabel => 'Photo details';

  @override
  bool get maintainState => true;

  @override
  Duration get transitionDuration => photoDetailsOpenDuration(
    narrow: narrow,
    hasOrigin: flight.origin.hasOrigin,
    reduceMotion: reduceMotion,
  );

  @override
  Duration get reverseTransitionDuration => photoDetailsCloseDuration(
    narrow: narrow,
    hasOrigin: flight.origin.hasOrigin,
    reduceMotion: reduceMotion,
  );

  @override
  Widget buildPage(
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
  ) {
    return pageBuilder(context);
  }

  @override
  Widget buildTransitions(
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
    Widget child,
  ) {
    return PhotoDetailsTransition(
      animation: animation,
      flight: flight,
      reduceMotion: reduceMotion,
      child: child,
    );
  }
}

class PhotoDetailsTransition extends StatefulWidget {
  final Animation<double> animation;
  final PhotoDetailsFlightController flight;
  final bool reduceMotion;
  final Widget child;

  const PhotoDetailsTransition({
    super.key,
    required this.animation,
    required this.flight,
    required this.reduceMotion,
    required this.child,
  });

  @override
  State<PhotoDetailsTransition> createState() => _PhotoDetailsTransitionState();
}

class _PhotoDetailsTransitionState extends State<PhotoDetailsTransition> {
  Rect? _destPanel;
  Rect? _destPreview;
  Size? _lastOverlaySize;
  bool _previewVisible = false;
  bool _previewMeasured = false;
  bool _settledAfterResize = false;

  @override
  void initState() {
    super.initState();
    widget.animation.addListener(_onTick);
    widget.animation.addStatusListener(_onStatus);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _onStatus(widget.animation.status);
      _measureDest();
    });
  }

  @override
  void didUpdateWidget(PhotoDetailsTransition oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.animation != widget.animation) {
      oldWidget.animation.removeListener(_onTick);
      oldWidget.animation.removeStatusListener(_onStatus);
      widget.animation.addListener(_onTick);
      widget.animation.addStatusListener(_onStatus);
    }
  }

  @override
  void dispose() {
    widget.animation.removeListener(_onTick);
    widget.animation.removeStatusListener(_onStatus);
    super.dispose();
  }

  void _onTick() {
    if (mounted) setState(() {});
  }

  void _onStatus(AnimationStatus status) {
    if (widget.reduceMotion) {
      widget.flight.setFlightActive(false);
      if (status == AnimationStatus.dismissed) {
        widget.flight.end();
      }
      return;
    }
    final flying =
        status == AnimationStatus.forward || status == AnimationStatus.reverse;
    if (status == AnimationStatus.reverse) {
      _remeasureSource();
    }
    widget.flight.setFlightActive(flying && widget.flight.origin.hasOrigin);
    if (status == AnimationStatus.completed) {
      widget.flight.setFlightActive(false);
    }
    if (status == AnimationStatus.dismissed) {
      widget.flight.end();
    }
  }

  void _remeasureSource() {
    final cardKey = widget.flight.sourceCardKey;
    final imageKey = widget.flight.sourceImageKey;
    final inputPath = widget.flight.inputPath;
    if (cardKey == null || imageKey == null || inputPath == null) return;
    final overlay =
        Overlay.of(context).context.findRenderObject() as RenderBox?;
    if (overlay == null || !overlay.hasSize) {
      widget.flight.origin = const PhotoDetailsOrigin();
      return;
    }
    if (!widgetVisibleInScrollViewport(cardKey, overlay) ||
        !widgetVisibleInScrollViewport(imageKey, overlay)) {
      widget.flight.origin = const PhotoDetailsOrigin();
      return;
    }
    final cardRect = measureOverlayRect(cardKey, overlay);
    final imageRect = measureOverlayRect(imageKey, overlay);
    if (cardRect == null || imageRect == null) {
      widget.flight.origin = const PhotoDetailsOrigin();
      return;
    }
    final recaptured = capturePhotoDetailsOrigin(
      overlayContext: context,
      cardKey: cardKey,
      imageKey: imageKey,
      inputPath: inputPath,
      outputPath: widget.flight.outputPath,
      previewPath: widget.flight.previewPath,
      cardShowsConverted: widget.flight.cardShowsConverted,
    );
    widget.flight.origin = recaptured.hasOrigin
        ? recaptured
        : PhotoDetailsOrigin(
            cardRect: cardRect,
            imageRect: imageRect,
            takeoffBytes: widget.flight.origin.takeoffBytes,
            landingBytes: widget.flight.origin.landingBytes,
            imagesDiffer: widget.flight.origin.imagesDiffer,
          );
  }

  void _measureDest() {
    if (!mounted) return;
    final overlay =
        Overlay.of(context).context.findRenderObject() as RenderBox?;
    if (overlay == null || !overlay.hasSize) return;
    final panel = measureOverlayRect(widget.flight.surfaceKey, overlay);
    final previewVisible = widgetVisibleInScrollViewport(
      widget.flight.previewKey,
      overlay,
    );
    final preview = previewVisible
        ? measureOverlayRect(widget.flight.previewKey, overlay)
        : null;
    final sizeChanged =
        _lastOverlaySize != null && _lastOverlaySize != overlay.size;
    _lastOverlaySize = overlay.size;
    if (panel != _destPanel ||
        preview != _destPreview ||
        previewVisible != _previewVisible ||
        !_previewMeasured) {
      setState(() {
        _destPanel = panel;
        _destPreview = preview;
        _previewVisible = previewVisible;
        _previewMeasured = true;
      });
    }
    if (sizeChanged &&
        widget.animation.value > 0 &&
        widget.animation.value < 1) {
      _settledAfterResize = true;
      widget.flight.setFlightActive(false);
    } else if (previewVisible &&
        widget.flight.origin.hasOrigin &&
        widget.animation.value < 1 &&
        widget.animation.status != AnimationStatus.dismissed &&
        !_settledAfterResize &&
        !widget.reduceMotion) {
      widget.flight.hidePreviewForFlight();
    }
  }

  @override
  Widget build(BuildContext context) {
    WidgetsBinding.instance.addPostFrameCallback((_) => _measureDest());
    final theme = Theme.of(context);
    final reduceMotion = widget.reduceMotion || reduceMotionOf(context);
    final raw = widget.animation.value;
    // Keep one progress-to-geometry mapping so a reverse starts from the
    // current rectangle instead of jumping to a different curve sample.
    final t = reduceMotion ? 1.0 : Curves.easeOutCubic.transform(raw);
    final origin = widget.flight.origin;
    final overlaySize = MediaQuery.sizeOf(context);
    final destPanel = _destPanel ?? Offset.zero & overlaySize;
    final destPreview = _destPreview ?? (!_previewMeasured ? destPanel : null);
    final hasOrigin =
        origin.hasOrigin &&
        destPreview != null &&
        (!_previewMeasured || _previewVisible) &&
        !reduceMotion &&
        !_settledAfterResize;
    if (!hasOrigin &&
        widget.flight.flightActive &&
        widget.animation.status != AnimationStatus.dismissed) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        widget.flight.setFlightActive(false);
      });
    }
    if (widget.animation.status == AnimationStatus.reverse) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _remeasureSource();
      });
    }
    final panelRect = hasOrigin
        ? Rect.lerp(origin.cardRect, destPanel, t)!
        : destPanel;
    final photoRect = hasOrigin
        ? Rect.lerp(origin.imageRect, destPreview, t)!
        : destPreview;
    const card = SmoothRoundedBorder.card();
    final panelShape = photoDetailsUseFullScreen(overlaySize)
        ? ShapeBorder.lerp(card, const RoundedSuperellipseBorder(), t)!
        : card;
    final photoRadius = ui.lerpDouble(12, 16, t)!;
    final scrimOpacity = reduceMotion ? 0.54 : (0.54 * t);
    final chromeOpacity = hasOrigin ? 1.0 : t;
    final detailsOpacity = hasOrigin ? ((t - 0.35) / 0.65).clamp(0.0, 1.0) : t;
    final flying =
        !reduceMotion &&
        !_settledAfterResize &&
        hasOrigin &&
        photoRect != null &&
        raw < 1 &&
        widget.animation.status != AnimationStatus.dismissed;
    final detailsInteractive =
        reduceMotion ||
        widget.animation.status == AnimationStatus.completed ||
        raw >= 0.999;
    final crossfade = origin.imagesDiffer ? t.clamp(0.0, 1.0) : 0.0;

    return Stack(
      fit: StackFit.expand,
      children: [
        Positioned.fill(
          child: IgnorePointer(
            child: ColoredBox(
              key: photoDetailsScrimKey,
              color: theme.colorScheme.scrim.withValues(alpha: scrimOpacity),
            ),
          ),
        ),
        Positioned.fromRect(
          rect: panelRect,
          child: IgnorePointer(
            child: Opacity(
              opacity: chromeOpacity,
              child: DecoratedBox(
                decoration: ShapeDecoration(
                  color: Color.lerp(
                    theme.colorScheme.surface,
                    theme.scaffoldBackgroundColor,
                    t,
                  ),
                  shape: panelShape,
                  shadows: [
                    BoxShadow(
                      color: Colors.black.withValues(alpha: 0.28 * t),
                      blurRadius: 24,
                      offset: const Offset(0, 8),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
        IgnorePointer(
          ignoring: !detailsInteractive,
          child: Opacity(opacity: detailsOpacity, child: widget.child),
        ),
        if (flying)
          Positioned.fromRect(
            rect: photoRect,
            child: IgnorePointer(
              child: ExcludeSemantics(
                child: ClipRRect(
                  key: photoDetailsFlightKey,
                  borderRadius: BorderRadius.circular(photoRadius),
                  child: _FlightPhoto(
                    takeoffBytes: origin.takeoffBytes,
                    landingBytes: origin.landingBytes,
                    crossfade: crossfade,
                    progress: t,
                  ),
                ),
              ),
            ),
          ),
      ],
    );
  }
}

class _FlightPhoto extends StatelessWidget {
  final Uint8List? takeoffBytes;
  final Uint8List? landingBytes;
  final double crossfade;
  final double progress;

  const _FlightPhoto({
    required this.takeoffBytes,
    required this.landingBytes,
    required this.crossfade,
    required this.progress,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    Widget imageFor(Uint8List? bytes) {
      if (bytes == null) {
        return ColoredBox(
          color: theme.colorScheme.surfaceContainerHighest,
          child: const Center(
            child: Icon(Icons.photo, size: 32, color: Colors.grey),
          ),
        );
      }
      return ColoredBox(
        color: theme.colorScheme.surfaceContainerHighest,
        child: Flow(
          delegate: _FitFlightPhoto(progress),
          clipBehavior: Clip.none,
          children: [Image.memory(bytes, gaplessPlayback: true)],
        ),
      );
    }

    final cardBytes = takeoffBytes ?? landingBytes;
    final previewBytes = landingBytes ?? takeoffBytes;
    if (crossfade <= 0 || cardBytes == previewBytes) {
      return imageFor(cardBytes);
    }
    if (crossfade >= 1) {
      return imageFor(previewBytes);
    }
    return Stack(
      fit: StackFit.expand,
      children: [
        imageFor(cardBytes),
        Opacity(opacity: crossfade, child: imageFor(previewBytes)),
      ],
    );
  }
}

/// Interpolate the crop from the square library thumbnail to the full frame.
/// The image keeps its natural aspect ratio throughout the flight.
class _FitFlightPhoto extends FlowDelegate {
  const _FitFlightPhoto(this.progress);

  final double progress;

  @override
  BoxConstraints getConstraintsForChild(int i, BoxConstraints constraints) =>
      const BoxConstraints();

  @override
  void paintChildren(FlowPaintingContext context) {
    final photo = context.getChildSize(0);
    if (photo == null || photo.isEmpty) return;
    final frame = context.size;
    final cover = applyBoxFit(BoxFit.cover, photo, frame);
    final contain = applyBoxFit(BoxFit.contain, photo, frame);
    final scale = ui.lerpDouble(
      cover.destination.width / cover.source.width,
      contain.destination.width / contain.source.width,
      progress,
    )!;
    final offset =
        frame.center(Offset.zero) - photo.center(Offset.zero) * scale;
    context.paintChild(
      0,
      transform: Matrix4.diagonal3Values(scale, scale, 1)
        ..setTranslationRaw(offset.dx, offset.dy, 0),
    );
  }

  @override
  bool shouldRepaint(_FitFlightPhoto oldDelegate) =>
      progress != oldDelegate.progress;
}
