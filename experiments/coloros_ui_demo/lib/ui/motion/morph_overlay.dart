import 'dart:math' as math;

import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';

import '../material/coloros_shaders.dart';
import '../material/frosted_surface.dart';
import 'spring_physics.dart';

/// Frame geometry of a morphing container independent of content aspect ratio.
@immutable
class SurfaceFrame {
  const SurfaceFrame({
    required this.cx,
    required this.cy,
    required this.width,
    required this.height,
    required this.corner,
    required this.open,
  });

  factory SurfaceFrame.ofRect(Rect rect, double corner, double open) =>
      SurfaceFrame(
        cx: rect.center.dx,
        cy: rect.center.dy,
        width: rect.width,
        height: rect.height,
        corner: corner,
        open: open,
      );

  final double cx;
  final double cy;
  final double width;
  final double height;
  final double corner;
  final double open;

  Rect get rect => Rect.fromCenter(
    center: Offset(cx, cy),
    width: math.max(1.0, width),
    height: math.max(1.0, height),
  );

  double get contentAlpha => smoothStep(0.16, 0.46, open);
  double get surfaceAlpha => smoothStep(0.002, 0.11, open);
  double contentScale(Size targetSize) => math
      .max(
        width / math.max(1.0, targetSize.width),
        height / math.max(1.0, targetSize.height),
      )
      .clamp(0.01, 4.0);
}

/// 6-axis closed-form analytic spring morph controller supporting bidirectional
/// interruption while inheriting instantaneous velocity on every axis.
class SourceMorphController {
  SourceMorphController({required TickerProvider vsync, this.onSettled}) {
    _ticker = vsync.createTicker(_onTick);
  }

  late final Ticker _ticker;
  final void Function(bool open)? onSettled;

  final ValueNotifier<SurfaceFrame?> frame = ValueNotifier<SurfaceFrame?>(null);

  List<AnalyticSpringAxis>? _axes;
  double _elapsedSec = 0.0;

  bool _targetOpen = false;

  bool get isRunning => _axes != null;
  bool get targetOpen => _targetOpen;
  bool get isVisible => frame.value != null;

  void snap(SurfaceFrame f) {
    _stop();
    _targetOpen = f.open == 1;
    frame.value = f;
  }

  void clear() {
    _stop();
    _targetOpen = false;
    frame.value = null;
  }

  void animateTo(SurfaceFrame target, {required bool open}) {
    final current = frame.value ?? target;
    final vel = _currentVelocities();
    _stop();
    _targetOpen = open;

    final omegas = open
        ? const [19.2, 18.0, 18.8, 17.6, 18.4, 18.6]
        : const [20.4, 19.8, 17.8, 21.0, 19.8, 20.0];
    final zeta = open ? 0.88 : 1.0;

    final fromVals = [
      current.cx,
      current.cy,
      current.width,
      current.height,
      current.corner,
      current.open,
    ];
    final toVals = [
      target.cx,
      target.cy,
      target.width,
      target.height,
      target.corner,
      target.open,
    ];

    _axes = List<AnalyticSpringAxis>.generate(
      6,
      (i) => AnalyticSpringAxis(
        from: fromVals[i],
        to: toVals[i],
        initialVelocity: vel[i],
        zeta: zeta,
        omega: omegas[i],
      ),
    );
    _elapsedSec = 0.0;
    _ticker.start();
  }

  List<double> _currentVelocities() {
    final axes = _axes;
    if (axes == null) return List<double>.filled(6, 0.0);
    return axes.map((a) => a.velocityAt(_elapsedSec)).toList();
  }

