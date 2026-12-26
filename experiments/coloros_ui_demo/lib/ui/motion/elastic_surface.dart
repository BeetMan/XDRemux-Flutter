import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/scheduler.dart';

import 'spring_physics.dart';

@immutable
class ElasticPose {
  const ElasticPose({
    this.tx = 0.0,
    this.ty = 0.0,
    this.sx = 1.0,
    this.sy = 1.0,
  });

  final double tx;
  final double ty;
  final double sx;
  final double sy;

  static const ElasticPose rest = ElasticPose();
}

/// ColorOS 17 elastic surface driven by a [Ticker] + [ValueNotifier]
/// (zero `setState` calls during 120–144 Hz motion).
///
/// - Clean tap fires [onTap] with snappy press scale (`0.93`).
/// - Dragging past touch slop applies 2D asymptotic rubber-band translation and
///   area-conserving stretch/squeeze (`sx * sy == 1`), then jelly rebounds on
///   release (`omega=14.96, zeta=0.42`).
class ElasticSurface extends StatefulWidget {
  const ElasticSurface({
    super.key,
    required this.child,
    this.onTap,
    this.onLongPress,
    this.pressScale = 0.93,
    this.enableDragDeform = true,
    this.semanticLabel,
  });

  final Widget child;
  final VoidCallback? onTap;
  final VoidCallback? onLongPress;
  final double pressScale;
  final bool enableDragDeform;
  final String? semanticLabel;

  @override
  State<ElasticSurface> createState() => _ElasticSurfaceState();
}

