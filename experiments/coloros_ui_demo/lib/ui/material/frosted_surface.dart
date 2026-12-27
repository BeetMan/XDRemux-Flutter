import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/widgets.dart';

import '../material.dart';
import '../primitives/smooth_shape.dart';
import 'coloros_shaders.dart';

/// Analytical SDF top-lit downward Gaussian drop shadow (light mode: subtle
/// dark shadow 6.2%; dark OLED mode: tight white caustic glow 8.2%).
class SdfShadowPainter extends CustomPainter {
  SdfShadowPainter({
    required this.shader,
    required this.radius,
    required this.isDark,
    required this.dpr,
    this.strength = 1.0,
    this.cutoutInterior = true,
  });

  final ui.FragmentShader? shader;
  final double radius;
  final bool isDark;
  final double dpr;
  final double strength;
  final bool cutoutInterior;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.width <= 1 || size.height <= 1 || strength <= 0.004) return;
    final sigma = isDark ? 3.4 : 7.6;
    final offsetY = isDark ? 2.4 : 4.2;
    final baseAlpha = isDark ? 0.082 : 0.062;
    final shadowColor = isDark ? Colors.white : Colors.black;
    final alpha = (baseAlpha * strength).clamp(0.0, 1.0);
    final pad = sigma * 3.3;
    final drawRect = Rect.fromLTRB(
      -pad,
      size.height * 0.5,
      size.width + pad,
      size.height + offsetY + pad,
    );

    final s = shader;
    if (s != null) {
      final hw = size.width * 0.5;
      final hh = size.height * 0.5;
      final r = radius.clamp(0.0, math.min(hw, hh)).toDouble();
      final invDpr = 1.0 / dpr.clamp(1.0, 6.0);

      s.setFloat(0, hw); // uCenter1.x
      s.setFloat(1, hh); // uCenter1.y
      s.setFloat(2, hw); // uHalf1.x
      s.setFloat(3, hh); // uHalf1.y
      s.setFloat(4, r); // uRad1
      s.setFloat(5, 0.0); // uHas2
      s.setFloat(6, 0.0); // uCenter2.x
      s.setFloat(7, 0.0); // uCenter2.y
      s.setFloat(8, 1.0); // uHalf2.x
      s.setFloat(9, 1.0); // uHalf2.y
      s.setFloat(10, 0.0); // uRad2
      s.setFloat(11, 0.0); // uSmoothK
      s.setFloat(12, offsetY); // uOffsetY
      s.setFloat(13, sigma); // uSigma
      s.setFloat(14, alpha); // uAlpha
      s.setFloat(15, cutoutInterior ? 1.0 : 0.0); // uCutout
      s.setFloat(16, shadowColor.r); // uShadowColor.r
      s.setFloat(17, shadowColor.g); // uShadowColor.g
      s.setFloat(18, shadowColor.b); // uShadowColor.b
      s.setFloat(19, invDpr); // uInvDpr

      final paint = Paint()
        ..shader = s
        ..isAntiAlias = true;
      canvas.drawRect(drawRect, paint);
      return;
    }

    // Fallback when shader program isn't loaded (e.g. unit tests).
    final fallbackRect = (Offset.zero & size).shift(Offset(0, offsetY));
    final path = buildUniformSmoothRoundRectPath(fallbackRect, radius);
    final paint = Paint()
      ..color = shadowColor.withValues(alpha: alpha)
      ..maskFilter = MaskFilter.blur(BlurStyle.normal, sigma);
    canvas.drawPath(path, paint);
  }

  @override
  bool shouldRepaint(covariant SdfShadowPainter oldDelegate) =>
      oldDelegate.radius != radius ||
      oldDelegate.isDark != isDark ||
      oldDelegate.dpr != dpr ||
      oldDelegate.strength != strength ||
      oldDelegate.cutoutInterior != cutoutInterior;
}

/// ColorOS 17 dual-pole beveled glass optical rim (`pow(sdf, 4.0) * 0.8 + 0.2 * sdf`).
class BevelRimPainter extends CustomPainter {
  BevelRimPainter({
    required this.shader,
    required this.radius,
    required this.topColor,
    required this.midColor,
    required this.botColor,
    required this.dpr,
    this.width = 1.6,
    this.alphaScale = 1.0,
  });

