import 'package:flutter/painting.dart';

/// Use the engine's continuous superellipse for both the fill and the ink clip.
class SmoothRoundedBorder extends RoundedSuperellipseBorder {
  const SmoothRoundedBorder.card({super.side})
    : super(borderRadius: const BorderRadius.all(Radius.circular(24)));

  const SmoothRoundedBorder.sheet()
    : super(
        borderRadius: const BorderRadius.vertical(top: Radius.circular(28)),
      );

  static const dialogInset = 14.0;
  static const _actionRadius = 24.0;
  static const dialogRadius = _actionRadius + dialogInset;

  const SmoothRoundedBorder.action()
    : super(
        borderRadius: const BorderRadius.all(Radius.circular(_actionRadius)),
      );

  const SmoothRoundedBorder.dialog()
    : super(
        borderRadius: const BorderRadius.all(Radius.circular(dialogRadius)),
      );
}
