import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';

import 'queue_photo_thumbnail.dart';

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
    bool cardShowsConverted = false,
    bool hideEndpoints = true,
  }) {
    this.itemId = itemId;
    this.origin = origin;
    this.sourceCardKey = sourceCardKey;
    this.sourceImageKey = sourceImageKey;
    this.inputPath = inputPath;
    this.outputPath = outputPath;
    this.cardShowsConverted = cardShowsConverted;
    final hide = hideEndpoints && origin.hasOrigin;
    hideSourceImage = hide;
    hidePreviewImage = hide;
    flightActive = hide;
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

PhotoDetailsOrigin capturePhotoDetailsOrigin({
  required BuildContext overlayContext,
  required GlobalKey cardKey,
  required GlobalKey imageKey,
  required String inputPath,
  String? outputPath,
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
      !rectVisibleIn(cardRect, overlay.size) ||
      !rectVisibleIn(imageRect, overlay.size)) {
    return const PhotoDetailsOrigin();
  }
  final takeoffPath = QueuePhotoThumbnail.visiblePath(
    inputPath: inputPath,
    outputPath: outputPath,
    isConverted: cardShowsConverted,
    showOutput: true,
  );
  final takeoffBytes = QueuePhotoThumbnail.cache[takeoffPath];
  final landingBytes = QueuePhotoThumbnail.cache[inputPath];
  return PhotoDetailsOrigin(
    cardRect: cardRect,
    imageRect: imageRect,
    takeoffBytes: takeoffBytes,
    landingBytes: landingBytes,
    imagesDiffer: takeoffPath != inputPath,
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

  @override
  void initState() {
    super.initState();
    widget.animation.addListener(_onTick);
    widget.animation.addStatusListener(_onStatus);
    _onStatus(widget.animation.status);
    WidgetsBinding.instance.addPostFrameCallback((_) => _measureDest());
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
    final cardRect = measureOverlayRect(cardKey, overlay);
    final imageRect = measureOverlayRect(imageKey, overlay);
    if (cardRect == null ||
        imageRect == null ||
        !rectVisibleIn(cardRect, overlay.size) ||
        !rectVisibleIn(imageRect, overlay.size)) {
      widget.flight.origin = const PhotoDetailsOrigin();
      return;
    }
    widget.flight.origin = PhotoDetailsOrigin(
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
    final preview = measureOverlayRect(widget.flight.previewKey, overlay);
    final sizeChanged =
        _lastOverlaySize != null && _lastOverlaySize != overlay.size;
    _lastOverlaySize = overlay.size;
    if (panel != _destPanel || preview != _destPreview) {
      setState(() {
        _destPanel = panel;
        _destPreview = preview;
      });
    }
    if (sizeChanged &&
        widget.animation.status == AnimationStatus.forward &&
        widget.animation.value > 0 &&
        widget.animation.value < 1) {
      widget.flight.setFlightActive(false);
    }
  }

  @override
  Widget build(BuildContext context) {
    WidgetsBinding.instance.addPostFrameCallback((_) => _measureDest());
    final theme = Theme.of(context);
    final reduceMotion =
        widget.reduceMotion || MediaQuery.disableAnimationsOf(context);
    final raw = widget.animation.value;
    final opening =
        widget.animation.status != AnimationStatus.reverse &&
        widget.animation.status != AnimationStatus.dismissed;
    final curve = opening ? Curves.easeOutCubic : Curves.easeInCubic;
    final t = reduceMotion ? 1.0 : curve.transform(raw);
    if (widget.animation.status == AnimationStatus.reverse) {
      _remeasureSource();
    }
    final origin = widget.flight.origin;
    final overlaySize = MediaQuery.sizeOf(context);
    final destPanel =
        _destPanel ??
        Rect.fromLTWH(
          0,
          overlaySize.height * 0.08,
          overlaySize.width,
          overlaySize.height * 0.92,
        );
    final destPreview = _destPreview ?? destPanel;
    final hasOrigin = origin.hasOrigin && !reduceMotion;
    final panelRect = hasOrigin
        ? Rect.lerp(origin.cardRect, destPanel, t)!
        : destPanel;
    final photoT = hasOrigin ? t : 1.0;
    final photoRect = hasOrigin
        ? Rect.lerp(origin.imageRect, destPreview, photoT)!
        : destPreview;
    final radius = ui.lerpDouble(12, 24, t)!;
    final photoRadius = ui.lerpDouble(12, 16, t)!;
    final scrimOpacity = reduceMotion ? 0.54 : (0.54 * t);
    final contentOpacity = reduceMotion
        ? 1.0
        : t < 0.35
        ? 0.0
        : ((t - 0.35) / 0.65).clamp(0.0, 1.0);
    final chromeOpacity = hasOrigin ? 1.0 : t;
    final closing = widget.animation.status == AnimationStatus.reverse;
    final controlOpacity = closing
        ? (reduceMotion ? 1.0 : (t / 0.35).clamp(0.0, 1.0))
        : contentOpacity;
    final flying =
        !reduceMotion &&
        hasOrigin &&
        raw < 1 &&
        widget.animation.status != AnimationStatus.dismissed;
    final crossfade = origin.imagesDiffer
        ? (closing ? 0.0 : ((t - 0.75) / 0.25).clamp(0.0, 1.0))
        : 0.0;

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
                decoration: BoxDecoration(
                  color: theme.colorScheme.surface,
                  borderRadius: BorderRadius.circular(radius),
                  boxShadow: [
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
        Opacity(
          opacity: hasOrigin ? contentOpacity : t,
          child: _ControlFade(opacity: controlOpacity, child: widget.child),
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
                  ),
                ),
              ),
            ),
          ),
      ],
    );
  }
}

