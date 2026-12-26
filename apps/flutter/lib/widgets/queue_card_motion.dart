import 'package:flutter/material.dart';

// Flutter OHOS 3.41 exposes reduceMotion only on AccessibilityFeatures.
// On newer SDKs the MediaQueryData member takes precedence over this getter.
extension OhosMediaQueryMotion on MediaQueryData {
  bool get reduceMotion {
    final dispatcher = WidgetsBinding.instance.platformDispatcher;
    return dispatcher.accessibilityFeatures.reduceMotion;
  }
}

bool reduceQueueMotion(BuildContext context) {
  final media = MediaQuery.of(context);
  return media.disableAnimations || media.reduceMotion;
}

/// The sliver keeps this state with the photo when an earlier item is removed.
class QueueCardMotion extends StatefulWidget {
  const QueueCardMotion({
    required super.key,
    required this.index,
    required this.entering,
    required this.shift,
    required this.focusNode,
    required this.onActivate,
    this.rowRadius,
    required this.child,
  });

  final int index;
  final bool entering;
  final Offset shift;
  final FocusNode focusNode;
  final VoidCallback onActivate;
  final BorderRadius? rowRadius;
  final Widget child;

  bool get narrow => rowRadius != null;

  @override
  State<QueueCardMotion> createState() => QueueCardMotionState();
}

class QueueCardMotionState extends State<QueueCardMotion>
    with TickerProviderStateMixin {
  late final _motion = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 180),
    value: 1,
  );
  late final _press = AnimationController(
    vsync: this,
    duration: Duration(milliseconds: widget.narrow ? 80 : 70),
  );

  bool _hovered = false;
  bool _showFocus = false;
  bool _fade = false;
  Offset _from = Offset.zero;

  // Only the card's own InkWell reports presses. Nested actions keep their
  // separate gesture arenas and cannot shrink the entire card.
  void highlight(bool pressed) {
    if (reduceQueueMotion(context)) return;
    if (pressed) {
      _press.forward();
    } else {
      _press.reverse();
    }
  }

  void hover(bool value) => setState(() => _hovered = value);

  void _syncFocus(bool _) {
    final node = widget.focusNode;
    final show =
        node.hasFocus && node.highlightMode == FocusHighlightMode.traditional;
    if (show != _showFocus) setState(() => _showFocus = show);
  }

  @override
  void initState() {
    super.initState();
    if (widget.entering) {
      _fade = true;
      _motion.forward(from: 0);
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (reduceQueueMotion(context)) {
      _motion.value = 1;
      _press.value = 0;
    }
  }

  @override
  void didUpdateWidget(QueueCardMotion oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.index == widget.index && widget.shift == Offset.zero) return;
    _fade = false;
    _from = widget.shift;
    if (_from == Offset.zero || reduceQueueMotion(context)) {
      _motion.value = 1;
    } else {
      _motion.forward(from: 0);
    }
  }

  @override
  void dispose() {
    _motion.dispose();
    _press.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final color = Theme.of(context).colorScheme.primary;
    return AnimatedBuilder(
      animation: Listenable.merge([_motion, _press]),
      builder: (context, child) {
        final t = Curves.easeOutCubic.transform(_motion.value);
        return Transform.translate(
          offset: _from * (1 - t),
          child: Opacity(
            opacity: _fade ? t : 1,
            child: Transform.scale(
              scale: 1 - _press.value * (widget.narrow ? 0.015 : 0.01),
              child: child,
            ),
          ),
        );
      },
      child: FocusableActionDetector(
        focusNode: widget.focusNode,
        onFocusChange: _syncFocus,
        onShowFocusHighlight: _syncFocus,
        actions: {
          ActivateIntent: CallbackAction<ActivateIntent>(
            onInvoke: (_) {
              widget.onActivate();
              return null;
            },
          ),
        },
        child: DecoratedBox(
          position: DecorationPosition.foreground,
          decoration: BoxDecoration(
            borderRadius: widget.rowRadius ?? BorderRadius.circular(24),
            border: _showFocus || _hovered
                ? Border.all(
                    color: _showFocus ? color : color.withAlpha(135),
                    width: _showFocus ? 2 : 1,
                  )
                : null,
          ),
          child: widget.child,
        ),
      ),
    );
  }
}
