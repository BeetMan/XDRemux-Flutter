// Flutter OHOS 3.41 still ships Material in the framework.
// ignore: deprecated_member_use
import 'package:flutter/material.dart';

import '../material/frosted_surface.dart';
import '../motion/reduce_motion.dart';
import 'coloros_button.dart';

/// The queue has commands, so a drag can move the highlight but cannot run
/// the action. Activation stays with the button's tap and keyboard handlers.
class ColorOsFloatingBottomBar extends StatefulWidget {
  const ColorOsFloatingBottomBar({
    super.key,
    required this.action,
    this.add,
    this.save,
    this.progress,
  });

  final ColorOsButton action;
  final Widget? add;
  final IconButton? save;
  final Widget? progress;

  @override
  State<ColorOsFloatingBottomBar> createState() =>
      _ColorOsFloatingBottomBarState();
}

class _ColorOsFloatingBottomBarState extends State<ColorOsFloatingBottomBar> {
  final _spotlight = ValueNotifier<Offset?>(null);

  @override
  void dispose() {
    _spotlight.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final background = theme.scaffoldBackgroundColor;
    final highlight =
        widget.action.onPressed != null &&
        !reduceMotionOf(context) &&
        !MediaQuery.highContrastOf(context);
    return Stack(
      children: [
        Positioned.fill(
          child: IgnorePointer(
            child: DecoratedBox(
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  colors: [background.withAlpha(0), background],
                  stops: const [0, 0.55],
                ),
              ),
            ),
          ),
        ),
        SafeArea(
          top: false,
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (widget.progress != null) ...[
                  Material(
                    color: theme.colorScheme.surface,
                    shape: RoundedSuperellipseBorder(
                      borderRadius: BorderRadius.circular(20),
                    ),
                    child: Padding(
                      padding: const EdgeInsets.fromLTRB(14, 8, 14, 10),
                      child: widget.progress,
                    ),
                  ),
                  const SizedBox(height: 8),
                ],
                BackdropGroup(
                  child: Row(
                    children: [
                      if (widget.save != null) ...[
                        SizedBox.square(
                          dimension: 56,
                          child: FrostedSurface(
                            child: Material(
                              type: MaterialType.transparency,
                              child: widget.save,
                            ),
                          ),
                        ),
                        const SizedBox(width: 12),
                      ],
                      Expanded(
                        child: FrostedSurface(
                          child: Listener(
                            onPointerDown: highlight
                                ? (e) => _spotlight.value = e.localPosition
                                : null,
                            onPointerMove: highlight
                                ? (e) => _spotlight.value = e.localPosition
                                : null,
                            onPointerUp: (_) => _spotlight.value = null,
                            onPointerCancel: (_) => _spotlight.value = null,
                            child: CustomPaint(
                              foregroundPainter: highlight
                                  ? _SpotlightPainter(_spotlight)
                                  : null,
                              child: Padding(
                                padding: const EdgeInsets.all(4),
                                child: widget.action,
                              ),
                            ),
                          ),
                        ),
                      ),
                      if (widget.add != null) ...[
                        const SizedBox(width: 12),
                        widget.add!,
                      ],
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }
}

class _SpotlightPainter extends CustomPainter {
  _SpotlightPainter(this.position) : super(repaint: position);

  final ValueNotifier<Offset?> position;

  @override
  void paint(Canvas canvas, Size size) {
    final center = position.value;
    if (center == null) return;
    const radius = 40.0;
    final paint = Paint()
      ..shader = const RadialGradient(
        colors: [Color(0x26FFFFFF), Color(0x00FFFFFF)],
      ).createShader(Rect.fromCircle(center: center, radius: radius));
    canvas.drawCircle(center, radius, paint);
  }

  @override
  bool shouldRepaint(_SpotlightPainter oldDelegate) =>
      oldDelegate.position != position;
}