class _ElasticSurfaceState extends State<ElasticSurface>
    with SingleTickerProviderStateMixin {
  late final Ticker _ticker;
  final ValueNotifier<ElasticPose> _pose = ValueNotifier<ElasticPose>(
    ElasticPose.rest,
  );

  final DampedSpring _press = DampedSpring(
    initial: 1.0,
    target: 1.0,
    omega: 36.0,
    zeta: 0.78,
    posEps: 0.0008,
    velEps: 0.015,
  );
  final DampedSpring _tx = DampedSpring(
    initial: 0.0,
    target: 0.0,
    omega: CouiTouchMotionPhysics.dragOmega,
    zeta: CouiTouchMotionPhysics.dragZeta,
  );
  final DampedSpring _ty = DampedSpring(
    initial: 0.0,
    target: 0.0,
    omega: CouiTouchMotionPhysics.dragOmega,
    zeta: CouiTouchMotionPhysics.dragZeta,
  );
  final DampedSpring _sx = DampedSpring(
    initial: 1.0,
    target: 1.0,
    omega: CouiTouchMotionPhysics.dragOmega,
    zeta: CouiTouchMotionPhysics.dragZeta,
    posEps: 0.0008,
    velEps: 0.015,
  );
  final DampedSpring _sy = DampedSpring(
    initial: 1.0,
    target: 1.0,
    omega: CouiTouchMotionPhysics.dragOmega,
    zeta: CouiTouchMotionPhysics.dragZeta,
    posEps: 0.0008,
    velEps: 0.015,
  );

  Duration _lastTick = Duration.zero;
  int? _activePointer;
  Offset _downGlobal = Offset.zero;
  bool _dragging = false;

  @override
  void initState() {
    super.initState();
    _ticker = createTicker(_onTick);
  }

  @override
  void dispose() {
    _ticker.dispose();
    _pose.dispose();
    super.dispose();
  }

  void _startTicker() {
    if (!_ticker.isActive) {
      _lastTick = Duration.zero;
      _ticker.start();
    }
  }

  void _onTick(Duration elapsed) {
    final dt = _lastTick == Duration.zero
        ? 1.0 / 60.0
        : (elapsed - _lastTick).inMicroseconds / 1e6;
    _lastTick = elapsed;

    final sP = _press.step(dt);
    final sTx = _tx.step(dt);
    final sTy = _ty.step(dt);
    final sSx = _sx.step(dt);
    final sSy = _sy.step(dt);

    final p = _press.value.clamp(0.84, 1.08);
    _pose.value = ElasticPose(
      tx: _tx.value,
      ty: _ty.value,
      sx: (p + _sx.value - 1.0).clamp(0.75, 1.30),
      sy: (p + _sy.value - 1.0).clamp(0.75, 1.30),
    );

    if (sP && sTx && sTy && sSx && sSy) {
      _ticker.stop();
    }
  }

  void _tuneSprings({required bool dragging}) {
    final omega = dragging
        ? CouiTouchMotionPhysics.dragOmega
        : CouiTouchMotionPhysics.handUpOmega;
    final zeta = dragging
        ? CouiTouchMotionPhysics.dragZeta
        : CouiTouchMotionPhysics.handUpZeta;
    _tx.tune(omega, zeta);
    _ty.tune(omega, zeta);
    _sx.tune(omega, zeta);
    _sy.tune(omega, zeta);
    _press.tune(dragging ? 36.0 : 22.0, dragging ? 0.78 : 0.56);
  }

  void _onPointerDown(PointerDownEvent event) {
    if (_activePointer != null) return;
    _activePointer = event.pointer;
    _downGlobal = event.position;
    _dragging = false;
    _tuneSprings(dragging: true);
    _press.target = widget.pressScale;
    _tx.target = 0.0;
    _ty.target = 0.0;
    _sx.target = 1.0;
    _sy.target = 1.0;
    _startTicker();
  }

  void _onPointerMove(PointerMoveEvent event) {
    if (event.pointer != _activePointer) return;
    if (!widget.enableDragDeform) return;
    // Use generous drag elasticity on touch; keep desktop mouse pointer subtle.
    final isTouch = event.kind == PointerDeviceKind.touch;
    final delta = event.position - _downGlobal;
    final dist = math.sqrt(delta.dx * delta.dx + delta.dy * delta.dy);
    if (dist > kTouchSlop) _dragging = true;
    final maxStretch = isTouch ? CouiTouchMotionPhysics.rubberMaxDp : 7.0;
    final maxScale = isTouch ? CouiTouchMotionPhysics.deformMaxScale : 1.045;
    _tx.target = CouiTouchMotionPhysics.rubberBand(
      delta.dx,
      CouiTouchMotionPhysics.rubberCurveRatio,
      maxStretch,
    );
    _ty.target = CouiTouchMotionPhysics.rubberBand(
      delta.dy,
      CouiTouchMotionPhysics.rubberCurveRatio,
      maxStretch,
    );
    final (sx, sy) = CouiTouchMotionPhysics.deformScale(
      delta.dx,
      delta.dy,
      CouiTouchMotionPhysics.deformMaxDp,
      maxScale: maxScale,
    );
    _sx.target = sx;
    _sy.target = sy;
    _press.target = 0.95;
    _startTicker();
  }

  void _finishPointer({required bool cancelled}) {
    if (_activePointer == null) return;
    final wasDrag = _dragging;
    _activePointer = null;
    _dragging = false;
    _tuneSprings(dragging: false);
    _press.target = 1.0;
    _tx.target = 0.0;
    _ty.target = 0.0;
    _sx.target = 1.0;
    _sy.target = 1.0;
    _startTicker();
    if (!cancelled && !wasDrag) {
      widget.onTap?.call();
    }
  }

  @override
  Widget build(BuildContext context) {
    final content = ValueListenableBuilder<ElasticPose>(
      valueListenable: _pose,
      builder: (context, pose, child) => Transform(
        alignment: Alignment.center,
        transform: Matrix4.identity()
          ..translateByDouble(pose.tx, pose.ty, 0.0, 1.0)
          ..scaleByDouble(pose.sx, pose.sy, 1.0, 1.0),
        child: child,
      ),
      child: widget.child,
    );

    final listener = Listener(
      behavior: HitTestBehavior.opaque,
      onPointerDown: _onPointerDown,
      onPointerMove: _onPointerMove,
      onPointerUp: (_) => _finishPointer(cancelled: false),
      onPointerCancel: (_) => _finishPointer(cancelled: true),
      child: content,
    );

    if (widget.semanticLabel != null) {
      return Semantics(
        button: widget.onTap != null,
        label: widget.semanticLabel,
        child: listener,
      );
    }
    return listener;
  }
}
