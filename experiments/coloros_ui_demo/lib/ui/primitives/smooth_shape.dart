import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

/// Builds a G2-continuous smooth rounded rectangle [Path] matching the GLSL
/// `sdSuperRoundBox` / `sdSmoothStadium` shaders to <= 0.03 px.
///
/// - For horizontal capsules (`w > h`, all corners ≈ `h / 2`), keeps pure
///   circular semicircular endcaps while smoothing straight-to-arc joins with
///   G2 clothoid cubic Bezier curves.
/// - For cards/dialogs, uses a 2-segment symmetric Lamé superellipse
///   (`|x/r|^n + |y/r|^n = 1`, `n` blending `2.8 -> 2.0`).
Path buildSmoothRoundRectPath(
  Rect rect,
  double topLeft,
  double topRight,
  double bottomRight,
  double bottomLeft,
) {
  final out = Path();
  final left = rect.left;
  final top = rect.top;
  final right = rect.right;
  final bottom = rect.bottom;
  final w = math.max(0.0, right - left);
  final h = math.max(0.0, bottom - top);
  if (w <= 0.5 || h <= 0.5) return out;

  final halfMin = math.min(w, h) * 0.5;
  final rTL = topLeft.clamp(0.0, halfMin);
  final rTR = topRight.clamp(0.0, halfMin);
  final rBR = bottomRight.clamp(0.0, halfMin);
  final rBL = bottomLeft.clamp(0.0, halfMin);

  if (rTL <= 0.5 && rTR <= 0.5 && rBR <= 0.5 && rBL <= 0.5) {
    out.addRect(rect);
    return out;
  }

  final straightHalf = (w - h) * 0.5;
  if (straightHalf > 0.5 &&
      rTL >= halfMin * 0.96 &&
      rTR >= halfMin * 0.96 &&
      rBR >= halfMin * 0.96 &&
      rBL >= halfMin * 0.96) {
    final r = halfMin;
    final u = (straightHalf / (0.28 * r)).clamp(0.0, 1.0);
    final s = 0.28 * r * u;
    final p1x = (0.2652165 + (0.0502525 - 0.2652165) * u) * r;
    final p2x = (0.5195705 + (0.4142136 - 0.5195705) * u) * r;
    final p2y = (0.8946432 + (1.0 - 0.8946432) * u) * r;
    const d45Unit = 0.70710678;
    const k45Unit = 0.26521649;
    final d45 = d45Unit * r;
    final k45 = k45Unit * r;
    final k45d = k45 * d45Unit;

    final cxL = left + r;
    final cxR = right - r;
    final cy = top + r;

    out.moveTo(cxL + s, top);
    out.lineTo(cxR - s, top);
    out.cubicTo(cxR + p1x, top, cxR + p2x, cy - p2y, cxR + d45, cy - d45);
    out.cubicTo(
      cxR + d45 + k45d,
      cy - d45 + k45d,
      right,
      cy - k45,
      right,
      cy,
    );
    out.cubicTo(
      right,
      cy + k45,
      cxR + d45 + k45d,
      cy + d45 - k45d,
      cxR + d45,
      cy + d45,
    );
    out.cubicTo(cxR + p2x, cy + p2y, cxR + p1x, bottom, cxR - s, bottom);
    out.lineTo(cxL + s, bottom);
    out.cubicTo(cxL - p1x, bottom, cxL - p2x, cy + p2y, cxL - d45, cy + d45);
    out.cubicTo(
      cxL - d45 - k45d,
      cy + d45 - k45d,
      left,
      cy + k45,
      left,
      cy,
    );
    out.cubicTo(
      left,
      cy - k45,
      cxL - d45 - k45d,
      cy - d45 + k45d,
      cxL - d45,
      cy - d45,
    );
    out.cubicTo(cxL - p2x, cy - p2y, cxL - p1x, top, cxL + s, top);
    out.close();
    return out;
  }

  const invSqrt2 = 0.70710678;
  List<double> cornerCoeffs(double r) {
    final circleProx = ((r / halfMin) - 0.72).clamp(0.0, 0.28) / 0.28;
    final n = 2.8 - 0.8 * circleProx;
    final m = math.pow(2.0, -1.0 / n).toDouble();
    final h0 = 0.234 + (0.2652 - 0.234) * circleProx;
    final h1d = (0.310 + (0.2652 - 0.310) * circleProx) * invSqrt2;
    return <double>[m, h0, h1d];
  }

  out.moveTo(left + rTL, top);
  out.lineTo(right - rTR, top);
  if (rTR > 0.5) {
    final c = cornerCoeffs(rTR);
    final cx = right - rTR;
    final cy = top + rTR;
    final m = c[0] * rTR;
    final h0 = c[1] * rTR;
    final h1 = c[2] * rTR;
    out.cubicTo(cx + h0, top, cx + m - h1, cy - m - h1, cx + m, cy - m);
    out.cubicTo(cx + m + h1, cy - m + h1, right, cy - h0, right, cy);
  }
  out.lineTo(right, bottom - rBR);
  if (rBR > 0.5) {
    final c = cornerCoeffs(rBR);
    final cx = right - rBR;
    final cy = bottom - rBR;
    final m = c[0] * rBR;
    final h0 = c[1] * rBR;
    final h1 = c[2] * rBR;
    out.cubicTo(right, cy + h0, cx + m + h1, cy + m - h1, cx + m, cy + m);
    out.cubicTo(cx + m - h1, cy + m + h1, cx + h0, bottom, cx, bottom);
  }
  out.lineTo(left + rBL, bottom);
  if (rBL > 0.5) {
    final c = cornerCoeffs(rBL);
    final cx = left + rBL;
    final cy = bottom - rBL;
    final m = c[0] * rBL;
    final h0 = c[1] * rBL;
    final h1 = c[2] * rBL;
    out.cubicTo(cx - h0, bottom, cx - m + h1, cy + m + h1, cx - m, cy + m);
    out.cubicTo(cx - m - h1, cy + m - h1, left, cy + h0, left, cy);
  }
  out.lineTo(left, top + rTL);
  if (rTL > 0.5) {
    final c = cornerCoeffs(rTL);
    final cx = left + rTL;
    final cy = top + rTL;
    final m = c[0] * rTL;
    final h0 = c[1] * rTL;
    final h1 = c[2] * rTL;
    out.cubicTo(left, cy - h0, cx - m - h1, cy - m + h1, cx - m, cy - m);
    out.cubicTo(cx - m + h1, cy - m - h1, cx - h0, top, cx, top);
  }
  out.close();
  return out;
}

