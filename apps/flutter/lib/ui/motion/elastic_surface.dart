import 'package:flutter/gestures.dart';
import 'package:flutter/physics.dart';
import 'package:flutter/widgets.dart';

import 'reduce_motion.dart';

/// COUI press and rubber-band motion. The child owns the gesture arena,
/// focus and accessibility, even while the painted surface is displaced.
class ElasticSurface extends StatefulWidget {
  const ElasticSurface({super.key, required this.child, this.drag = false});
  final Widget child;
  final bool drag;

  @override
  State<ElasticSurface> createState() => _ElasticSurfaceState();
}

class _ElasticSurfaceState extends State<ElasticSurface>
    with SingleTickerProviderStateMixin {
  late final _spring = AnimationController.unbounded(vsync: this);
  int? _pointer;
  Offset _start = Offset.zero;
  Offset _offset = Offset.zero;
  double _stretch = 1;

  void _animate(double target, double omega, double damping) {
    _spring.animateWith(
      SpringSimulation(
        SpringDescription.withDampingRatio(
          mass: 1,
          stiffness: omega * omega,
          ratio: damping,
        ),
        _spring.value,
        target,
        _spring.velocity,
        snapToEnd: true,
      ),
    );
  }

  void _press(PointerDownEvent event) {
    if (_pointer != null || event.buttons != kPrimaryButton) return;
    _pointer = event.pointer;
    _start = event.position;
    _offset = Offset.zero;
    _stretch = 1;
    _animate(1, 36, .78);
  }

  void _move(PointerMoveEvent event) {
    if (_pointer != event.pointer) return;
    final delta = event.position - _start;
    final touch = event.kind == PointerDeviceKind.touch;
    final limit = touch ? 18.0 : 7.0;
    double rubber(double d) => d * .2 / (1 + .2 * d.abs() / limit);
    final bias = delta.dx.abs() - delta.dy.abs();
    setState(() {
      _offset = Offset(rubber(delta.dx), rubber(delta.dy));
      _stretch = 1 + (touch ? .11 : .045) * bias / (320 + bias.abs());
    });
  }

  void _release(PointerEvent event) {
    if (event.pointer != _pointer) return;
    _pointer = null;
    final dragged = _offset.distanceSquared > 1;
    _animate(0, dragged ? 14.96 : 22, dragged ? .42 : .56);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (reduceMotionOf(context) && (_pointer != null || _spring.isAnimating)) {
      _pointer = null;
      _spring.value = 0;
    }
  }

  @override
  void dispose() {
    _spring.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (reduceMotionOf(context)) return widget.child;
    return Listener(
      onPointerDown: _press,
      onPointerMove: widget.drag ? _move : null,
      onPointerUp: _release,
      onPointerCancel: _release,
      child: AnimatedBuilder(
        animation: _spring,
        child: widget.child,
        builder: (context, child) {
          final t = _spring.value;
          final scale = 1 - .065 * t;
          final x = 1 + (_stretch - 1) * t;
          return Transform(
            alignment: Alignment.center,
            transformHitTests: false,
            transform: Matrix4.identity()
              ..translateByDouble(_offset.dx * t, _offset.dy * t, 0, 1)
              ..scaleByDouble(scale * x, scale / x, 1, 1),
            child: child,
          );
        },
      ),
    );
  }
}