  final double radius;
  final ui.FragmentShader? shader;
  final Color topColor;
  final Color midColor;
  final Color botColor;
  final double dpr;
  final double width;
  final double alphaScale;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.width <= 2 || size.height <= 2 || alphaScale <= 0.004) return;
    final s = shader;
    if (s != null) {
      final hw = size.width * 0.5;
      final hh = size.height * 0.5;
      final r = radius.clamp(0.0, math.min(hw, hh)).toDouble();
      final invDpr = 1.0 / dpr.clamp(1.0, 6.0);

      s.setFloat(0, hw); // uCenter.x
      s.setFloat(1, hh); // uCenter.y
      s.setFloat(2, hw); // uHalfSize.x
      s.setFloat(3, hh); // uHalfSize.y
      s.setFloat(4, r); // uRadius
      s.setFloat(5, width); // uWidth
      s.setFloat(6, topColor.r);
      s.setFloat(7, topColor.g);
      s.setFloat(8, topColor.b);
      s.setFloat(9, topColor.a);
      s.setFloat(10, midColor.r);
      s.setFloat(11, midColor.g);
      s.setFloat(12, midColor.b);
      s.setFloat(13, midColor.a);
      s.setFloat(14, botColor.r);
      s.setFloat(15, botColor.g);
      s.setFloat(16, botColor.b);
      s.setFloat(17, botColor.a);
      s.setFloat(18, alphaScale.clamp(0.0, 1.0));
      s.setFloat(19, invDpr);

      final paint = Paint()
        ..shader = s
        ..isAntiAlias = true;
      canvas.drawRect(
        Rect.fromLTRB(-1.5, -1.5, size.width + 1.5, size.height + 1.5),
        paint,
      );
      return;
    }

    // Fallback vertical gradient stroke.
    final inset = width * 0.5;
    final rect = (Offset.zero & size).deflate(inset);
    final path = buildUniformSmoothRoundRectPath(
      rect,
      math.max(0.0, radius - inset),
    );
    final paint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = width
      ..shader = LinearGradient(
        begin: Alignment.topCenter,
        end: Alignment.bottomCenter,
        colors: [
          topColor.withValues(alpha: topColor.a * alphaScale),
          midColor.withValues(alpha: midColor.a * alphaScale),
          botColor.withValues(alpha: botColor.a * alphaScale),
        ],
        stops: const [0.0, 0.5, 1.0],
      ).createShader(rect);
    canvas.drawPath(path, paint);
  }

  @override
  bool shouldRepaint(covariant BevelRimPainter oldDelegate) =>
      oldDelegate.radius != radius ||
      oldDelegate.topColor != topColor ||
      oldDelegate.midColor != midColor ||
      oldDelegate.botColor != botColor ||
      oldDelegate.dpr != dpr ||
      oldDelegate.width != width ||
      oldDelegate.alphaScale != alphaScale;
}

/// Unified ColorOS 17 frosted glass surface combining:
/// 1. Top-lit SDF shadow (`sdf_shadow.frag`)
/// 2. G2 smooth clip + backdrop blur + dual-layer shader (`coui_glass.frag` on Impeller)
/// 3. Optional child content
/// 4. Dual-pole beveled optical rim (`bevel_rim.frag`)
class FrostedSurface extends StatefulWidget {
  const FrostedSurface({
    super.key,
    required this.radius,
    required this.isDark,
    this.preset = ColorOsGlassPreset.floatingBar,
    this.drawShadow = true,
    this.shadowStrength = 1.0,
    this.rimAlpha = 1.0,
    this.blurEnabled = true,
    this.child,
  });

  final double radius;
  final bool isDark;
  final ColorOsGlassPreset preset;
  final bool drawShadow;
  final double shadowStrength;
  final double rimAlpha;
  final bool blurEnabled;
  final Widget? child;

  @override
  State<FrostedSurface> createState() => _FrostedSurfaceState();
}

class _FrostedSurfaceState extends State<FrostedSurface> {
  final _shadow = ColorOsShaders.instance.shadowProgram?.fragmentShader();
  final _rim = ColorOsShaders.instance.rimProgram?.fragmentShader();
  ui.FragmentShader? _glass;
  late ui.ImageFilter _filter;
  late ColorOsGlassSpec _spec;

  @override
  void initState() {
    super.initState();
    _prepareFilter();
  }

  @override
  void didUpdateWidget(FrostedSurface oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.blurEnabled != oldWidget.blurEnabled ||
        widget.preset != oldWidget.preset ||
        widget.isDark != oldWidget.isDark) {
      _prepareFilter();
    }
  }

  void _prepareFilter() {
    _spec = ColorOsGlassSpec.forPreset(widget.preset, widget.isDark);
    _glass?.dispose();
    _glass = null;
    if (!widget.blurEnabled) return;
    _glass = ColorOsShaders.instance.createGlassShader(_spec);
    _filter = ui.ImageFilter.blur(
      sigmaX: _spec.blurSigma,
      sigmaY: _spec.blurSigma,
      tileMode: TileMode.mirror,
    );
    if (_glass != null) {
      _filter = ui.ImageFilter.compose(
        outer: ui.ImageFilter.shader(_glass!),
        inner: _filter,
      );
    }
  }

  @override
  void dispose() {
    _glass?.dispose();
    _shadow?.dispose();
    _rim?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final dpr = MediaQuery.devicePixelRatioOf(context);
    final spec = _spec;
    Widget body = widget.child ?? const SizedBox.shrink();
    if (widget.blurEnabled) {
      if (_glass == null) {
        final tint = Color.alphaBlend(
          spec.mixColor.withValues(alpha: spec.mixColor.a * 0.55),
          spec.blendColor.withValues(alpha: spec.blendColor.a * 0.25),
        );
        body = ColoredBox(color: tint, child: body);
      }
      body = widget.preset == ColorOsGlassPreset.floatingBar
          ? BackdropFilter.grouped(filter: _filter, child: body)
          : BackdropFilter(filter: _filter, child: body);
    } else {
      body = ColoredBox(color: spec.fallbackSurface, child: body);
    }

    return CustomPaint(
      painter: widget.drawShadow
          ? SdfShadowPainter(
              shader: _shadow,
              radius: widget.radius,
              isDark: widget.isDark,
              dpr: dpr,
              strength: widget.shadowStrength,
            )
          : null,
      foregroundPainter: widget.rimAlpha > 0.004
          ? BevelRimPainter(
              shader: _rim,
              radius: widget.radius,
              topColor: spec.rimTopColor,
              midColor: spec.rimMidColor,
              botColor: spec.rimBotColor,
              dpr: dpr,
              alphaScale: widget.rimAlpha,
            )
          : null,
      child: ClipPath(
        clipper: SmoothRoundedClipper(radius: widget.radius),
        child: body,
      ),
    );
  }
}