/// Convenience helper for uniform-radius G2 smooth rounded rectangles.
Path buildUniformSmoothRoundRectPath(Rect rect, double radius) =>
    buildSmoothRoundRectPath(rect, radius, radius, radius, radius);

/// ColorOS 17 G2-continuous smooth rounded [OutlinedBorder].
class SmoothRoundedBorder extends OutlinedBorder {
  const SmoothRoundedBorder({
    required this.borderRadius,
    super.side,
  });

  SmoothRoundedBorder.circular(double radius, {BorderSide side = BorderSide.none})
    : this(borderRadius: BorderRadius.circular(radius), side: side);

  final BorderRadius borderRadius;

  @override
  EdgeInsetsGeometry get dimensions => EdgeInsets.all(side.strokeInset);

  @override
  ShapeBorder scale(double t) => SmoothRoundedBorder(
    borderRadius: borderRadius * t,
    side: side.scale(t),
  );

  @override
  OutlinedBorder copyWith({BorderSide? side, BorderRadius? borderRadius}) =>
      SmoothRoundedBorder(
        borderRadius: borderRadius ?? this.borderRadius,
        side: side ?? this.side,
      );

  @override
  Path getInnerPath(Rect rect, {TextDirection? textDirection}) {
    final inset = side.strokeInset;
    final inner = rect.deflate(inset);
    return buildSmoothRoundRectPath(
      inner,
      math.max(0, borderRadius.topLeft.x - inset),
      math.max(0, borderRadius.topRight.x - inset),
      math.max(0, borderRadius.bottomRight.x - inset),
      math.max(0, borderRadius.bottomLeft.x - inset),
    );
  }

  @override
  Path getOuterPath(Rect rect, {TextDirection? textDirection}) {
    return buildSmoothRoundRectPath(
      rect,
      borderRadius.topLeft.x,
      borderRadius.topRight.x,
      borderRadius.bottomRight.x,
      borderRadius.bottomLeft.x,
    );
  }

  @override
  void paint(Canvas canvas, Rect rect, {TextDirection? textDirection}) {
    if (side.style == BorderStyle.none || side.width <= 0) return;
    final half = side.width * 0.5;
    final strokeRect = rect.deflate(half);
    final path = buildSmoothRoundRectPath(
      strokeRect,
      math.max(0, borderRadius.topLeft.x - half),
      math.max(0, borderRadius.topRight.x - half),
      math.max(0, borderRadius.bottomRight.x - half),
      math.max(0, borderRadius.bottomLeft.x - half),
    );
    canvas.drawPath(path, side.toPaint());
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is SmoothRoundedBorder &&
          other.borderRadius == borderRadius &&
          other.side == side;

  @override
  int get hashCode => Object.hash(borderRadius, side);
}

/// Reusable [CustomClipper] matching [SmoothRoundedBorder] geometry.
class SmoothRoundedClipper extends CustomClipper<Path> {
  const SmoothRoundedClipper({required this.radius});

  final double radius;

  @override
  Path getClip(Size size) =>
      buildUniformSmoothRoundRectPath(Offset.zero & size, radius);

  @override
  bool shouldReclip(covariant SmoothRoundedClipper oldClipper) =>
      oldClipper.radius != radius;
}