class _ControlFade extends StatelessWidget {
  final double opacity;
  final Widget child;

  const _ControlFade({required this.opacity, required this.child});

  @override
  Widget build(BuildContext context) {
    return Opacity(opacity: opacity.clamp(0.0, 1.0), child: child);
  }
}

class _FlightPhoto extends StatelessWidget {
  final Uint8List? takeoffBytes;
  final Uint8List? landingBytes;
  final double crossfade;

  const _FlightPhoto({
    required this.takeoffBytes,
    required this.landingBytes,
    required this.crossfade,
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
      return Image.memory(
        bytes,
        fit: BoxFit.cover,
        width: double.infinity,
        height: double.infinity,
        gaplessPlayback: true,
      );
    }

    final base = imageFor(takeoffBytes ?? landingBytes);
    if (crossfade <= 0 ||
        landingBytes == null ||
        takeoffBytes == landingBytes) {
      return base;
    }
    return Stack(
      fit: StackFit.expand,
      children: [
        base,
        Opacity(opacity: crossfade, child: imageFor(landingBytes)),
      ],
    );
  }
}

class QueueCardPressFeedback extends StatefulWidget {
  final Widget child;
  final bool narrow;

  const QueueCardPressFeedback({
    super.key,
    required this.child,
    required this.narrow,
  });

  @override
  State<QueueCardPressFeedback> createState() => _QueueCardPressFeedbackState();
}

class _QueueCardPressFeedbackState extends State<QueueCardPressFeedback>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller;

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(
      vsync: this,
      duration: Duration(milliseconds: widget.narrow ? 80 : 70),
    );
  }

  @override
  void didUpdateWidget(QueueCardPressFeedback oldWidget) {
    super.didUpdateWidget(oldWidget);
    _controller.duration = Duration(milliseconds: widget.narrow ? 80 : 70);
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _press() {
    if (MediaQuery.disableAnimationsOf(context)) return;
    _controller.forward();
  }

  void _release() {
    _controller.reverse();
  }

  @override
  Widget build(BuildContext context) {
    final target = widget.narrow ? 0.985 : 0.99;
    return Listener(
      onPointerDown: (_) => _press(),
      onPointerUp: (_) => _release(),
      onPointerCancel: (_) => _release(),
      child: AnimatedBuilder(
        animation: _controller,
        builder: (context, child) {
          final scale = ui.lerpDouble(1, target, _controller.value)!;
          return Transform.scale(scale: scale, child: child);
        },
        child: widget.child,
      ),
    );
  }
}
