import 'dart:math' as math;
import 'dart:ui' as ui;

// Flutter OHOS 3.41 still ships Material in the framework.
// ignore: deprecated_member_use
import 'package:flutter/material.dart';

import '../motion/reduce_motion.dart';
import 'coloros_shaders.dart';
import 'glass_clipper.dart';

/// Analytical SDF top-lit downward Gaussian drop shadow (light mode: subtle
/// dark shadow 6.2%; dark OLED mode: tight white caustic glow 8.2%).
class _SdfShadowPainter extends CustomPainter {
  _SdfShadowPainter({
    required this.shader,
    required this.radius,
    required this.isDark,
    required this.popup,
    required this.dpr,
  });

  final ui.FragmentShader? shader;
  final double radius;
  final bool isDark;
  final bool popup;
  final double dpr;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.width <= 1 || size.height <= 1) return;
    if (popup) {
      // A menu floats above a card. Shade its sides and top too, keeping
      // the pixels sampled inside the glass free of the shadow.
      canvas.drawPath(
        GlassClipper(radius).getClip(size),
        Paint()
          ..color = isDark ? const Color(0x43000000) : const Color(0x24000000)
          ..maskFilter = const MaskFilter.blur(BlurStyle.outer, 16),
      );
    }
    final sigma = isDark ? 3.4 : 7.6;
    final offsetY = isDark ? 2.4 : 4.2;
    final alpha = isDark ? 0.082 : 0.062;
    final shadowColor = isDark ? Colors.white : Colors.black;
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
      s.setFloat(15, 1.0); // uCutout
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
    final outline = GlassClipper(
      radius,
    ).getClip(size).shift(fallbackRect.topLeft);
    final paint = Paint()
      ..color = shadowColor.withValues(alpha: alpha)
      ..maskFilter = MaskFilter.blur(BlurStyle.normal, sigma);
    canvas.drawPath(outline, paint);
  }

  @override
  bool shouldRepaint(covariant _SdfShadowPainter oldDelegate) =>
      oldDelegate.radius != radius ||
      oldDelegate.popup != popup ||
      oldDelegate.isDark != isDark ||
      oldDelegate.dpr != dpr ||
      oldDelegate.shader != shader;
}

/// ColorOS 17 dual-pole beveled glass optical rim (`pow(sdf, 4.0) * 0.8 + 0.2 * sdf`).
class _BevelRimPainter extends CustomPainter {
  _BevelRimPainter({
    required this.shader,
    required this.radius,
    required this.topColor,
    required this.midColor,
    required this.botColor,
    required this.dpr,
  });

  final double radius;
  final ui.FragmentShader? shader;
  final Color topColor;
  final Color midColor;
  final Color botColor;
  final double dpr;
  static const width = 1.6;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.width <= 2 || size.height <= 2) return;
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
      s.setFloat(18, 1.0);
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
    final outline = GlassClipper(
      math.max(0.0, radius - inset),
    ).getClip(rect.size).shift(rect.topLeft);
    final paint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = width
      ..shader = LinearGradient(
        begin: Alignment.topCenter,
        end: Alignment.bottomCenter,
        colors: [topColor, midColor, botColor],
        stops: const [0.0, 0.5, 1.0],
      ).createShader(rect);
    canvas.drawPath(outline, paint);
  }

  @override
  bool shouldRepaint(covariant _BevelRimPainter oldDelegate) =>
      oldDelegate.radius != radius ||
      oldDelegate.topColor != topColor ||
      oldDelegate.midColor != midColor ||
      oldDelegate.botColor != botColor ||
      oldDelegate.dpr != dpr ||
      oldDelegate.shader != shader;
}

/// A clipped COUI surface. Only disjoint bottom-bar controls share a backdrop.
class FrostedSurface extends StatefulWidget {
  const FrostedSurface({
    super.key,
    required this.child,
    this.radius = 28,
    this.preset = ColorOsGlassPreset.floatingBar,
  });

  final double radius;
  final ColorOsGlassPreset preset;
  final Widget child;

  @override
  State<FrostedSurface> createState() => _FrostedSurfaceState();
}

