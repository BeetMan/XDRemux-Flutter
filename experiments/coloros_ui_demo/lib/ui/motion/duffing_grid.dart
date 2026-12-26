import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';

import 'spring_physics.dart';

/// The scroll view owns vertical drags. Only a horizontal drag selects a range.
class DuffingGrid extends StatefulWidget {
  const DuffingGrid({
    super.key,
    required this.children,
    required this.onSelect,
  });

  final List<Widget> children;
  final ValueChanged<int> onSelect;

  @override
  State<DuffingGrid> createState() => _DuffingGridState();
}

const _columns = 4;
const _gap = 8.0;

class _DuffingGridState extends State<DuffingGrid>
    with SingleTickerProviderStateMixin {
  final _controller = DuffingCellController();
  final _frame = ValueNotifier<int>(0);
  late final Ticker _ticker;
  double _startMs = 0;
  double _nowMs = 0;
  int? _previous;
  late Size _cell;

  @override
  void initState() {
    super.initState();
    _ticker = createTicker(_tick);
  }

  void _tick(Duration elapsed) {
    _nowMs = _startMs + elapsed.inMicroseconds / 1000;
    _controller.advance(_nowMs);
    _frame.value++;
    if (!_controller.hasRunningAnimations) _ticker.stop();
  }

  void _animate() {
    if (!_ticker.isActive) {
      _startMs = _nowMs;
      _ticker.start();
    }
  }

  @override
  void dispose() {
    _ticker.dispose();
    _frame.dispose();
    super.dispose();
  }

  int? _index(Offset point) {
    final x = point.dx / (_cell.width + _gap);
    final y = point.dy / (_cell.height + _gap);
    final col = x.floor();
    final row = y.floor();
    if (col < 0 ||
        col >= _columns ||
        row < 0 ||
        point.dx - col * (_cell.width + _gap) >= _cell.width ||
        point.dy - row * (_cell.height + _gap) >= _cell.height) {
      return null;
    }
    final index = row * _columns + col;
    return index < widget.children.length ? index : null;
  }

  void _down(DragDownDetails details) {
    final p = details.localPosition;
    final index = _previous = _index(p);
    if (index != null && !MediaQuery.disableAnimationsOf(context)) {
      _controller.begin(index, p.dx, p.dy, _nowMs);
      _animate();
    }
  }

  void _drag(DragUpdateDetails details) {
    final p = details.localPosition;
    final index = _index(p);
    if (!MediaQuery.disableAnimationsOf(context)) {
      _controller.move(index, p.dx, p.dy, _nowMs);
      _animate();
    }
    if (index == null || index == _previous) return;
    final from = _previous;
    // A fast swipe can skip several columns between pointer samples.
    if (from != null && from ~/ _columns == index ~/ _columns) {
      final step = index > from ? 1 : -1;
      for (int i = from + step; i != index; i += step) {
        widget.onSelect(i);
      }
    }
    widget.onSelect(index);
    _previous = index;
  }

  void _end() {
    _previous = null;
    _controller.end(_nowMs);
    if (_controller.hasRunningAnimations) _animate();
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final w = (constraints.maxWidth - (_columns - 1) * _gap) / _columns;
        _cell = Size(w, w * 1.12);
        final rows = (widget.children.length / _columns).ceil();
        return GestureDetector(
          behavior: HitTestBehavior.opaque,
          excludeFromSemantics: true,
          dragStartBehavior: DragStartBehavior.down,
          onHorizontalDragDown: _down,
          onHorizontalDragStart: (_) {
            final first = _previous;
            if (first != null) widget.onSelect(first);
          },
          onHorizontalDragUpdate: _drag,
          onHorizontalDragCancel: _end,
          onHorizontalDragEnd: (_) => _end(),
          child: SizedBox(
            height: rows * _cell.height + (rows - 1) * _gap,
            child: RepaintBoundary(
              child: CustomPaint(
                painter: _GridShadows(_controller, _frame, _cell),
                child: Flow(
                  clipBehavior: Clip.none,
                  delegate: _GridFlow(_controller, _frame, _cell),
                  children: widget.children,
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}

Matrix4 _cellTransform(int i, Size cell, CellMotionPose pose) {
  final x = i % _columns * (cell.width + _gap);
  final y = i ~/ _columns * (cell.height + _gap);
  final matrix = Matrix4.translationValues(x, y, 0);
  if (pose == CellMotionPose.rest) return matrix;
  return matrix
    ..translateByDouble(
      cell.width / 2 + pose.offsetXDp,
      cell.height / 2 + pose.offsetYDp,
      0,
      1,
    )
    ..rotateZ(pose.tiltDegrees * math.pi / 180)
    ..scaleByDouble(pose.scale, pose.scale, 1, 1)
    ..translateByDouble(-cell.width / 2, -cell.height / 2, 0, 1);
}

class _GridShadows extends CustomPainter {
  _GridShadows(this.controller, Listenable frame, this.cell)
    : super(repaint: frame);

  final DuffingCellController controller;
  final Size cell;

  @override
  void paint(Canvas canvas, Size size) {
    for (final i in controller.cells.keys) {
      final pose = controller.poseFor(i);
      if (pose.elevationDp <= 0.2) continue;
      final shadow = BoxShadow(
        color: const Color(0xFF000000).withValues(alpha: 0.26 * pose.lift),
        blurRadius: pose.elevationDp * 1.4,
        offset: Offset(0, pose.elevationDp * 0.5),
      );
      canvas.save();
      canvas.transform(_cellTransform(i, cell, pose).storage);
      canvas.drawRRect(
        RRect.fromRectAndRadius(
          shadow.offset & cell,
          const Radius.circular(16),
        ),
        shadow.toPaint(),
      );
      canvas.restore();
    }
  }

  @override
  bool shouldRepaint(_GridShadows oldDelegate) =>
      oldDelegate.cell != cell || oldDelegate.controller != controller;
}

/// The tile layers stay mounted. Ticks only change transforms and paint order.
class _GridFlow extends FlowDelegate {
  _GridFlow(this.controller, Listenable frame, this.cell)
    : super(repaint: frame);

  final DuffingCellController controller;
  final Size cell;

  @override
  BoxConstraints getConstraintsForChild(int i, BoxConstraints constraints) =>
      BoxConstraints.tight(cell);

  @override
  void paintChildren(FlowPaintingContext context) {
    final n = context.childCount;
    void paint(int i, CellMotionPose pose) =>
        context.paintChild(i, transform: _cellTransform(i, cell, pose));

    for (int i = 0; i < n; i++) {
      if (!controller.cells.containsKey(i)) paint(i, CellMotionPose.rest);
    }
    final active = controller.activeCellId;
    for (final i in controller.cells.keys) {
      if (i != active) paint(i, controller.poseFor(i));
    }
    if (active != null) paint(active, controller.poseFor(active));
  }

  @override
  bool shouldRepaint(_GridFlow oldDelegate) =>
      cell != oldDelegate.cell || controller != oldDelegate.controller;

  @override
  bool shouldRelayout(_GridFlow oldDelegate) => cell != oldDelegate.cell;
}
