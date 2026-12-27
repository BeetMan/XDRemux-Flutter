import 'package:flutter/widgets.dart';

import '../ui/motion/reduce_motion.dart';

/// Only the space changes size. Removed fields immediately lose focus,
/// hit testing and semantics, even when the next edit interrupts the resize.
class PhotoSettingsSize extends StatelessWidget {
  const PhotoSettingsSize({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    if (reduceMotionOf(context)) return child;
    return SizedBox(
      width: double.infinity,
      child: AnimatedSize(
        alignment: Alignment.topLeft,
        duration: const Duration(milliseconds: 180),
        curve: Curves.easeOutCubic,
        child: child,
      ),
    );
  }
}

/// Fade in changed labels without replaying on initial layout or scrolling.
class PhotoSettingsFade extends StatelessWidget {
  const PhotoSettingsFade({super.key, this.value, required this.child});

  final Object? value;
  final Widget? child;

  @override
  Widget build(BuildContext context) {
    if (reduceMotionOf(context)) return child ?? const SizedBox.shrink();
    return AnimatedSwitcher(
      duration: const Duration(milliseconds: 130),
      switchInCurve: Curves.easeOut,
      // Only the latest description belongs in the layout and semantics tree.
      layoutBuilder: (current, _) => current ?? const SizedBox.shrink(),
      child: child == null
          ? null
          : KeyedSubtree(key: ValueKey(value), child: child!),
    );
  }
}