class _FrostedSurfaceState extends State<FrostedSurface> {
  final _shadow = ColorOsShaders.instance.shadowProgram?.fragmentShader();
  final _rim = ColorOsShaders.instance.rimProgram?.fragmentShader();
  ui.FragmentShader? _glass;
  ui.ImageFilter? _filter;
  ColorOsGlassSpec? _spec;
  ScrollNotificationObserverState? _scrollObserver;
  Animation<double>? _transition;
  bool _scrolling = false;
  bool _covered = false;
  bool _returning = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final observer = widget.preset == ColorOsGlassPreset.floatingBar
        ? ScrollNotificationObserver.maybeOf(context)
        : null;
    if (observer != _scrollObserver) {
      _scrollObserver?.removeListener(_onScroll);
      _scrollObserver = observer;
      _scrollObserver?.addListener(_onScroll);
      _scrolling = false;
    }
    final route = ModalRoute.of(context);
    final covered = route?.isCurrent == false;
    if (_covered && !covered && !_returning) {
      _returning = true;
      WidgetsBinding.instance.addPostFrameCallback(_resumeWhenStill);
    }
    _covered = covered;
    final transition = route?.animation;
    if (transition != _transition) {
      _transition?.removeStatusListener(_onTransition);
      _transition = transition;
      _transition?.addStatusListener(_onTransition);
    }
  }

  // Repaint at the boundaries of a scroll or route transition. The moving
  // list and sheet must not request a new backdrop sample on every frame.
  void _onScroll(ScrollNotification event) {
    if (event.depth != 0 || event.metrics.axis != Axis.vertical) return;
    if (event is ScrollStartNotification || event is ScrollEndNotification) {
      final moving = event is ScrollStartNotification;
      if (_scrolling != moving) setState(() => _scrolling = moving);
    }
  }

  void _onTransition(AnimationStatus status) => setState(() {});

  // The underlying route becomes current at the start of a pop. Wait for
  // the outgoing sheet to stop animating without requesting extra frames.
  void _resumeWhenStill(Duration _) {
    if (!mounted) return;
    final binding = WidgetsBinding.instance;
    if (!_covered && binding.transientCallbackCount > 0) {
      binding.addPostFrameCallback(_resumeWhenStill);
    } else {
      setState(() => _returning = false);
    }
  }

  void _prepare(ColorOsGlassSpec spec, {required bool sampleBackdrop}) {
    if (identical(spec, _spec) && sampleBackdrop == (_filter != null)) return;
    _spec = spec;
    _glass?.dispose();
    _glass = null;
    _filter = null;
    if (!sampleBackdrop) return;
    final blur = ui.ImageFilter.blur(
      sigmaX: spec.blurSigma,
      sigmaY: spec.blurSigma,
      tileMode: TileMode.mirror,
    );
    _glass = ColorOsShaders.instance.createGlassShader(spec);
    _filter = _glass == null
        ? blur
        : ui.ImageFilter.compose(
            outer: ui.ImageFilter.shader(_glass!),
            inner: blur,
          );
  }

  @override
  void dispose() {
    _scrollObserver?.removeListener(_onScroll);
    _transition?.removeStatusListener(_onTransition);
    _glass?.dispose();
    _shadow?.dispose();
    _rim?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final dark = theme.brightness == Brightness.dark;
    final dpr = MediaQuery.devicePixelRatioOf(context);
    final spec = ColorOsGlassSpec.forPreset(widget.preset, dark);
    final solid = MediaQuery.highContrastOf(context) || reduceMotionOf(context);
    // On Android, restoring the backdrop after scrolling or closing a sheet
    // misses the 120 Hz frame budget. Keep the painted rim and shadow.
    final opaqueFloatingSurface =
        theme.platform == TargetPlatform.android &&
        (widget.preset == ColorOsGlassPreset.floatingBar ||
            widget.preset == ColorOsGlassPreset.floatingPanel);
    _prepare(spec, sampleBackdrop: !solid && !opaqueFloatingSurface);
    final clip = GlassClipper(widget.radius);
    if (solid) {
      return ClipPath(
        clipper: clip,
        child: ColoredBox(color: spec.fallbackSurface, child: widget.child),
      );
    }

    final live =
        !_scrolling &&
        !_covered &&
        !_returning &&
        (_transition?.isCompleted ?? true);
    final filter = _filter;
    final sampling = live && filter != null;
    var tint = sampling ? Colors.transparent : spec.fallbackSurface;
    if (sampling && _glass == null) {
      // Skia can blur even when fragment programs cannot be used as filters.
      tint = Color.alphaBlend(
        spec.mixColor.withValues(alpha: spec.mixColor.a * 0.55),
        spec.blendColor.withValues(alpha: spec.blendColor.a * 0.25),
      );
    }
    Widget body = ColoredBox(color: tint, child: widget.child);
    if (filter != null) {
      body = widget.preset == ColorOsGlassPreset.floatingBar
          ? BackdropFilter.grouped(enabled: live, filter: filter, child: body)
          : BackdropFilter(enabled: live, filter: filter, child: body);
    }
    return CustomPaint(
      painter: !live
          ? null
          : _SdfShadowPainter(
              shader: _shadow,
              radius: widget.radius,
              isDark: dark,
              popup: widget.preset == ColorOsGlassPreset.popup,
              dpr: dpr,
            ),
      foregroundPainter: !live
          ? null
          : _BevelRimPainter(
              shader: _rim,
              radius: widget.radius,
              topColor: spec.rimTopColor,
              midColor: spec.rimMidColor,
              botColor: spec.rimBotColor,
              dpr: dpr,
            ),
      child: ClipPath(clipper: clip, child: body),
    );
  }
}