  void _onTick(Duration elapsed) {
    final axes = _axes!;
    _elapsedSec = elapsed.inMicroseconds / 1e6;
    if (_elapsedSec == 0) return;

    final values = [for (final axis in axes) axis.positionAt(_elapsedSec)];
    var settled = true;
    for (var i = 0; i < axes.length; i++) {
      final positionTolerance = i == 5 ? 0.002 : 0.5;
      final velocityTolerance = i == 5 ? 0.02 : 12.0;
      if ((values[i] - axes[i].to).abs() > positionTolerance ||
          axes[i].velocityAt(_elapsedSec).abs() > velocityTolerance) {
        settled = false;
        break;
      }
    }
    if (settled) {
      final finalFrame = SurfaceFrame(
        cx: axes[0].to,
        cy: axes[1].to,
        width: axes[2].to,
        height: axes[3].to,
        corner: axes[4].to,
        open: axes[5].to.clamp(0.0, 1.0),
      );
      final wasOpen = _targetOpen;
      _stop();
      frame.value = wasOpen ? finalFrame : null;
      onSettled?.call(wasOpen);
      return;
    }

    final w = math.max(1.0, values[2]);
    final h = math.max(1.0, values[3]);
    final maxR = math.min(w, h) * 0.5;
    frame.value = SurfaceFrame(
      cx: values[0],
      cy: values[1],
      width: w,
      height: h,
      corner: values[4].clamp(0.0, maxR),
      open: values[5].clamp(0.0, 1.0),
    );
  }

  void _stop() {
    if (_ticker.isActive) _ticker.stop();
    _axes = null;
  }

  void dispose() {
    _stop();
    _ticker.dispose();
    frame.dispose();
  }
}

/// Overlay layer rendering a dim scrim + morphing [FrostedSurface] driven by
/// [SourceMorphController]. Tapping the scrim closes; tapping the shrinking
/// card mid-close reverses immediately back into open state.
class MorphOverlayHost extends StatefulWidget {
  const MorphOverlayHost({
    super.key,
    required this.controller,
    required this.target,
    required this.isDark,
    required this.preset,
    required this.onDismiss,
    required this.child,
  });

  final SourceMorphController controller;
  final SurfaceFrame target;
  final bool isDark;
  final ColorOsGlassPreset preset;
  final VoidCallback onDismiss;
  final Widget child;

  @override
  State<MorphOverlayHost> createState() => _MorphOverlayHostState();
}

class _MorphOverlayHostState extends State<MorphOverlayHost> {
  @override
  void didUpdateWidget(MorphOverlayHost oldWidget) {
    super.didUpdateWidget(oldWidget);
    final controller = widget.controller;
    if (controller.targetOpen && oldWidget.target.rect != widget.target.rect) {
      // Track window resizes and safe-area changes, including during a morph.
      if (controller.isRunning) {
        controller.animateTo(widget.target, open: true);
      } else {
        controller.snap(widget.target);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final spec = ColorOsGlassSpec.forPreset(widget.preset, widget.isDark);
    final controller = widget.controller;
    final targetSize = widget.target.rect.size;
    return ValueListenableBuilder<SurfaceFrame?>(
      valueListenable: controller.frame,
      builder: (context, f, cachedChild) {
        if (f == null) return const SizedBox.shrink();
        final isClosing = !controller.targetOpen;
        return Stack(
          fit: StackFit.expand,
          children: [
            GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: isClosing ? null : widget.onDismiss,
              child: ColoredBox(
                color: spec.dimColor.withValues(
                  alpha: spec.dimColor.a * f.open,
                ),
              ),
            ),
            Positioned.fromRect(
              rect: f.rect,
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: isClosing
                    ? () => controller.animateTo(widget.target, open: true)
                    : null,
                child: IgnorePointer(
                  ignoring: isClosing,
                  child: Opacity(
                    opacity: f.surfaceAlpha,
                    child: FrostedSurface(
                      radius: f.corner,
                      isDark: widget.isDark,
                      preset: widget.preset,
                      shadowStrength: f.open,
                      rimAlpha: smoothStep(0.05, 0.35, f.open),
                      child: OverflowBox(
                        minWidth: targetSize.width,
                        maxWidth: targetSize.width,
                        minHeight: targetSize.height,
                        maxHeight: targetSize.height,
                        child: Opacity(
                          opacity: f.contentAlpha,
                          child: Transform.scale(
                            scale: f.contentScale(targetSize),
                            child: cachedChild,
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ],
        );
      },
      child: RepaintBoundary(child: widget.child),
    );
  }
}
