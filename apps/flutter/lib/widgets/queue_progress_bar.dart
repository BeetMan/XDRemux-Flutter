import 'package:flutter/material.dart';

import 'queue_card_motion.dart';

/// Per-file progress for a running queue item.
///
/// Only measured `current / total` is shown. Unknown totals stay indeterminate
/// unless the user prefers reduced motion, in which case the bar is static.
class QueueProgressBar extends StatefulWidget {
  const QueueProgressBar({
    super.key,
    required this.itemId,
    required this.startedAt,
    required this.progress,
    required this.color,
    required this.backgroundColor,
  });

  final String itemId;
  final DateTime? startedAt;
  final ({int stage, int current, int total})? progress;
  final Color color;
  final Color backgroundColor;

  double? get fraction {
    final p = progress;
    if (p == null || p.total <= 0) return null;
    return (p.current / p.total).clamp(0.0, 1.0);
  }

  @override
  State<QueueProgressBar> createState() => _QueueProgressBarState();
}

class _QueueProgressBarState extends State<QueueProgressBar>
    with SingleTickerProviderStateMixin {
  late final _controller = AnimationController(
    vsync: this,
    value: widget.fraction ?? 0,
    duration: const Duration(milliseconds: 120),
  );

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (reduceQueueMotion(context)) _controller.value = widget.fraction ?? 0;
  }

  @override
  void didUpdateWidget(QueueProgressBar oldWidget) {
    super.didUpdateWidget(oldWidget);
    final before = oldWidget.fraction;
    final next = widget.fraction;
    if (widget.itemId != oldWidget.itemId ||
        widget.startedAt != oldWidget.startedAt ||
        widget.progress?.stage != oldWidget.progress?.stage ||
        before == null ||
        next == null ||
        next < before ||
        reduceQueueMotion(context)) {
      _controller.value = next ?? 0;
    } else if (next != before) {
      _controller.animateTo(next, duration: _controller.duration);
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final indeterminate =
        widget.fraction == null && !reduceQueueMotion(context);
    return AnimatedBuilder(
      animation: _controller,
      builder: (context, _) => LinearProgressIndicator(
        value: indeterminate ? null : _controller.value,
        minHeight: 4,
        color: widget.color,
        backgroundColor: widget.backgroundColor,
      ),
    );
  }
}
