import 'dart:math' as math;

import 'package:flutter/widgets.dart';

/// Both halves of each corner follow sdSuperRoundBox in bevel_rim.frag.
/// The shader uses a Lamé curve for panels and a longer join for capsules.
class GlassClipper extends CustomClipper<Path> {
  const GlassClipper(this.radius);

  final double radius;

  @override
  Path getClip(Size size) {
    final half = size.shortestSide * 0.5;
    if (half <= 0.5) return Path()..addRect(Offset.zero & size);
    final r = math.min(half, radius);
    final circle = ((r / half - 0.72) / 0.28).clamp(0.0, 1.0);
    final diagonal = r * math.pow(2.0, -1.0 / (2.8 - 0.8 * circle));
    final tangent = r * (0.234 + (0.2652 - 0.234) * circle);
    final handle = r * (0.310 + (0.2652 - 0.310) * circle) * math.sqrt1_2;

    final w = size.width;
    final h = size.height;
    final right = w - r;
    final bottom = h - r;
    final capsule = r >= half * 0.96 && w > h * 1.22;
    final extension = capsule ? math.min(0.28 * r, (w - h) * 0.5) : 0.0;
    final x1 = capsule ? 0.0502525 * r : tangent;
    final x2 = capsule ? 0.4142136 * r : diagonal - handle;
    final y2 = capsule ? r : diagonal + handle;
    final outer = diagonal + handle;
    final inner = diagonal - handle;
    final m = diagonal;
    return Path()
      ..moveTo(r + extension, 0)
      ..lineTo(right - extension, 0)
      ..cubicTo(right + x1, 0, right + x2, r - y2, right + m, r - m)
      ..cubicTo(right + outer, r - inner, w, r - tangent, w, r)
      ..lineTo(w, bottom)
      ..cubicTo(
        w,
        bottom + tangent,
        right + outer,
        bottom + inner,
        right + m,
        bottom + m,
      )
      ..cubicTo(right + x2, bottom + y2, right + x1, h, right - extension, h)
      ..lineTo(r + extension, h)
      ..cubicTo(r - x1, h, r - x2, bottom + y2, r - m, bottom + m)
      ..cubicTo(r - outer, bottom + inner, 0, bottom + tangent, 0, bottom)
      ..lineTo(0, r)
      ..cubicTo(0, r - tangent, r - outer, r - inner, r - m, r - m)
      ..cubicTo(r - x2, r - y2, r - x1, 0, r + extension, 0)
      ..close();
  }

  @override
  bool shouldReclip(GlassClipper oldClipper) => radius != oldClipper.radius;
}
