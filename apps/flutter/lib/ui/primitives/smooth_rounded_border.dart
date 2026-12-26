import 'package:flutter/painting.dart';

/// Use the engine's continuous superellipse for both the fill and the ink clip.
class SmoothRoundedBorder extends RoundedSuperellipseBorder {
  const SmoothRoundedBorder.card({super.side})
    : super(borderRadius: const BorderRadius.all(Radius.circular(24)));

  const SmoothRoundedBorder.sheet()
    : super(
        borderRadius: const BorderRadius.vertical(top: Radius.circular(28)),
      );
}
