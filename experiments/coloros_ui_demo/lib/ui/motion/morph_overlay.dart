import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';
import 'package:flutter/scheduler.dart';

import '../material/coloros_shaders.dart';
import '../material/frosted_surface.dart';
import '../primitives/smooth_shape.dart';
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
      .max(width / math.max(1.0, targetSize.width),
          height / math.max(1.0, targetSize.height))
      .clamp(0.01, 4.0);
}

/// 6-axis closed-form analytic spring morph controller supporting bidirectional
/// interruption while inheriting instantaneous velocity on every axis.
class SourceMorphController {
  SourceMorphController({
    required TickerProvider vsync,
    this.onSettled,
  }) {
    _ticker = vsync.createTicker(_onTick);
  }

  late final Ticker _ticker;
  final void Function(bool open)? onSettled;

  final ValueNotifier<SurfaceFrame?> frame = ValueNotifier<SurfaceFrame?>(null);

  List<AnalyticSpringAxis>? _axes;
  double _elapsedSec = 0.0;
  double _durationSec = 0.36;
  bool _targetOpen = false;
  Duration _lastTick = Duration.zero;

  bool get isRunning => _axes != null;
  bool get targetOpen => _targetOpen;
  bool get isVisible => frame.value != null;

  void snap(SurfaceFrame f) {
    _stop();
    frame.value = f;
  }

  void clear() {
    _stop();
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
    _durationSec = _computeDuration(_axes!);
    _elapsedSec = 0.0;
    _lastTick = Duration.zero;
    _ticker.start();
  }

  List<double> _currentVelocities() {
    final axes = _axes;
    if (axes == null) return List<double>.filled(6, 0.0);
    return axes.map((a) => a.velocityAt(_elapsedSec)).toList();
  }

  double _computeDuration(List<AnalyticSpringAxis> axes) {
    var worst = 0.0;
    const step = 0.002;
    for (var i = 0; i < axes.length; i++) {
      final axis = axes[i];
      final pt = i == 5 ? 0.002 : 0.5;
      final vt = i == 5 ? 0.02 : 12.0;
      var lastOut = 0.0;
      for (var t = 0.0; t <= 0.72; t += step) {
        if ((axis.positionAt(t) - axis.to).abs() > pt ||
            axis.velocityAt(t).abs() > vt) {
          lastOut = t;
        }
      }
      worst = math.max(worst, lastOut + step);
    }
    return worst.clamp(0.18, 0.72);
  }

  void _onTick(Duration elapsed) {
    final axes = _axes;
    if (axes == null) {
      _ticker.stop();
      return;
    }
    final dt = _lastTick == Duration.zero
        ? 1.0 / 60.0
        : (elapsed - _lastTick).inMicroseconds / 1e6;
    _lastTick = elapsed;
    _elapsedSec += dt.clamp(0.001, 0.05);

    if (_elapsedSec >= _durationSec) {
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

    final w = math.max(1.0, axes[2].positionAt(_elapsedSec));
    final h = math.max(1.0, axes[3].positionAt(_elapsedSec));
    final maxR = math.min(w, h) * 0.5;
    frame.value = SurfaceFrame(
      cx: axes[0].positionAt(_elapsedSec),
      cy: axes[1].positionAt(_elapsedSec),
      width: w,
      height: h,
      corner: axes[4].positionAt(_elapsedSec).clamp(0.0, maxR),
      open: axes[5].positionAt(_elapsedSec).clamp(0.0, 1.0),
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
class MorphOverlayHost extends StatelessWidget {
  const MorphOverlayHost({
    super.key,
    required this.controller,
    required this.targetRect,
    required this.isDark,
    required this.preset,
    required this.onDismiss,
    required this.onReopen,
    required this.child,
  });

  final SourceMorphController controller;
  final Rect targetRect;
  final bool isDark;
  final ColorOsGlassPreset preset;
  final VoidCallback onDismiss;
  final VoidCallback onReopen;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final spec = ColorOsGlassSpec.forPreset(preset, isDark);

    return ValueListenableBuilder<SurfaceFrame?>(
      valueListenable: controller.frame,
      builder: (context, f, cachedChild) {
        if (f == null) return const SizedBox.shrink();
        final r = f.rect;
        final isClosing = !controller.targetOpen;

        return Stack(
          fit: StackFit.expand,
          children: [
            // Window dim veil
            GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTapDown: (details) {
                if (isClosing && r.contains(details.localPosition)) {
                  onReopen();
                } else if (!isClosing) {
                  onDismiss();
                }
              },
              child: ColoredBox(
                color: spec.dimColor.withValues(
                  alpha: spec.dimColor.a * f.open,
                ),
              ),
            ),
            // Morphing frosted card
            Positioned.fromRect(
              rect: r,
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: () {
                  if (isClosing) onReopen();
                },
                child: Opacity(
                  opacity: f.surfaceAlpha,
                  child: FrostedSurface(
                    radius: f.corner,
                    isDark: isDark,
                    preset: preset,
                    shadowStrength: f.open,
                    rimAlpha: smoothStep(0.05, 0.35, f.open),
                    child: ClipPath(
                      clipper: SmoothRoundedClipper(radius: f.corner),
                      child: OverflowBox(
                        alignment: Alignment.center,
                        minWidth: targetRect.width,
                        maxWidth: targetRect.width,
                        minHeight: targetRect.height,
                        maxHeight: targetRect.height,
                        child: Opacity(
                          opacity: f.contentAlpha,
                          child: Transform.scale(
                            scale: f.contentScale(targetRect.size),
                            child: SizedBox(
                              width: targetRect.width,
                              height: targetRect.height,
                              child: cachedChild,
                            ),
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
      child: child,
    );
  }
}
